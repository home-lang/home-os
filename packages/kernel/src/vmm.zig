// Home Programming Language - Virtual Memory Manager
// Advanced memory management with COW, mmap, and shared memory

const Basics = @import("basics");
const memory = @import("memory.zig");
const paging = @import("paging.zig");
const atomic = @import("atomic.zig");
const sync = @import("sync.zig");
const kernel_protect = @import("kernel_protect.zig");

// ============================================================================
// Virtual Memory Area (VMA) - Memory Region
// ============================================================================

pub const VmaFlags = packed struct(u32) {
    read: bool = false,
    write: bool = false,
    execute: bool = false,
    shared: bool = false,
    stack: bool = false,
    heap: bool = false,
    mmap: bool = false,
    cow: bool = false, // Copy-On-Write
    locked: bool = false,
    _padding: u23 = 0,
};

pub const Vma = struct {
    start: u64,
    end: u64,
    flags: VmaFlags,
    file_offset: u64,
    refcount: atomic.AtomicU32,
    next: ?*Vma,
    prev: ?*Vma,

    pub fn init(start: u64, end: u64, flags: VmaFlags) Vma {
        return .{
            .start = start,
            .end = end,
            .flags = flags,
            .file_offset = 0,
            .refcount = atomic.AtomicU32.init(1),
            .next = null,
            .prev = null,
        };
    }

    pub fn size(self: *const Vma) u64 {
        return self.end - self.start;
    }

    pub fn contains(self: *const Vma, addr: u64) bool {
        return addr >= self.start and addr < self.end;
    }
};

// ============================================================================
// Virtual Memory Manager
// ============================================================================

pub const Vmm = struct {
    page_mapper: *paging.PageMapper,
    vma_list: ?*Vma,
    lock: sync.Spinlock,
    allocator: Basics.Allocator,

    pub fn init(allocator: Basics.Allocator) !*Vmm {
        const vmm = try allocator.create(Vmm);
        errdefer allocator.destroy(vmm);
        const mapper = try allocator.create(paging.PageMapper);
        errdefer allocator.destroy(mapper);
        mapper.* = try paging.PageMapper.init(allocator);
        vmm.* = .{
            .page_mapper = mapper,
            .vma_list = null,
            .lock = sync.Spinlock.init(),
            .allocator = allocator,
        };
        return vmm;
    }

    pub fn deinit(self: *Vmm) void {
        // Free all VMAs
        var vma = self.vma_list;
        while (vma) |v| {
            const next = v.next;
            self.allocator.destroy(v);
            vma = next;
        }
        self.page_mapper.deinit();
        self.allocator.destroy(self.page_mapper);
        self.allocator.destroy(self);
    }

    pub fn mapRegion(self: *Vmm, vaddr: u64, size: u64, flags: VmaFlags) !void {
        if (size == 0 or vaddr < memory.PAGE_SIZE or (vaddr & (memory.PAGE_SIZE - 1)) != 0) {
            return error.InvalidAddress;
        }
        // Enforce W^X
        if (flags.write and flags.execute) {
            return error.WriteAndExecuteNotAllowed;
        }
        const end = Basics.math.add(u64, vaddr, size) catch return error.InvalidAddress;
        if (end > USER_SPACE_END) {
            return error.InvalidAddress;
        }

        self.lock.acquire();
        defer self.lock.release();

        // Reject overlapping VMA regions
        var existing = self.vma_list;
        while (existing) |e| {
            if (vaddr < e.end and end > e.start) {
                return error.AlreadyMapped;
            }
            existing = e.next;
        }

        const vma = try self.allocator.create(Vma);
        errdefer self.allocator.destroy(vma);
        vma.* = Vma.init(vaddr, end, flags);

        // Map pages first so partial OOM never leaves a dangling VMA in vma_list
        try self.mapVmaPages(vma);

        // Insert into list only after all pages are mapped
        vma.next = self.vma_list;
        if (self.vma_list) |head| {
            head.prev = vma;
        }
        self.vma_list = vma;
    }

    fn mapVmaPages(self: *Vmm, vma: *Vma) !void {
        const page_flags = paging.PageFlags{
            .present = true,
            .writable = vma.flags.write,
            .user = true,
            .no_execute = !vma.flags.execute,
        };

        var addr = vma.start;
        errdefer {
            // Rollback any frames already mapped before the failing page
            var rb = vma.start;
            while (rb < addr) : (rb += memory.PAGE_SIZE) {
                if (self.page_mapper.getPhysicalAddress(rb)) |phys| {
                    self.page_mapper.unmap(rb) catch {};
                    if (@hasDecl(memory, "freeFrame")) {
                        memory.freeFrame(phys);
                    }
                } else |_| {}
            }
        }

        while (addr < vma.end) : (addr += memory.PAGE_SIZE) {
            const phys_frame = try memory.allocateFrame();
            errdefer {
                if (@hasDecl(memory, "freeFrame")) {
                    memory.freeFrame(phys_frame);
                }
            }
            try self.page_mapper.mapPage(addr, phys_frame, page_flags);
        }
    }

    pub fn handlePageFault(self: *Vmm, fault_addr: u64, write: bool) !void {
        self.lock.acquire();
        defer self.lock.release();

        const vma = self.findVma(fault_addr) orelse return error.AccessViolation;

        if (vma.flags.cow and write) {
            try self.handleCow(vma, fault_addr);
        } else {
            return error.AccessViolation;
        }
    }

    fn handleCow(self: *Vmm, vma: *Vma, fault_addr: u64) !void {
        // Enforce W^X: never create a writable + executable page on CoW
        if (vma.flags.execute) {
            return error.WriteAndExecuteNotAllowed;
        }

        const page_addr = memory.alignDown(fault_addr);

        // Allocate new frame
        const new_frame = try memory.allocateFrame();
        errdefer {
            if (@hasDecl(memory, "freeFrame")) {
                memory.freeFrame(new_frame);
            }
        }

        // Copy old page data to new frame
        const old_frame = try self.page_mapper.getPhysicalAddress(page_addr);
        const src: [*]const u8 = @ptrFromInt(old_frame);
        const dst: [*]u8 = @ptrFromInt(new_frame);
        @memcpy(dst[0..memory.PAGE_SIZE], src[0..memory.PAGE_SIZE]);

        // Remap page as writable, preserving NX (!vma.flags.execute)
        const flags = paging.PageFlags{
            .present = true,
            .writable = true,
            .user = true,
            .no_execute = !vma.flags.execute,
        };
        try self.page_mapper.mapPage(page_addr, new_frame, flags);

        // Invalidate TLB across CPUs so stale RO mapping is evicted
        paging.tlbShootdownAll(page_addr);

        // Atomically decrement per-physical-page refcount; free only when last reference drops
        paging.PageRefCount.inc(new_frame);
        if (paging.PageRefCount.dec(old_frame) == 0) {
            if (@hasDecl(memory, "freeFrame")) {
                memory.freeFrame(old_frame);
            }
        }
    }

    fn findVma(self: *Vmm, addr: u64) ?*Vma {
        var vma = self.vma_list;
        while (vma) |v| {
            if (v.contains(addr)) return v;
            vma = v.next;
        }
        return null;
    }
};

// ============================================================================
// Security - User Pointer Validation
// ============================================================================

/// User space address range for x86-64
const USER_SPACE_START: u64 = 0x0000_0000_0000_0000;
const USER_SPACE_END: u64 = 0x0000_7FFF_FFFF_FFFF;

/// Maximum sizes for syscall buffers
pub const MAX_READ_SIZE: usize = 0x7FFFF000; // 2GB - 4KB
pub const MAX_WRITE_SIZE: usize = 0x7FFFF000;
pub const MAX_PATH_LEN: usize = 4096;
pub const MAX_ARG_LEN: usize = 131072; // 128KB for execve args

/// Validate user address range assuming `current.address_space.lock` is ALREADY held
fn validateUserRangeLocked(current: *@import("process.zig").Process, addr: usize, len: usize, write: bool) !void {
    // Check for null pointer
    if (addr == 0) return error.InvalidAddress;

    // Check if in user space
    if (addr < USER_SPACE_START or addr >= USER_SPACE_END) {
        return error.InvalidAddress;
    }

    // Check for length/address overflow without underflowing USER_SPACE_END - len
    if (len > USER_SPACE_END or addr > USER_SPACE_END - len) {
        return error.InvalidAddress;
    }

    // Find VMA that contains this address range (caller already holds address_space.lock)
    const start_addr = addr;
    const end_addr = addr + len;

    var current_addr = start_addr;
    while (current_addr < end_addr) {
        const vma = current.address_space.findVmaLocked(current_addr) orelse {
            return error.NotMapped;
        };

        // Check permissions
        if (write and !vma.flags.write) {
            return error.AccessDenied;
        }
        if (!write and !vma.flags.read) {
            return error.AccessDenied;
        }

        // Move to next VMA if needed
        if (vma.end >= end_addr) {
            break; // Entire range covered
        }
        current_addr = vma.end;
    }
}

/// Validate that a user pointer is safe to access
pub fn validateUserPointer(addr: usize, len: usize, write: bool) !void {
    const process = @import("process.zig");

    if (addr == 0) return error.InvalidAddress;
    if (addr < USER_SPACE_START or addr >= USER_SPACE_END) return error.InvalidAddress;
    if (len > USER_SPACE_END or addr > USER_SPACE_END - len) return error.InvalidAddress;

    const current = process.getCurrentProcess() orelse return error.NoProcess;

    current.address_space.lock.acquire();
    defer current.address_space.lock.release();

    try validateUserRangeLocked(current, addr, len, write);
}

/// Copy data from user space to kernel space safely (holds address_space lock + SMAP stac/clac + fault fixup)
pub fn copyFromUser(dst: []u8, src_addr: usize, len: usize) !void {
    if (len > dst.len) return error.BufferTooSmall;
    if (len == 0) return;

    const process = @import("process.zig");
    const current = process.getCurrentProcess() orelse return error.NoProcess;

    current.address_space.lock.acquire();
    defer current.address_space.lock.release();

    try validateUserRangeLocked(current, src_addr, len, false);

    kernel_protect.beginUsercopy();
    defer kernel_protect.endUsercopy();

    const src: [*]const u8 = @ptrFromInt(src_addr);
    @memcpy(dst[0..len], src[0..len]);

    if (kernel_protect.consumeUsercopyFault()) {
        return error.UsercopyFault;
    }
}

/// Copy data from kernel space to user space safely (holds address_space lock + SMAP stac/clac + fault fixup)
pub fn copyToUser(dst_addr: usize, src: []const u8) !void {
    if (src.len == 0) return;

    const process = @import("process.zig");
    const current = process.getCurrentProcess() orelse return error.NoProcess;

    current.address_space.lock.acquire();
    defer current.address_space.lock.release();

    try validateUserRangeLocked(current, dst_addr, src.len, true);

    kernel_protect.beginUsercopy();
    defer kernel_protect.endUsercopy();

    const dst: [*]u8 = @ptrFromInt(dst_addr);
    @memcpy(dst[0..src.len], src);

    if (kernel_protect.consumeUsercopyFault()) {
        return error.UsercopyFault;
    }
}

/// Safely read a null-terminated string from user space (single-fetch page-by-page copy under lock + SMAP)
pub fn copyStringFromUser(allocator: Basics.Allocator, src_addr: usize, max_len: usize) ![]u8 {
    if (max_len == 0) return error.StringTooLong;

    const process = @import("process.zig");
    const current = process.getCurrentProcess() orelse return error.NoProcess;

    var buf = try allocator.alloc(u8, max_len);
    errdefer allocator.free(buf);

    var copied: usize = 0;
    while (copied < max_len) {
        const cur_addr = Basics.math.add(usize, src_addr, copied) catch return error.InvalidAddress;
        const page_off = cur_addr & (memory.PAGE_SIZE - 1);
        const page_rem = memory.PAGE_SIZE - page_off;
        const chunk = @min(page_rem, max_len - copied);

        current.address_space.lock.acquire();
        validateUserRangeLocked(current, cur_addr, chunk, false) catch |err| {
            current.address_space.lock.release();
            return err;
        };

        kernel_protect.beginUsercopy();
        var found_nul_at: ?usize = null;
        const src: [*]const u8 = @ptrFromInt(cur_addr);
        var i: usize = 0;
        while (i < chunk) : (i += 1) {
            // Single fetch from user memory into kernel buffer
            const b = @as(*const volatile u8, @ptrCast(&src[i])).*;
            if (b == 0) {
                found_nul_at = i;
                break;
            }
            buf[copied + i] = b;
        }
        const faulted = kernel_protect.consumeUsercopyFault();
        kernel_protect.endUsercopy();
        current.address_space.lock.release();

        if (faulted) return error.UsercopyFault;

        if (found_nul_at) |nul_off| {
            const exact = try allocator.alloc(u8, copied + nul_off);
            @memcpy(exact, buf[0 .. copied + nul_off]);
            allocator.free(buf);
            return exact;
        }
        copied += chunk;
    }

    return error.StringTooLong;
}

// ============================================================================
// Path Sanitization
// ============================================================================

/// Sanitize and validate a file path to prevent directory traversal attacks
pub fn sanitizePath(path: []const u8) !void {
    if (path.len == 0) return error.InvalidPath;
    if (path.len > MAX_PATH_LEN) return error.PathTooLong;

    // Check for null bytes in path
    if (Basics.mem.indexOfScalar(u8, path, 0)) |_| {
        return error.InvalidPath;
    }

    // Check each component for path traversal ("..") and double slashes ("//")
    var start: usize = 0;
    for (path, 0..) |c, i| {
        if (c == '/') {
            // Reject consecutive slashes ("//")
            if (i > 0 and path[i - 1] == '/') {
                return error.InvalidPath;
            }
        }
        if (c == '/' or i == path.len - 1) {
            const end = if (c == '/') i else i + 1;
            if (end > start) {
                const component = path[start..end];

                // Reject ".." components (path traversal)
                if (Basics.mem.eql(u8, component, "..")) {
                    return error.InvalidPath;
                }
            }

            start = i + 1;
        }
    }
}
