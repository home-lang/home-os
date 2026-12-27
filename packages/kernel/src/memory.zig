// Home Programming Language - Kernel Memory Management
// Low-level memory primitives for OS development

const std = @import("std");
const sync = @import("sync.zig");

/// Physical memory address
pub const PhysicalAddress = usize;

/// Virtual memory address
pub const VirtualAddress = usize;

/// Page size (4KB)
pub const PAGE_SIZE: usize = 4096;

/// Page alignment
pub const PAGE_ALIGN: usize = PAGE_SIZE;

// ============================================================================
// Address Translation
// ============================================================================

/// Convert virtual address to physical address
/// NOTE: Currently assumes identity mapping for kernel addresses.
/// In a full implementation with virtual memory, this would walk the page tables.
pub fn virtToPhys(virt: VirtualAddress) PhysicalAddress {
    // For kernel direct-mapped region, virtual == physical
    // This is a common setup where the kernel is identity-mapped
    return virt;
}

/// Convert physical address to virtual address
/// NOTE: Currently assumes identity mapping for kernel addresses.
pub fn physToVirt(phys: PhysicalAddress) VirtualAddress {
    // For kernel direct-mapped region, virtual == physical
    return phys;
}

/// Map a physical MMIO region to virtual address space
/// Returns the virtual address where the region is mapped
pub fn mapMmioRegion(phys: PhysicalAddress, size: usize) !VirtualAddress {
    _ = size; // Size would be used for page table mapping in full implementation

    // For now, with identity mapping, just return the physical address as virtual
    // In a full implementation, this would:
    // 1. Allocate virtual address space
    // 2. Create page table entries with cache-disabled flags
    // 3. Map the physical pages to virtual pages
    return phys;
}

/// Unmap an MMIO region
pub fn unmapMmioRegion(virt: VirtualAddress, size: usize) void {
    _ = virt;
    _ = size;

    // In a full implementation, this would:
    // 1. Remove page table entries
    // 2. Free virtual address space
    // 3. Invalidate TLB entries
}

// ============================================================================
// Memory-Mapped I/O (MMIO)
// ============================================================================

/// Type-safe memory-mapped I/O
pub fn MMIO(comptime T: type) type {
    return struct {
        const Self = @This();
        address: usize,

        /// Read from MMIO register
        pub fn read(self: Self) T {
            const ptr: *volatile T = @ptrFromInt(self.address);
            return ptr.*;
        }

        /// Write to MMIO register
        pub fn write(self: Self, value: T) void {
            const ptr: *volatile T = @ptrFromInt(self.address);
            ptr.* = value;
        }

        /// Modify MMIO register with function
        pub fn modify(self: Self, f: *const fn (T) T) void {
            self.write(f(self.read()));
        }

        /// Set specific bit
        pub fn setBit(self: Self, bit: comptime_int) void {
            comptime {
                if (bit >= @bitSizeOf(T)) {
                    @compileError("Bit index out of range");
                }
            }
            self.modify(struct {
                fn set(val: T) T {
                    return val | (@as(T, 1) << bit);
                }
            }.set);
        }

        /// Clear specific bit
        pub fn clearBit(self: Self, bit: comptime_int) void {
            comptime {
                if (bit >= @bitSizeOf(T)) {
                    @compileError("Bit index out of range");
                }
            }
            self.modify(struct {
                fn clear(val: T) T {
                    return val & ~(@as(T, 1) << bit);
                }
            }.clear);
        }
    };
}

// ============================================================================
// Hardware Register Abstraction
// ============================================================================

pub const RegisterSpec = struct {
    Type: type,
    address: usize,
    bits: comptime_int,
    read_only: bool = false,
    write_only: bool = false,
};

pub const Register = struct {
    pub fn define(comptime spec: RegisterSpec) type {
        return struct {
            const Self = @This();
            mmio: MMIO(spec.Type),

            pub fn init(address: usize) Self {
                return .{ .mmio = .{ .address = address } };
            }

            pub fn read(self: Self) spec.Type {
                comptime {
                    if (spec.write_only) {
                        @compileError("Cannot read from write-only register");
                    }
                }
                return self.mmio.read();
            }

            pub fn write(self: Self, value: spec.Type) void {
                comptime {
                    if (spec.read_only) {
                        @compileError("Cannot write to read-only register");
                    }
                }
                self.mmio.write(value);
            }

            pub fn setBit(self: Self, comptime bit: comptime_int) void {
                comptime {
                    if (spec.read_only) {
                        @compileError("Cannot write to read-only register");
                    }
                }
                self.mmio.setBit(bit);
            }

            pub fn clearBit(self: Self, comptime bit: comptime_int) void {
                comptime {
                    if (spec.read_only) {
                        @compileError("Cannot write to read-only register");
                    }
                }
                self.mmio.clearBit(bit);
            }
        };
    }
};

// ============================================================================
// Page Alignment Utilities
// ============================================================================

/// Align address down to page boundary
pub fn alignDown(addr: usize) usize {
    return addr & ~(PAGE_SIZE - 1);
}

/// Align address up to page boundary (saturates on overflow)
pub fn alignUp(addr: usize) usize {
    const sum = std.math.add(usize, addr, PAGE_SIZE - 1) catch return std.math.maxInt(usize) & ~(PAGE_SIZE - 1);
    return sum & ~(PAGE_SIZE - 1);
}

/// Checked alignUp returning error.Overflow on wrap
pub fn alignUpChecked(addr: usize) !usize {
    const sum = std.math.add(usize, addr, PAGE_SIZE - 1) catch return error.Overflow;
    return sum & ~(PAGE_SIZE - 1);
}

/// Check if address is page-aligned
pub fn isAligned(addr: usize) bool {
    return (addr & (PAGE_SIZE - 1)) == 0;
}

/// Get number of pages needed for size (overflow-safe)
pub fn pageCount(size: usize) usize {
    if (size == 0) return 0;
    const sum = std.math.add(usize, size, PAGE_SIZE - 1) catch return (std.math.maxInt(usize) / PAGE_SIZE) + 1;
    return sum / PAGE_SIZE;
}

// ============================================================================
// Bump Allocator (for early boot)
// ============================================================================

pub const BumpAllocator = struct {
    current: usize,
    limit: usize,
    lock: sync.Spinlock,

    pub fn init(start: usize, size: usize) @This() {
        return .{
            .current = start,
            .limit = std.math.add(usize, start, size) catch std.math.maxInt(usize),
            .lock = sync.Spinlock.init(),
        };
    }

    pub fn alloc(self: *@This(), size: usize, alignment: usize) ![]u8 {
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) {
            return error.InvalidAlignment;
        }

        self.lock.acquire();
        defer self.lock.release();

        // Overflow-safe alignForward
        const mask = alignment - 1;
        const bumped = std.math.add(usize, self.current, mask) catch return error.OutOfMemory;
        const aligned = bumped & ~mask;

        const new_current = std.math.add(usize, aligned, size) catch return error.OutOfMemory;
        if (new_current > self.limit) {
            return error.OutOfMemory;
        }

        self.current = new_current;
        const ptr: [*]u8 = @ptrFromInt(aligned);
        return ptr[0..size];
    }

    pub fn allocPage(self: *@This()) !PhysicalAddress {
        const mem = try self.alloc(PAGE_SIZE, PAGE_ALIGN);
        return @intFromPtr(mem.ptr);
    }

    pub fn allocPages(self: *@This(), count: usize) ![]PhysicalAddress {
        const total_bytes = std.math.mul(usize, count, PAGE_SIZE) catch return error.OutOfMemory;
        const array_bytes = std.math.mul(usize, count, @sizeOf(PhysicalAddress)) catch return error.OutOfMemory;

        const mem = try self.alloc(total_bytes, PAGE_ALIGN);
        const base = @intFromPtr(mem.ptr);

        const array_mem = try self.alloc(array_bytes, @alignOf(PhysicalAddress));
        const pages: [*]PhysicalAddress = @ptrCast(@alignCast(array_mem.ptr));

        for (0..count) |i| {
            pages[i] = base + (i * PAGE_SIZE);
        }
        return pages[0..count];
    }

    pub fn reset(self: *@This(), start: usize) void {
        self.lock.acquire();
        defer self.lock.release();
        self.current = start;
    }
};

// ============================================================================
// Slab Allocator (for fixed-size objects)
// ============================================================================

pub fn SlabAllocator(comptime T: type) type {
    return struct {
        const Self = @This();
        const Slab = struct {
            next: ?*Slab,
        };

        free_list: ?*Slab,
        lock: sync.Spinlock,

        pub fn init() Self {
            return .{
                .free_list = null,
                .lock = sync.Spinlock.init(),
            };
        }

        pub fn alloc(self: *Self) !*T {
            self.lock.acquire();
            defer self.lock.release();

            if (self.free_list) |slab| {
                self.free_list = slab.next;
                const ptr: *T = @ptrCast(@alignCast(slab));
                return ptr;
            }

            return error.OutOfMemory;
        }

        pub fn free(self: *Self, ptr: *T) void {
            self.lock.acquire();
            defer self.lock.release();

            const slab: *Slab = @ptrCast(@alignCast(ptr));
            slab.next = self.free_list;
            self.free_list = slab;
        }

        pub fn addMemory(self: *Self, memory: []u8) void {
            comptime {
                if (@sizeOf(T) < @sizeOf(Slab)) {
                    @compileError("Type too small for slab allocator");
                }
            }

            self.lock.acquire();
            defer self.lock.release();

            const req_align = @max(@alignOf(T), @alignOf(Slab));
            const stride = std.mem.alignForward(usize, @sizeOf(T), req_align);
            const raw_start = @intFromPtr(memory.ptr);
            const aligned_start = std.mem.alignForward(usize, raw_start, req_align);
            const end_addr = std.math.add(usize, raw_start, memory.len) catch return;
            if (aligned_start >= end_addr) return;

            const usable_len = end_addr - aligned_start;
            const count = usable_len / stride;

            for (0..count) |i| {
                const slot_addr = aligned_start + (i * stride);
                const slab: *Slab = @ptrFromInt(slot_addr);
                slab.next = self.free_list;
                self.free_list = slab;
            }
        }
    };
}

// ============================================================================
// Buddy Allocator (for variable-size allocations)
// ============================================================================

pub const BuddyAllocator = struct {
    const MAX_ORDER: usize = 11; // Up to 8MB blocks
    const Block = struct {
        next: ?*Block,
    };

    free_lists: [MAX_ORDER]?*Block,
    base_address: usize,
    total_size: usize,
    lock: sync.Spinlock,

    pub fn init(base: usize, size: usize) @This() {
        var self = BuddyAllocator{
            .free_lists = @as([MAX_ORDER]?*Block, @splat(null)),
            .base_address = base,
            .total_size = size,
            .lock = sync.Spinlock.init(),
        };

        if (base == 0 or size < PAGE_SIZE) {
            return self;
        }

        const aligned_base = std.mem.alignForward(usize, base, PAGE_SIZE);
        const end = std.math.add(usize, base, size) catch return self;
        if (aligned_base >= end) return self;

        self.base_address = aligned_base;
        self.total_size = (end - aligned_base) & ~@as(usize, PAGE_SIZE - 1);

        // Seed maximal aligned power-of-two blocks across [0, total_size)
        var offset: usize = 0;
        while (offset < self.total_size) {
            const remaining = self.total_size - offset;
            var order: usize = MAX_ORDER - 1;
            while (order > 0) : (order -= 1) {
                const blk_size = orderToSize(order);
                if (blk_size <= remaining and (offset & (blk_size - 1)) == 0) {
                    break;
                }
            }
            const blk_size = orderToSize(order);
            if (blk_size > remaining) break;

            const block: *Block = @ptrFromInt(self.base_address + offset);
            block.next = self.free_lists[order];
            self.free_lists[order] = block;
            offset += blk_size;
        }

        return self;
    }

    pub fn contains(self: *const @This(), addr: usize) bool {
        const end = std.math.add(usize, self.base_address, self.total_size) catch std.math.maxInt(usize);
        return addr >= self.base_address and addr < end;
    }

    pub fn alloc(self: *@This(), size: usize) ![]u8 {
        self.lock.acquire();
        defer self.lock.release();

        const order = try sizeToOrderChecked(size);

        // Find smallest available block
        for (order..MAX_ORDER) |current_order| {
            if (self.free_lists[current_order]) |block| {
                self.free_lists[current_order] = block.next;

                // Split larger blocks
                var split_order = current_order;
                while (split_order > order) {
                    split_order -= 1;
                    const buddy_addr = @intFromPtr(block) + orderToSize(split_order);
                    const buddy: *Block = @ptrFromInt(buddy_addr);
                    buddy.next = self.free_lists[split_order];
                    self.free_lists[split_order] = buddy;
                }

                const ptr: [*]u8 = @ptrCast(block);
                return ptr[0..orderToSize(order)];
            }
        }

        return error.OutOfMemory;
    }

    pub fn free(self: *@This(), memory: []u8) void {
        if (memory.len == 0) return;

        self.lock.acquire();
        defer self.lock.release();

        const raw_addr = @intFromPtr(memory.ptr);
        if (raw_addr < self.base_address) return;
        var rel = raw_addr - self.base_address;
        if (rel >= self.total_size) return;

        var order = sizeToOrderChecked(memory.len) catch return;
        const init_blk_size = orderToSize(order);

        // Reject unaligned or out-of-bounds frees
        if ((rel & (init_blk_size - 1)) != 0) return;
        if (rel + init_blk_size > self.total_size) return;

        // Reject double-free (prevents cycles in free_lists)
        const target_addr = self.base_address + rel;
        if (self.isAlreadyFree(target_addr, init_blk_size)) return;

        // Coalesce with buddy blocks using base-relative offsets
        while (order < MAX_ORDER - 1) {
            const blk_size = orderToSize(order);
            const buddy_rel = rel ^ blk_size;
            if (buddy_rel >= self.total_size or buddy_rel + blk_size > self.total_size) {
                break;
            }
            const buddy_addr = self.base_address + buddy_rel;
            if (!self.removeBuddy(buddy_addr, order)) {
                break;
            }

            // Merge with buddy
            rel = @min(rel, buddy_rel);
            order += 1;
        }

        // Add to free list
        const block: *Block = @ptrFromInt(self.base_address + rel);
        block.next = self.free_lists[order];
        self.free_lists[order] = block;
    }

    fn isAlreadyFree(self: *const @This(), addr: usize, size: usize) bool {
        const addr_end = addr + size;
        for (0..MAX_ORDER) |ord| {
            const ord_size = orderToSize(ord);
            var cur = self.free_lists[ord];
            while (cur) |blk| {
                const blk_addr = @intFromPtr(blk);
                const blk_end = blk_addr + ord_size;
                if (addr < blk_end and addr_end > blk_addr) {
                    return true;
                }
                cur = blk.next;
            }
        }
        return false;
    }

    fn removeBuddy(self: *@This(), addr: usize, order: usize) bool {
        var current = &self.free_lists[order];
        while (current.*) |block| {
            if (@intFromPtr(block) == addr) {
                current.* = block.next;
                return true;
            }
            current = &block.next;
        }
        return false;
    }

    fn orderToSize(order: usize) usize {
        return PAGE_SIZE << @intCast(order);
    }

    fn sizeToOrderChecked(size: usize) !usize {
        const max_block_size = orderToSize(MAX_ORDER - 1);
        if (size > max_block_size) return error.AllocationTooLarge;

        var order: usize = 0;
        var block_size = PAGE_SIZE;
        while (block_size < size and order < MAX_ORDER - 1) {
            block_size <<= 1;
            order += 1;
        }
        return order;
    }
};

// ============================================================================
// Page Allocator Interface
// ============================================================================

pub const PageAllocator = struct {
    allocator_type: enum { Bump, Buddy },
    bump: ?BumpAllocator,
    buddy: ?BuddyAllocator,

    pub fn initBump(start: usize, size: usize) @This() {
        return .{
            .allocator_type = .Bump,
            .bump = BumpAllocator.init(start, size),
            .buddy = null,
        };
    }

    pub fn initBuddy(base: usize, size: usize) @This() {
        return .{
            .allocator_type = .Buddy,
            .bump = null,
            .buddy = BuddyAllocator.init(base, size),
        };
    }

    pub fn allocPage(self: *@This()) !PhysicalAddress {
        return switch (self.allocator_type) {
            .Bump => self.bump.?.allocPage(),
            .Buddy => {
                const mem = try self.buddy.?.alloc(PAGE_SIZE);
                return @intFromPtr(mem.ptr);
            },
        };
    }

    pub fn allocPages(self: *@This(), count: usize) ![]PhysicalAddress {
        return switch (self.allocator_type) {
            .Bump => self.bump.?.allocPages(count),
            .Buddy => {
                const total_bytes = std.math.mul(usize, count, PAGE_SIZE) catch return error.OutOfMemory;
                const array_bytes = std.math.mul(usize, count, @sizeOf(PhysicalAddress)) catch return error.OutOfMemory;

                const mem = try self.buddy.?.alloc(total_bytes);
                errdefer self.buddy.?.free(mem);
                const base = @intFromPtr(mem.ptr);

                const array_mem = try self.buddy.?.alloc(array_bytes);
                const pages: [*]PhysicalAddress = @ptrCast(@alignCast(array_mem.ptr));

                for (0..count) |i| {
                    pages[i] = base + (i * PAGE_SIZE);
                }
                return pages[0..count];
            },
        };
    }

    pub fn freePage(self: *@This(), addr: PhysicalAddress) void {
        if (self.allocator_type == .Buddy) {
            const ptr: [*]u8 = @ptrFromInt(addr);
            self.buddy.?.free(ptr[0..PAGE_SIZE]);
        }
        // Bump allocator doesn't support freeing
    }
};

// ============================================================================
// Global Physical Memory Allocator
// ============================================================================

var global_pmm: ?PageAllocator = null;
var global_pmm_lock = sync.IrqSpinlock.init();

/// Initialize global physical memory allocator for [start_addr, end_addr)
pub fn initPhysicalAllocator(start_addr: usize, end_addr: usize) !void {
    if (end_addr <= start_addr) return error.InvalidMemoryRange;
    const aligned_start = try alignUpChecked(start_addr);
    if (end_addr <= aligned_start) return error.InvalidMemoryRange;
    const size = end_addr - aligned_start;
    if (size < PAGE_SIZE) return error.InvalidMemoryRange;

    const saved_irq = global_pmm_lock.acquire();
    defer global_pmm_lock.release(saved_irq);

    global_pmm = PageAllocator.initBump(aligned_start, size);
}

pub fn getPhysicalAllocator() ?*PageAllocator {
    const saved_irq = global_pmm_lock.acquire();
    defer global_pmm_lock.release(saved_irq);
    if (global_pmm) |*pmm| return pmm;
    return null;
}

/// Allocate a single 4 KiB physical frame from the global physical memory allocator
pub fn allocateFrame() !PhysicalAddress {
    const saved_irq = global_pmm_lock.acquire();
    defer global_pmm_lock.release(saved_irq);
    if (global_pmm) |*pmm| {
        return try pmm.allocPage();
    }
    return error.NoPageAllocator;
}

/// Free a single 4 KiB physical frame back to the global physical memory allocator
pub fn freeFrame(addr: PhysicalAddress) void {
    const saved_irq = global_pmm_lock.acquire();
    defer global_pmm_lock.release(saved_irq);
    if (global_pmm) |*pmm| {
        pmm.freePage(addr);
    }
}

// Tests
test "MMIO operations" {
    var value: u32 = 0x12345678;
    const mmio = MMIO(u32){ .address = @intFromPtr(&value) };

    try std.testing.expectEqual(@as(u32, 0x12345678), mmio.read());

    mmio.write(0xABCDEF00);
    try std.testing.expectEqual(@as(u32, 0xABCDEF00), value);

    mmio.setBit(0);
    try std.testing.expectEqual(@as(u32, 0xABCDEF01), value);
}

test "page alignment" {
    try std.testing.expectEqual(@as(usize, 0x1000), alignDown(0x1234));
    try std.testing.expectEqual(@as(usize, 0x2000), alignUp(0x1234));
    try std.testing.expect(isAligned(0x1000));
    try std.testing.expect(!isAligned(0x1234));
    try std.testing.expectEqual(@as(usize, 2), pageCount(0x1234));
}

test "bump allocator" {
    var bump = BumpAllocator.init(0x100000, 0x10000);

    const mem1 = try bump.alloc(1024, 8);
    try std.testing.expectEqual(@as(usize, 1024), mem1.len);

    const page = try bump.allocPage();
    try std.testing.expect(isAligned(page));
}

test "slab allocator" {
    const TestStruct = struct {
        value: u64,
        next: u64,
    };

    var slab = SlabAllocator(TestStruct).init();

    // Add some memory
    var memory: [1024]u8 align(@alignOf(TestStruct)) = undefined;
    slab.addMemory(&memory);

    // Allocate objects
    const obj1 = try slab.alloc();
    obj1.value = 42;

    const obj2 = try slab.alloc();
    obj2.value = 123;

    // Free and reuse
    slab.free(obj1);
    const obj3 = try slab.alloc();
    try std.testing.expectEqual(@intFromPtr(obj1), @intFromPtr(obj3));
}
