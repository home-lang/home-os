// Home OS Kernel - Namespace Isolation
// Provides container-style isolation for processes

const Basics = @import("basics");
const sync = @import("sync.zig");
const atomic = @import("atomic.zig");
const process = @import("process.zig");

// ============================================================================
// Namespace Types
// ============================================================================

pub const NamespaceType = enum(u32) {
    /// PID namespace (process isolation)
    CLONE_NEWPID = 0x20000000,
    /// Mount namespace (filesystem isolation)
    CLONE_NEWNS = 0x00020000,
    /// Network namespace (network stack isolation)
    CLONE_NEWNET = 0x40000000,
    /// IPC namespace (IPC isolation)
    CLONE_NEWIPC = 0x08000000,
    /// UTS namespace (hostname/domainname isolation)
    CLONE_NEWUTS = 0x04000000,
    /// User namespace (UID/GID isolation)
    CLONE_NEWUSER = 0x10000000,
    /// Cgroup namespace
    CLONE_NEWCGROUP = 0x02000000,
};

// ============================================================================
// PID Namespace
// ============================================================================

pub const PidNamespace = struct {
    /// Namespace ID
    id: u32,
    /// Parent namespace (null for root namespace)
    parent: ?*PidNamespace,
    /// Process counter (for allocating PIDs within namespace)
    next_pid: atomic.AtomicU32,
    /// Reference count
    refcount: atomic.AtomicU32,
    /// Lock for namespace operations
    lock: sync.Spinlock,
    /// Backing allocator when heap-allocated (null for stack-allocated instances)
    allocator: ?Basics.Allocator = null,

    pub fn init(parent: ?*PidNamespace) PidNamespace {
        return .{
            .id = allocateNamespaceId(),
            .parent = parent,
            .next_pid = atomic.AtomicU32.init(1), // PIDs start at 1
            .refcount = atomic.AtomicU32.init(1),
            .lock = sync.Spinlock.init(),
            .allocator = null,
        };
    }

    /// Allocate a PID within this namespace
    pub fn allocatePid(self: *PidNamespace) u32 {
        return self.next_pid.fetchAdd(1, .Relaxed);
    }

    /// Acquire reference
    pub fn acquire(self: *PidNamespace) void {
        _ = self.refcount.fetchAdd(1, .AcqRel);
    }

    /// Release reference (AcqRel; frees object when last ref drops and allocator is owned)
    pub fn release(self: *PidNamespace) void {
        var cur = self.refcount.load(.Acquire);
        while (true) {
            if (cur == 0) return;
            if (self.refcount.compareExchange(cur, cur - 1, .AcqRel, .Acquire)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
        if (cur == 1) {
            self.lock.acquire();
            self.next_pid.store(0, .Relaxed);
            const alloc = self.allocator;
            self.lock.release();
            if (alloc) |a| {
                a.destroy(self);
            }
        }
    }

    /// Translate PID to global PID
    pub fn translatePidToGlobal(self: *PidNamespace, local_pid: u32) u32 {
        _ = self;
        // For now, PIDs are global
        // In a full implementation, we'd maintain a mapping table
        return local_pid;
    }

    /// Translate global PID to local PID (or return null if not visible)
    pub fn translatePidToLocal(self: *PidNamespace, global_pid: u32) ?u32 {
        _ = self;
        // For now, all PIDs are visible
        // In a full implementation, we'd check namespace hierarchy
        return global_pid;
    }
};

// ============================================================================
// Mount Namespace
// ============================================================================

pub const MountNamespace = struct {
    /// Namespace ID
    id: u32,
    /// Root filesystem (vfs mount) - uses anyopaque for VFS module decoupling
    root: ?*anyopaque,
    /// List of mounts - uses anyopaque for mount table decoupling
    mounts: ?*anyopaque,
    /// Reference count
    refcount: atomic.AtomicU32,
    /// Lock for namespace operations
    lock: sync.RwLock,
    allocator: ?Basics.Allocator = null,

    pub fn init() MountNamespace {
        return .{
            .id = allocateNamespaceId(),
            .root = null,
            .mounts = null,
            .refcount = atomic.AtomicU32.init(1),
            .lock = sync.RwLock.init(),
            .allocator = null,
        };
    }

    pub fn acquire(self: *MountNamespace) void {
        _ = self.refcount.fetchAdd(1, .AcqRel);
    }

    pub fn release(self: *MountNamespace) void {
        var cur = self.refcount.load(.Acquire);
        while (true) {
            if (cur == 0) return;
            if (self.refcount.compareExchange(cur, cur - 1, .AcqRel, .Acquire)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
        if (cur == 1) {
            if (self.allocator) |a| {
                a.destroy(self);
            }
        }
    }
};

// ============================================================================
// Network Namespace
// ============================================================================

pub const NetworkNamespace = struct {
    /// Namespace ID
    id: u32,
    /// Network interfaces in this namespace - uses anyopaque for net module decoupling
    interfaces: ?*anyopaque,
    /// Routing table - uses anyopaque for routing module decoupling
    routing_table: ?*anyopaque,
    /// Reference count
    refcount: atomic.AtomicU32,
    /// Lock for namespace operations
    lock: sync.RwLock,
    allocator: ?Basics.Allocator = null,

    pub fn init() NetworkNamespace {
        return .{
            .id = allocateNamespaceId(),
            .interfaces = null,
            .routing_table = null,
            .refcount = atomic.AtomicU32.init(1),
            .lock = sync.RwLock.init(),
            .allocator = null,
        };
    }

    pub fn acquire(self: *NetworkNamespace) void {
        _ = self.refcount.fetchAdd(1, .AcqRel);
    }

    pub fn release(self: *NetworkNamespace) void {
        var cur = self.refcount.load(.Acquire);
        while (true) {
            if (cur == 0) return;
            if (self.refcount.compareExchange(cur, cur - 1, .AcqRel, .Acquire)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
        if (cur == 1) {
            if (self.allocator) |a| {
                a.destroy(self);
            }
        }
    }
};

// ============================================================================
// IPC Namespace
// ============================================================================

pub const IpcNamespace = struct {
    /// Namespace ID
    id: u32,
    /// Message queues
    mqueues: ?*anyopaque,
    /// Semaphores
    semaphores: ?*anyopaque,
    /// Shared memory segments
    shm_segments: ?*anyopaque,
    /// Reference count
    refcount: atomic.AtomicU32,
    /// Lock for namespace operations
    lock: sync.RwLock,
    allocator: ?Basics.Allocator = null,

    pub fn init() IpcNamespace {
        return .{
            .id = allocateNamespaceId(),
            .mqueues = null,
            .semaphores = null,
            .shm_segments = null,
            .refcount = atomic.AtomicU32.init(1),
            .lock = sync.RwLock.init(),
            .allocator = null,
        };
    }

    pub fn acquire(self: *IpcNamespace) void {
        _ = self.refcount.fetchAdd(1, .AcqRel);
    }

    pub fn release(self: *IpcNamespace) void {
        var cur = self.refcount.load(.Acquire);
        while (true) {
            if (cur == 0) return;
            if (self.refcount.compareExchange(cur, cur - 1, .AcqRel, .Acquire)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
        if (cur == 1) {
            if (self.allocator) |a| {
                a.destroy(self);
            }
        }
    }
};

// ============================================================================
// UTS Namespace (hostname/domainname)
// ============================================================================

pub const UtsNamespace = struct {
    /// Namespace ID
    id: u32,
    /// Hostname
    hostname: [256]u8,
    hostname_len: usize,
    /// Domain name
    domainname: [256]u8,
    domainname_len: usize,
    /// Reference count
    refcount: atomic.AtomicU32,
    /// Lock for namespace operations
    lock: sync.RwLock,
    allocator: ?Basics.Allocator = null,

    pub fn init() UtsNamespace {
        var ns = UtsNamespace{
            .id = allocateNamespaceId(),
            .hostname = @splat(0),
            .hostname_len = 0,
            .domainname = @splat(0),
            .domainname_len = 0,
            .refcount = atomic.AtomicU32.init(1),
            .lock = sync.RwLock.init(),
            .allocator = null,
        };

        // Default hostname
        const default_hostname = "localhost";
        @memcpy(ns.hostname[0..default_hostname.len], default_hostname);
        ns.hostname_len = default_hostname.len;
        ns.domainname_len = 0;

        return ns;
    }

    pub fn acquire(self: *UtsNamespace) void {
        _ = self.refcount.fetchAdd(1, .AcqRel);
    }

    pub fn release(self: *UtsNamespace) void {
        var cur = self.refcount.load(.Acquire);
        while (true) {
            if (cur == 0) return;
            if (self.refcount.compareExchange(cur, cur - 1, .AcqRel, .Acquire)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
        if (cur == 1) {
            if (self.allocator) |a| {
                a.destroy(self);
            }
        }
    }

    pub fn setHostname(self: *UtsNamespace, hostname: []const u8) !void {
        if (hostname.len > 255) return error.NameTooLong;

        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        @memcpy(self.hostname[0..hostname.len], hostname);
        self.hostname_len = hostname.len;
    }

    pub fn getHostname(self: *UtsNamespace) []const u8 {
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        return self.hostname[0..self.hostname_len];
    }
};

// ============================================================================
// Namespace Set (per-process)
// ============================================================================

pub const NamespaceSet = struct {
    pid_ns: *PidNamespace,
    mnt_ns: *MountNamespace,
    net_ns: *NetworkNamespace,
    ipc_ns: *IpcNamespace,
    uts_ns: *UtsNamespace,

    pub fn initDefault(allocator: Basics.Allocator) !*NamespaceSet {
        const ns_set = try allocator.create(NamespaceSet);
        errdefer allocator.destroy(ns_set);

        // Allocate default namespaces with complete errdefer rollback on OOM
        const pid_ns = try allocator.create(PidNamespace);
        errdefer allocator.destroy(pid_ns);
        pid_ns.* = PidNamespace.init(null);
        pid_ns.allocator = allocator;

        const mnt_ns = try allocator.create(MountNamespace);
        errdefer allocator.destroy(mnt_ns);
        mnt_ns.* = MountNamespace.init();
        mnt_ns.allocator = allocator;

        const net_ns = try allocator.create(NetworkNamespace);
        errdefer allocator.destroy(net_ns);
        net_ns.* = NetworkNamespace.init();
        net_ns.allocator = allocator;

        const ipc_ns = try allocator.create(IpcNamespace);
        errdefer allocator.destroy(ipc_ns);
        ipc_ns.* = IpcNamespace.init();
        ipc_ns.allocator = allocator;

        const uts_ns = try allocator.create(UtsNamespace);
        errdefer allocator.destroy(uts_ns);
        uts_ns.* = UtsNamespace.init();
        uts_ns.allocator = allocator;

        ns_set.* = .{
            .pid_ns = pid_ns,
            .mnt_ns = mnt_ns,
            .net_ns = net_ns,
            .ipc_ns = ipc_ns,
            .uts_ns = uts_ns,
        };

        return ns_set;
    }

    /// Clone namespace set, creating new namespaces based on flags (with full errdefer cleanup)
    pub fn clone(self: *NamespaceSet, allocator: Basics.Allocator, flags: u32) !*NamespaceSet {
        const new_set = try allocator.create(NamespaceSet);
        errdefer allocator.destroy(new_set);

        // Clone PID namespace if requested
        const cloned_pid = (flags & @intFromEnum(NamespaceType.CLONE_NEWPID)) != 0;
        const new_pid_ns = if (cloned_pid) blk: {
            const ns = try allocator.create(PidNamespace);
            ns.* = PidNamespace.init(self.pid_ns);
            ns.allocator = allocator;
            break :blk ns;
        } else blk: {
            self.pid_ns.acquire();
            break :blk self.pid_ns;
        };
        errdefer new_pid_ns.release();

        // Clone mount namespace if requested
        const cloned_mnt = (flags & @intFromEnum(NamespaceType.CLONE_NEWNS)) != 0;
        const new_mnt_ns = if (cloned_mnt) blk: {
            const ns = try allocator.create(MountNamespace);
            ns.* = MountNamespace.init();
            ns.allocator = allocator;
            ns.root = self.mnt_ns.root;
            ns.mounts = self.mnt_ns.mounts;
            break :blk ns;
        } else blk: {
            self.mnt_ns.acquire();
            break :blk self.mnt_ns;
        };
        errdefer new_mnt_ns.release();

        // Clone network namespace if requested
        const cloned_net = (flags & @intFromEnum(NamespaceType.CLONE_NEWNET)) != 0;
        const new_net_ns = if (cloned_net) blk: {
            const ns = try allocator.create(NetworkNamespace);
            ns.* = NetworkNamespace.init();
            ns.allocator = allocator;
            break :blk ns;
        } else blk: {
            self.net_ns.acquire();
            break :blk self.net_ns;
        };
        errdefer new_net_ns.release();

        // Clone IPC namespace if requested
        const cloned_ipc = (flags & @intFromEnum(NamespaceType.CLONE_NEWIPC)) != 0;
        const new_ipc_ns = if (cloned_ipc) blk: {
            const ns = try allocator.create(IpcNamespace);
            ns.* = IpcNamespace.init();
            ns.allocator = allocator;
            break :blk ns;
        } else blk: {
            self.ipc_ns.acquire();
            break :blk self.ipc_ns;
        };
        errdefer new_ipc_ns.release();

        // Clone UTS namespace if requested
        const cloned_uts = (flags & @intFromEnum(NamespaceType.CLONE_NEWUTS)) != 0;
        const new_uts_ns = if (cloned_uts) blk: {
            const ns = try allocator.create(UtsNamespace);
            ns.* = UtsNamespace.init();
            ns.allocator = allocator;
            ns.hostname_len = self.uts_ns.hostname_len;
            @memcpy(ns.hostname[0..ns.hostname_len], self.uts_ns.hostname[0..self.uts_ns.hostname_len]);
            break :blk ns;
        } else blk: {
            self.uts_ns.acquire();
            break :blk self.uts_ns;
        };
        errdefer new_uts_ns.release();

        new_set.* = .{
            .pid_ns = new_pid_ns,
            .mnt_ns = new_mnt_ns,
            .net_ns = new_net_ns,
            .ipc_ns = new_ipc_ns,
            .uts_ns = new_uts_ns,
        };

        return new_set;
    }

    /// Release all 5 namespace references, freeing any whose refcount reaches 0, and free self
    pub fn release(self: *NamespaceSet, allocator: Basics.Allocator) void {
        self.pid_ns.release();
        self.mnt_ns.release();
        self.net_ns.release();
        self.ipc_ns.release();
        self.uts_ns.release();
        allocator.destroy(self);
    }
};

// ============================================================================
// Global Namespace ID Allocation
// ============================================================================

var next_namespace_id = atomic.AtomicU32.init(1);

fn allocateNamespaceId() u32 {
    return next_namespace_id.fetchAdd(1, .Relaxed);
}

// ============================================================================
// Namespace Operations
// ============================================================================

/// Check if process can create new namespaces (requires CAP_SYS_ADMIN)
pub fn canCreateNamespace() bool {
    const capabilities = @import("capabilities.zig");
    return capabilities.hasCapability(.CAP_SYS_ADMIN);
}

/// Check if process can enter namespace (setns syscall)
pub fn canEnterNamespace(target_ns_id: u32) bool {
    _ = target_ns_id;
    const capabilities = @import("capabilities.zig");
    return capabilities.hasCapability(.CAP_SYS_ADMIN);
}

// ============================================================================
// Namespace File Info (for /proc/[pid]/ns/ files)
// ============================================================================

pub const NAMESPACE_FILE_MAGIC: u64 = 0x4E53_4649_4C45_3031;

/// Information stored in namespace file descriptors for setns()
pub const NamespaceFileInfo = struct {
    /// Magic tag identifying a genuine namespace file descriptor private_data
    magic: u64 = NAMESPACE_FILE_MAGIC,
    /// PID namespace reference (if applicable)
    pid_ns: ?*PidNamespace = null,
    /// Mount namespace reference (if applicable)
    mnt_ns: ?*MountNamespace = null,
    /// Network namespace reference (if applicable)
    net_ns: ?*NetworkNamespace = null,
    /// IPC namespace reference (if applicable)
    ipc_ns: ?*IpcNamespace = null,
    /// UTS namespace reference (if applicable)
    uts_ns: ?*UtsNamespace = null,

    pub fn init() NamespaceFileInfo {
        return .{};
    }

    pub fn release(self: *NamespaceFileInfo) void {
        if (self.pid_ns) |ns| ns.release();
        if (self.mnt_ns) |ns| ns.release();
        if (self.net_ns) |ns| ns.release();
        if (self.ipc_ns) |ns| ns.release();
        if (self.uts_ns) |ns| ns.release();
    }
};

// ============================================================================
// Tests
// ============================================================================

test "namespace ID allocation" {
    const id1 = allocateNamespaceId();
    const id2 = allocateNamespaceId();

    try Basics.testing.expect(id2 > id1);
}

test "PID namespace creation" {
    var ns = PidNamespace.init(null);

    try Basics.testing.expect(ns.refcount.load(.Relaxed) == 1);
    try Basics.testing.expect(ns.parent == null);

    const pid1 = ns.allocatePid();
    const pid2 = ns.allocatePid();

    try Basics.testing.expect(pid1 == 1);
    try Basics.testing.expect(pid2 == 2);
}

test "mount namespace creation" {
    var ns = MountNamespace.init();

    try Basics.testing.expect(ns.refcount.load(.Relaxed) == 1);

    ns.acquire();
    try Basics.testing.expect(ns.refcount.load(.Relaxed) == 2);

    ns.release();
    try Basics.testing.expect(ns.refcount.load(.Relaxed) == 1);
}

test "UTS namespace hostname" {
    var ns = UtsNamespace.init();

    const default_hostname = ns.getHostname();
    try Basics.testing.expectEqualStrings("localhost", default_hostname);

    try ns.setHostname("test-host");
    const new_hostname = ns.getHostname();
    try Basics.testing.expectEqualStrings("test-host", new_hostname);
}

test "namespace reference counting" {
    var ns = NetworkNamespace.init();

    try Basics.testing.expect(ns.refcount.load(.Relaxed) == 1);

    ns.acquire();
    ns.acquire();
    try Basics.testing.expect(ns.refcount.load(.Relaxed) == 3);

    ns.release();
    ns.release();
    try Basics.testing.expect(ns.refcount.load(.Relaxed) == 1);
}
