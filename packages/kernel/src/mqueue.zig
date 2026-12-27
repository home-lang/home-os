// Home Programming Language - POSIX Message Queues
// IPC mechanism for passing messages between processes

const Basics = @import("basics");
const process = @import("process.zig");
const sync = @import("sync.zig");
const atomic = @import("atomic.zig");
const kheap = @import("kheap.zig");

// ============================================================================
// Message Queue Attributes
// ============================================================================

pub const MqAttr = extern struct {
    /// Flags (O_NONBLOCK)
    mq_flags: i32,
    /// Maximum number of messages
    mq_maxmsg: i32,
    /// Maximum message size (bytes)
    mq_msgsize: i32,
    /// Current number of messages
    mq_curmsgs: i32,

    pub fn init(maxmsg: i32, msgsize: i32) MqAttr {
        return .{
            .mq_flags = 0,
            .mq_maxmsg = maxmsg,
            .mq_msgsize = msgsize,
            .mq_curmsgs = 0,
        };
    }
};

// ============================================================================
// Message Structure
// ============================================================================

const Message = struct {
    /// Message priority (0-31, higher = more urgent)
    priority: u32,
    /// Message data
    data: []u8,
    /// Next message in queue
    next: ?*Message,

    pub fn init(allocator: Basics.Allocator, data: []const u8, priority: u32) !*Message {
        const msg = try allocator.create(Message);
        errdefer allocator.destroy(msg);

        msg.data = try allocator.alloc(u8, data.len);
        @memcpy(msg.data, data);

        msg.priority = priority;
        msg.next = null;

        return msg;
    }

    pub fn deinit(self: *Message, allocator: Basics.Allocator) void {
        allocator.free(self.data);
        allocator.destroy(self);
    }
};

// ============================================================================
// Message Queue
// ============================================================================

pub const MAX_MQ_MAXMSG: i32 = 1024;
pub const MAX_MQ_MSGSIZE: i32 = 65536;
pub const MAX_MQ_NAME_LEN: usize = 255;

pub const MessageQueue = struct {
    /// Queue name
    name: []const u8,
    /// Queue attributes
    attr: MqAttr,
    /// Lock for queue access
    lock: sync.Spinlock,
    /// Condition variable for waiting receivers
    recv_cond: sync.ConditionVariable,
    /// Condition variable for waiting senders
    send_cond: sync.ConditionVariable,
    /// Head of message list (highest priority first)
    head: ?*Message,
    /// Tail of message list
    tail: ?*Message,
    /// Number of active references (registry + open FDs)
    ref_count: atomic.AtomicU32,
    /// Allocator for messages
    allocator: Basics.Allocator,
    /// Owner UID
    uid: u32,
    /// Owner GID
    gid: u32,
    /// Permissions (mode_t)
    mode: u32,

    pub fn init(allocator: Basics.Allocator, name: []const u8, attr: MqAttr, uid: u32, gid: u32, mode: u32) !*MessageQueue {
        if (attr.mq_maxmsg <= 0 or attr.mq_maxmsg > MAX_MQ_MAXMSG) return error.InvalidArgument;
        if (attr.mq_msgsize <= 0 or attr.mq_msgsize > MAX_MQ_MSGSIZE) return error.InvalidArgument;
        if (name.len == 0 or name.len > MAX_MQ_NAME_LEN) return error.InvalidArgument;

        const mq = try allocator.create(MessageQueue);
        errdefer allocator.destroy(mq);

        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);

        var sanitized_attr = attr;
        sanitized_attr.mq_curmsgs = 0;

        mq.* = .{
            .name = name_copy,
            .attr = sanitized_attr,
            .lock = sync.Spinlock.init(),
            .recv_cond = sync.ConditionVariable.init(),
            .send_cond = sync.ConditionVariable.init(),
            .head = null,
            .tail = null,
            .ref_count = atomic.AtomicU32.init(1),
            .allocator = allocator,
            .uid = uid,
            .gid = gid,
            .mode = mode,
        };

        return mq;
    }

    pub fn deinit(self: *MessageQueue) void {
        // Free all remaining messages
        var current = self.head;
        while (current) |msg| {
            const next = msg.next;
            msg.deinit(self.allocator);
            current = next;
        }

        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }

    /// Check POSIX read/write permission for uid/gid
    pub fn checkPermission(self: *const MessageQueue, uid: u32, gid: u32, want_read: bool, want_write: bool) bool {
        if (uid == 0) return true;
        const perm_bits: u32 = if (uid == self.uid)
            (self.mode >> 6) & 0x7
        else if (gid == self.gid)
            (self.mode >> 3) & 0x7
        else
            self.mode & 0x7;
        if (want_read and (perm_bits & 0x4) == 0) return false;
        if (want_write and (perm_bits & 0x2) == 0) return false;
        return true;
    }

    /// Send a message to the queue (using queue's default flags)
    pub fn send(self: *MessageQueue, data: []const u8, priority: u32, timeout_ns: ?u64) !void {
        return self.sendWithFlags(data, priority, timeout_ns, self.attr.mq_flags);
    }

    /// Send a message to the queue with per-open descriptor flags (e.g. O_NONBLOCK)
    pub fn sendWithFlags(self: *MessageQueue, data: []const u8, priority: u32, timeout_ns: ?u64, open_flags: i32) !void {
        self.lock.acquire();
        defer self.lock.release();

        // Check message size before waiting
        if (data.len > @as(usize, @intCast(self.attr.mq_msgsize))) {
            return error.MessageTooLarge;
        }

        const O_NONBLOCK = 0x800;

        // Check if queue is full
        while (self.attr.mq_curmsgs >= self.attr.mq_maxmsg) {
            // Non-blocking mode?
            if ((open_flags & O_NONBLOCK) != 0) {
                return error.WouldBlock;
            }

            // Wait for space (with optional timeout)
            if (timeout_ns) |timeout| {
                if (!try self.send_cond.waitTimeout(&self.lock, timeout)) {
                    return error.TimedOut;
                }
            } else {
                try self.send_cond.wait(&self.lock);
            }
        }

        // Create message
        const msg = try Message.init(self.allocator, data, priority);
        errdefer msg.deinit(self.allocator);

        // Insert message in priority order (higher priority first)
        if (self.head == null) {
            // Empty queue
            self.head = msg;
            self.tail = msg;
        } else if (priority > self.head.?.priority) {
            // Insert at head
            msg.next = self.head;
            self.head = msg;
        } else {
            // Find insertion point
            var prev = self.head;
            var current = prev.?.next;

            while (current) |curr| {
                if (priority > curr.priority) {
                    break;
                }
                prev = current;
                current = curr.next;
            }

            // Insert after prev
            msg.next = current;
            prev.?.next = msg;

            if (current == null) {
                self.tail = msg;
            }
        }

        self.attr.mq_curmsgs += 1;

        // Wake up a waiting receiver
        self.recv_cond.signal();
    }

    /// Receive a message from the queue (using queue's default flags)
    pub fn receive(self: *MessageQueue, buffer: []u8, priority: ?*u32, timeout_ns: ?u64) !usize {
        return self.receiveWithFlags(buffer, priority, timeout_ns, self.attr.mq_flags);
    }

    /// Receive a message from the queue with per-open descriptor flags (validates buffer size BEFORE dequeuing)
    pub fn receiveWithFlags(self: *MessageQueue, buffer: []u8, priority: ?*u32, timeout_ns: ?u64, open_flags: i32) !usize {
        self.lock.acquire();
        defer self.lock.release();

        const O_NONBLOCK = 0x800;

        // POSIX requires msg_len >= mq_msgsize before waiting/dequeuing
        if (buffer.len < @as(usize, @intCast(self.attr.mq_msgsize))) {
            return error.BufferTooSmall;
        }

        // Wait for a message
        while (self.head == null) {
            // Non-blocking mode?
            if ((open_flags & O_NONBLOCK) != 0) {
                return error.WouldBlock;
            }

            // Wait for message (with optional timeout)
            if (timeout_ns) |timeout| {
                if (!try self.recv_cond.waitTimeout(&self.lock, timeout)) {
                    return error.TimedOut;
                }
            } else {
                try self.recv_cond.wait(&self.lock);
            }
        }

        // Peek head and verify buffer fits BEFORE removing message from queue
        const msg = self.head.?;
        if (buffer.len < msg.data.len) {
            return error.BufferTooSmall;
        }

        // Now safely dequeue message from head
        self.head = msg.next;
        if (self.head == null) {
            self.tail = null;
        }
        self.attr.mq_curmsgs -= 1;

        // Copy message data
        @memcpy(buffer[0..msg.data.len], msg.data);
        const len = msg.data.len;

        // Return priority if requested
        if (priority) |prio| {
            prio.* = msg.priority;
        }

        // Free message
        msg.deinit(self.allocator);

        // Wake up a waiting sender
        self.send_cond.signal();

        return len;
    }

    /// Get queue attributes
    pub fn getAttr(self: *MessageQueue) MqAttr {
        self.lock.acquire();
        defer self.lock.release();
        return self.attr;
    }

    /// Set queue attributes (only mq_flags can be changed)
    pub fn setAttr(self: *MessageQueue, new_attr: *const MqAttr, old_attr: ?*MqAttr) void {
        self.lock.acquire();
        defer self.lock.release();

        if (old_attr) |old| {
            old.* = self.attr;
        }

        // Only mq_flags can be modified
        self.attr.mq_flags = new_attr.mq_flags;
    }

    /// Increment reference count
    pub fn ref(self: *MessageQueue) void {
        _ = self.ref_count.fetchAdd(1, .Relaxed);
    }

    /// Decrement reference count and destroy if zero (AcqRel ensures prior writes are visible before deinit)
    pub fn unref(self: *MessageQueue) void {
        const old_count = self.ref_count.fetchSub(1, .AcqRel);
        if (old_count == 1) {
            self.deinit();
        }
    }
};

// ============================================================================
// Global Message Queue Registry
// ============================================================================

const MAX_QUEUES = 256;

var mqueue_registry: [MAX_QUEUES]?*MessageQueue = @as([MAX_QUEUES]?*MessageQueue, @splat(null));
var mqueue_lock = sync.Spinlock.init();

/// Open or create a message queue (returns a caller-owned reference)
pub fn mqOpen(
    allocator: Basics.Allocator,
    name: []const u8,
    flags: i32,
    mode: u32,
    attr: ?*const MqAttr,
) !*MessageQueue {
    const O_ACCMODE: i32 = 0x3;
    const O_WRONLY: i32 = 0x1;
    const O_RDWR: i32 = 0x2;
    const O_CREAT: i32 = 0x40;
    const O_EXCL: i32 = 0x80;

    if (name.len == 0 or name.len > MAX_MQ_NAME_LEN) return error.InvalidArgument;

    const current = process.getCurrent() orelse return error.NoCurrentProcess;
    const acc = flags & O_ACCMODE;
    const want_read = (acc == 0 or acc == O_RDWR);
    const want_write = (acc == O_WRONLY or acc == O_RDWR);

    mqueue_lock.acquire();
    defer mqueue_lock.release();

    // Look for existing queue
    for (mqueue_registry) |maybe_mq| {
        if (maybe_mq) |mq| {
            if (Basics.mem.eql(u8, mq.name, name)) {
                if ((flags & O_CREAT) != 0 and (flags & O_EXCL) != 0) {
                    return error.AlreadyExists;
                }
                if (!mq.checkPermission(current.euid, current.egid, want_read, want_write)) {
                    return error.PermissionDenied;
                }
                mq.ref();
                return mq;
            }
        }
    }

    // Queue doesn't exist
    if ((flags & O_CREAT) == 0) {
        return error.NotFound;
    }

    const queue_attr = if (attr) |a| a.* else MqAttr.init(10, 8192);
    if (queue_attr.mq_maxmsg <= 0 or queue_attr.mq_maxmsg > MAX_MQ_MAXMSG or
        queue_attr.mq_msgsize <= 0 or queue_attr.mq_msgsize > MAX_MQ_MSGSIZE)
    {
        return error.InvalidArgument;
    }

    const mq = try MessageQueue.init(
        allocator,
        name,
        queue_attr,
        current.euid,
        current.egid,
        mode,
    );

    // Find free slot: registry holds initial ref, add 1 ref for caller
    for (&mqueue_registry) |*slot| {
        if (slot.* == null) {
            slot.* = mq;
            mq.ref();
            return mq;
        }
    }

    // No free slots
    mq.deinit();
    return error.TooManyQueues;
}

/// Close a message queue
pub fn mqClose(mq: *MessageQueue) void {
    mq.unref();
}

/// Unlink (delete) a message queue
pub fn mqUnlink(name: []const u8) !void {
    const current = process.getCurrent() orelse return error.NoCurrentProcess;

    mqueue_lock.acquire();
    defer mqueue_lock.release();

    for (&mqueue_registry) |*slot| {
        if (slot.*) |mq| {
            if (Basics.mem.eql(u8, mq.name, name)) {
                if (current.euid != 0 and current.euid != mq.uid) {
                    return error.PermissionDenied;
                }
                slot.* = null;
                mq.unref();
                return;
            }
        }
    }

    return error.NotFound;
}

// ============================================================================
// Per-Process File Descriptor Mapping
// ============================================================================

const MAX_MQ_FDS = 1024;
const MqFdEntry = struct {
    fd: i32,
    owner_pid: u32,
    open_flags: i32,
    mq: *MessageQueue,
};

const MQ_FD_BASE: i32 = 1000;
var mq_fd_map: [MAX_MQ_FDS]?MqFdEntry = @as([MAX_MQ_FDS]?MqFdEntry, @splat(null));
var mq_fd_lock = sync.Spinlock.init();

/// Transfer caller-owned `mq` reference into a recycled per-process FD slot (no monotonic FD leak)
fn allocateMqFd(mq: *MessageQueue, owner_pid: u32, open_flags: i32) !i32 {
    mq_fd_lock.acquire();
    defer mq_fd_lock.release();

    for (&mq_fd_map, 0..) |*slot, idx| {
        if (slot.* == null) {
            const fd: i32 = MQ_FD_BASE + @as(i32, @intCast(idx));
            slot.* = .{
                .fd = fd,
                .owner_pid = owner_pid,
                .open_flags = open_flags,
                .mq = mq,
            };
            return fd;
        }
    }

    return error.TooManyOpenFiles;
}

/// Close and release all message queue descriptors owned by `pid` (called on process exit)
pub fn closeAllForProcess(pid: u32) void {
    mq_fd_lock.acquire();
    defer mq_fd_lock.release();

    for (&mq_fd_map) |*slot| {
        if (slot.*) |entry| {
            if (entry.owner_pid == pid) {
                slot.* = null;
                entry.mq.unref();
            }
        }
    }
}

fn getMqEntryFromFd(fd: i32, owner_pid: u32) ?MqFdEntry {
    if (fd < 0) return null;

    mq_fd_lock.acquire();
    defer mq_fd_lock.release();

    for (mq_fd_map) |maybe_entry| {
        if (maybe_entry) |entry| {
            if (entry.fd == fd and entry.owner_pid == owner_pid) {
                entry.mq.ref();
                return entry;
            }
        }
    }
    return null;
}

fn releaseMqFd(fd: i32, owner_pid: u32) !void {
    if (fd < 0) return error.BadFileDescriptor;

    mq_fd_lock.acquire();
    defer mq_fd_lock.release();

    for (&mq_fd_map) |*slot| {
        if (slot.*) |entry| {
            if (entry.fd == fd and entry.owner_pid == owner_pid) {
                slot.* = null;
                entry.mq.unref();
                return;
            }
        }
    }
    return error.BadFileDescriptor;
}

// ============================================================================
// Safe Userspace Pointer Validation Helpers
// ============================================================================

fn validateUserRange(addr: usize, len: usize) !void {
    if (addr == 0) return error.BadAddress;
    // Reject kernel-half addresses on x86-64/aarch64
    const USER_MAX: usize = 0x0000_7FFF_FFFF_FFFF;
    if (addr > USER_MAX) return error.BadAddress;
    const end = Basics.math.add(usize, addr, len) catch return error.BadAddress;
    if (end > USER_MAX) return error.BadAddress;
}

fn copyUserName(name_ptr: [*:0]const u8, out_buf: *[MAX_MQ_NAME_LEN + 1]u8) ![]const u8 {
    const base = @intFromPtr(name_ptr);
    try validateUserRange(base, 1);
    var i: usize = 0;
    while (i < MAX_MQ_NAME_LEN) : (i += 1) {
        try validateUserRange(base + i, 1);
        const ch = name_ptr[i];
        out_buf[i] = ch;
        if (ch == 0) return out_buf[0..i];
    }
    return error.NameTooLong;
}

// ============================================================================
// System Calls
// ============================================================================

/// Open message queue (mq_open syscall)
pub fn sysMqOpen(
    name: [*:0]const u8,
    flags: i32,
    mode: u32,
    attr: ?*const MqAttr,
) !i32 {
    const allocator = kheap.allocator();
    const current = process.getCurrent() orelse return error.NoCurrentProcess;

    var name_buf: [MAX_MQ_NAME_LEN + 1]u8 = undefined;
    const name_slice = try copyUserName(name, &name_buf);

    var local_attr: MqAttr = undefined;
    const attr_ptr: ?*const MqAttr = if (attr) |user_attr| blk: {
        try validateUserRange(@intFromPtr(user_attr), @sizeOf(MqAttr));
        local_attr = user_attr.*;
        break :blk &local_attr;
    } else null;

    const mq = try mqOpen(allocator, name_slice, flags, mode, attr_ptr);
    errdefer mq.unref();

    return try allocateMqFd(mq, current.pid, flags);
}

/// Close message queue (mq_close syscall)
pub fn sysMqClose(mqdes: i32) !void {
    const current = process.getCurrent() orelse return error.NoCurrentProcess;
    try releaseMqFd(mqdes, current.pid);
}

/// Unlink message queue (mq_unlink syscall)
pub fn sysMqUnlink(name: [*:0]const u8) !void {
    var name_buf: [MAX_MQ_NAME_LEN + 1]u8 = undefined;
    const name_slice = try copyUserName(name, &name_buf);
    try mqUnlink(name_slice);
}

/// Send message (mq_send syscall)
pub fn sysMqSend(
    mqdes: i32,
    msg_ptr: [*]const u8,
    msg_len: usize,
    msg_prio: u32,
) !void {
    return sysMqTimedsend(mqdes, msg_ptr, msg_len, msg_prio, 0);
}

/// Send message with timeout (mq_timedsend syscall)
pub fn sysMqTimedsend(
    mqdes: i32,
    msg_ptr: [*]const u8,
    msg_len: usize,
    msg_prio: u32,
    timeout_ns: u64,
) !void {
    const current = process.getCurrent() orelse return error.NoCurrentProcess;
    const entry = getMqEntryFromFd(mqdes, current.pid) orelse return error.BadFileDescriptor;
    defer entry.mq.unref();

    const acc = entry.open_flags & 0x3;
    if (acc == 0) return error.BadFileDescriptor; // Opened O_RDONLY
    if (msg_len > MAX_MQ_MSGSIZE) return error.MessageTooLarge;
    if (msg_len > 0) try validateUserRange(@intFromPtr(msg_ptr), msg_len);

    const kalloc = kheap.allocator();
    const kbuf = try kalloc.alloc(u8, msg_len);
    defer kalloc.free(kbuf);
    if (msg_len > 0) @memcpy(kbuf, msg_ptr[0..msg_len]);

    const timeout_opt: ?u64 = if (timeout_ns == 0) null else timeout_ns;
    try entry.mq.sendWithFlags(kbuf, msg_prio, timeout_opt, entry.open_flags);
}

/// Receive message (mq_receive syscall)
pub fn sysMqReceive(
    mqdes: i32,
    msg_ptr: [*]u8,
    msg_len: usize,
    msg_prio: ?*u32,
) !isize {
    return sysMqTimedreceive(mqdes, msg_ptr, msg_len, msg_prio, 0);
}

/// Receive message with timeout (mq_timedreceive syscall)
pub fn sysMqTimedreceive(
    mqdes: i32,
    msg_ptr: [*]u8,
    msg_len: usize,
    msg_prio: ?*u32,
    timeout_ns: u64,
) !isize {
    const current = process.getCurrent() orelse return error.NoCurrentProcess;
    const entry = getMqEntryFromFd(mqdes, current.pid) orelse return error.BadFileDescriptor;
    defer entry.mq.unref();

    const acc = entry.open_flags & 0x3;
    if (acc == 1) return error.BadFileDescriptor; // Opened O_WRONLY

    // POSIX allows any user buffer >= mq_msgsize (even > MAX_MQ_MSGSIZE);
    // cap the kernel receive buffer allocation to mq_msgsize.
    const mq_msgsize: usize = @intCast(entry.mq.attr.mq_msgsize);
    if (msg_len < mq_msgsize) return error.BufferTooSmall;
    if (mq_msgsize > 0) try validateUserRange(@intFromPtr(msg_ptr), mq_msgsize);
    if (msg_prio) |p| try validateUserRange(@intFromPtr(p), @sizeOf(u32));

    const kalloc = kheap.allocator();
    const kbuf = try kalloc.alloc(u8, mq_msgsize);
    defer kalloc.free(kbuf);

    var local_prio: u32 = 0;
    const timeout_opt: ?u64 = if (timeout_ns == 0) null else timeout_ns;
    const bytes_read = try entry.mq.receiveWithFlags(kbuf, &local_prio, timeout_opt, entry.open_flags);

    if (bytes_read > 0) @memcpy(msg_ptr[0..bytes_read], kbuf[0..bytes_read]);
    if (msg_prio) |p| p.* = local_prio;
    return @intCast(bytes_read);
}

/// Get queue attributes (mq_getattr syscall; reflects per-open O_NONBLOCK flag)
pub fn sysMqGetattr(mqdes: i32, attr: *MqAttr) !void {
    const current = process.getCurrent() orelse return error.NoCurrentProcess;
    try validateUserRange(@intFromPtr(attr), @sizeOf(MqAttr));
    const entry = getMqEntryFromFd(mqdes, current.pid) orelse return error.BadFileDescriptor;
    defer entry.mq.unref();

    const O_NONBLOCK: i32 = 0x800;
    var out = entry.mq.getAttr();
    out.mq_flags = entry.open_flags & O_NONBLOCK;
    attr.* = out;
}

/// Set queue attributes (mq_setattr syscall; updates per-open O_NONBLOCK on MqFdEntry)
pub fn sysMqSetattr(
    mqdes: i32,
    new_attr: *const MqAttr,
    old_attr: ?*MqAttr,
) !void {
    const current = process.getCurrent() orelse return error.NoCurrentProcess;
    try validateUserRange(@intFromPtr(new_attr), @sizeOf(MqAttr));
    if (old_attr) |old| try validateUserRange(@intFromPtr(old), @sizeOf(MqAttr));

    const O_NONBLOCK: i32 = 0x800;
    const local_new = new_attr.*;

    mq_fd_lock.acquire();
    defer mq_fd_lock.release();

    for (&mq_fd_map) |*slot| {
        if (slot.*) |*entry| {
            if (entry.fd == mqdes and entry.owner_pid == current.pid) {
                if (old_attr) |old| {
                    var prev = entry.mq.getAttr();
                    prev.mq_flags = entry.open_flags & O_NONBLOCK;
                    old.* = prev;
                }
                entry.open_flags = (entry.open_flags & ~O_NONBLOCK) | (local_new.mq_flags & O_NONBLOCK);
                return;
            }
        }
    }
    return error.BadFileDescriptor;
}

// ============================================================================
// Tests
// ============================================================================

test "message queue - create and destroy" {
    const testing = Basics.testing;
    const allocator = testing.allocator;

    const attr = MqAttr.init(10, 1024);
    var mq = try MessageQueue.init(allocator, "/test", attr, 1000, 1000, 0o644);
    defer mq.unref();

    try testing.expectEqual(@as(i32, 0), mq.attr.mq_curmsgs);
    try testing.expectEqual(@as(i32, 10), mq.attr.mq_maxmsg);
}

test "message queue - send and receive" {
    const testing = Basics.testing;
    const allocator = testing.allocator;

    const attr = MqAttr.init(10, 1024);
    var mq = try MessageQueue.init(allocator, "/test", attr, 1000, 1000, 0o644);
    defer mq.unref();

    // Send a message
    const msg = "Hello, World!";
    try mq.send(msg, 0, null);

    try testing.expectEqual(@as(i32, 1), mq.attr.mq_curmsgs);

    // Receive the message
    var buffer: [1024]u8 = undefined;
    const len = try mq.receive(&buffer, null, null);

    try testing.expectEqual(msg.len, len);
    try testing.expectEqualStrings(msg, buffer[0..len]);
    try testing.expectEqual(@as(i32, 0), mq.attr.mq_curmsgs);
}

test "message queue - priority ordering" {
    const testing = Basics.testing;
    const allocator = testing.allocator;

    const attr = MqAttr.init(10, 1024);
    var mq = try MessageQueue.init(allocator, "/test", attr, 1000, 1000, 0o644);
    defer mq.unref();

    // Send messages with different priorities
    try mq.send("Low", 1, null);
    try mq.send("High", 10, null);
    try mq.send("Medium", 5, null);

    // Should receive in priority order: High, Medium, Low
    var buffer: [1024]u8 = undefined;
    var prio: u32 = undefined;

    _ = try mq.receive(&buffer, &prio, null);
    try testing.expectEqual(@as(u32, 10), prio);

    _ = try mq.receive(&buffer, &prio, null);
    try testing.expectEqual(@as(u32, 5), prio);

    _ = try mq.receive(&buffer, &prio, null);
    try testing.expectEqual(@as(u32, 1), prio);
}

test "message queue - open and close" {
    const testing = Basics.testing;
    const allocator = testing.allocator;

    // Open/create queue
    const mq = try mqOpen(allocator, "/testq", 0x40, 0o644, null); // O_CREAT
    defer mqClose(mq);

    try testing.expectEqualStrings("/testq", mq.name);

    // Open existing queue
    const mq2 = try mqOpen(allocator, "/testq", 0, 0o644, null);
    defer mqClose(mq2);

    try testing.expectEqual(mq, mq2);
}
