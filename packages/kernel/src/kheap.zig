// Home Programming Language - Kernel Heap
// General-purpose kernel memory allocator with concrete slab + buddy integration

const Basics = @import("basics");
const memory = @import("memory.zig");
const atomic = @import("atomic.zig");
const sync = @import("sync.zig");

// ============================================================================
// Concrete Slab Block Pool (4 KiB fixed blocks)
// ============================================================================

pub const SmallBlock = struct {
    data: [4096]u8 align(16),
};

pub const SmallSlabAllocator = memory.SlabAllocator(SmallBlock);

// ============================================================================
// Kernel Heap
// ============================================================================

pub const KernelHeap = struct {
    slab_allocator: ?*SmallSlabAllocator,
    slab_region_start: usize,
    slab_region_end: usize,
    buddy_allocator: ?*memory.BuddyAllocator,
    lock: sync.Spinlock,
    total_allocated: atomic.AtomicUsize,
    total_freed: atomic.AtomicUsize,

    pub fn init() KernelHeap {
        return .{
            .slab_allocator = null,
            .slab_region_start = 0,
            .slab_region_end = 0,
            .buddy_allocator = null,
            .lock = sync.Spinlock.init(),
            .total_allocated = atomic.AtomicUsize.init(0),
            .total_freed = atomic.AtomicUsize.init(0),
        };
    }

    pub fn setSlabAllocator(self: *KernelHeap, slab: *SmallSlabAllocator, region_start: usize, region_size: usize) void {
        self.lock.acquire();
        defer self.lock.release();
        self.slab_allocator = slab;
        self.slab_region_start = region_start;
        self.slab_region_end = region_start +| region_size;
    }

    pub fn setBuddyAllocator(self: *KernelHeap, buddy: *memory.BuddyAllocator) void {
        self.lock.acquire();
        defer self.lock.release();
        self.buddy_allocator = buddy;
    }

    fn ownsInSlab(self: *const KernelHeap, addr: usize) bool {
        return self.slab_allocator != null and
            self.slab_region_end > self.slab_region_start and
            addr >= self.slab_region_start and
            addr < self.slab_region_end;
    }

    pub fn alloc(self: *KernelHeap, size: usize, alignment: usize) ![]u8 {
        if (size == 0) return error.InvalidSize;
        if (alignment == 0 or (alignment & (alignment - 1)) != 0) return error.InvalidAlignment;

        self.lock.acquire();
        defer self.lock.release();

        // Use concrete slab for small allocations that satisfy slab alignment (<= 16B)
        if (size <= @sizeOf(SmallBlock) and alignment <= @alignOf(SmallBlock)) {
            if (self.slab_allocator) |slab| {
                if (slab.alloc()) |block| {
                    _ = self.total_allocated.fetchAdd(size, .Relaxed);
                    return block.data[0..size];
                } else |_| {
                    // Fall through to buddy allocator when slab is exhausted
                }
            }
        }

        // Use buddy allocator for larger allocations or slab fallback
        if (self.buddy_allocator) |buddy| {
            const mem = try buddy.alloc(size);
            _ = self.total_allocated.fetchAdd(size, .Relaxed);
            return mem[0..size];
        }

        return error.OutOfMemory;
    }

    pub fn free(self: *KernelHeap, ptr: []u8) void {
        if (ptr.len == 0) return;

        self.lock.acquire();
        defer self.lock.release();

        const ptr_addr = @intFromPtr(ptr.ptr);

        // Route strictly by owning address range (prevents freeing buddy fallback blocks into slab)
        if (self.ownsInSlab(ptr_addr)) {
            if (self.slab_allocator) |slab| {
                const block: *SmallBlock = @ptrCast(@alignCast(ptr.ptr));
                slab.free(block);
                _ = self.total_freed.fetchAdd(ptr.len, .Relaxed);
                return;
            }
        }

        if (self.buddy_allocator) |buddy| {
            if (buddy.contains(ptr_addr)) {
                buddy.free(ptr);
                _ = self.total_freed.fetchAdd(ptr.len, .Relaxed);
            }
        }
    }

    pub fn getStats(self: *const KernelHeap) HeapStats {
        return .{
            .allocated = self.total_allocated.load(.Relaxed),
            .freed = self.total_freed.load(.Relaxed),
        };
    }
};

pub const HeapStats = struct {
    allocated: usize,
    freed: usize,

    pub fn inUse(self: HeapStats) usize {
        return self.allocated -| self.freed;
    }
};

var kernel_heap: ?KernelHeap = null;

pub fn init() void {
    kernel_heap = KernelHeap.init();
}

pub fn getHeap() ?*KernelHeap {
    if (kernel_heap) |*heap| return heap;
    return null;
}

pub fn alloc(size: usize) ![]u8 {
    if (kernel_heap) |*heap| {
        return heap.alloc(size, 8);
    }
    return error.HeapNotInitialized;
}

pub fn free(ptr: []u8) void {
    if (kernel_heap) |*heap| {
        heap.free(ptr);
    }
}
