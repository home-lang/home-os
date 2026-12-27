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

        // Use buddy allocator for larger allocations or slab fallback.
        // Pass @max(size, alignment) so alignment > PAGE_SIZE is satisfied by power-of-two buddy blocks.
        if (self.buddy_allocator) |buddy| {
            const req_size = @max(size, alignment);
            const mem = try buddy.alloc(req_size);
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

        // Route strictly by owning address range and validate slab stride alignment
        // (prevents interior slab pointers from corrupting the slab free list)
        if (self.ownsInSlab(ptr_addr)) {
            const offset = ptr_addr - self.slab_region_start;
            if ((offset % @sizeOf(SmallBlock)) != 0) return;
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
var boot_slab: SmallSlabAllocator = SmallSlabAllocator.init();
var boot_buddy: ?memory.BuddyAllocator = null;

/// Default boot heap slice sizes (256 KiB slab + 4 MiB buddy from PMM when available)
const BOOT_SLAB_PAGES: usize = 64;
const BOOT_BUDDY_PAGES: usize = 1024;

pub fn init() void {
    var heap = KernelHeap.init();

    // Wire slab and buddy allocators from physical memory allocator when available
    if (memory.getPhysicalAllocator()) |pmm| {
        if (pmm.allocPages(BOOT_SLAB_PAGES)) |slab_pages| {
            if (slab_pages.len > 0) {
                const slab_start = slab_pages[0];
                const slab_size = BOOT_SLAB_PAGES * memory.PAGE_SIZE;
                boot_slab = SmallSlabAllocator.init();
                const slab_ptr: [*]u8 = @ptrFromInt(slab_start);
                boot_slab.addMemory(slab_ptr[0..slab_size]);
                heap.setSlabAllocator(&boot_slab, slab_start, slab_size);
            }
        } else |_| {}

        if (pmm.allocPages(BOOT_BUDDY_PAGES)) |buddy_pages| {
            if (buddy_pages.len > 0) {
                const buddy_start = buddy_pages[0];
                const buddy_size = BOOT_BUDDY_PAGES * memory.PAGE_SIZE;
                boot_buddy = memory.BuddyAllocator.init(buddy_start, buddy_size);
                heap.setBuddyAllocator(&boot_buddy.?);
            }
        } else |_| {}
    }

    kernel_heap = heap;
}

/// Initialize kernel heap over explicit backing regions (usable in host tests & freestanding)
pub fn initWithRegions(slab_mem: []u8, buddy_mem: []u8) void {
    var heap = KernelHeap.init();

    if (slab_mem.len >= @sizeOf(SmallBlock)) {
        boot_slab = SmallSlabAllocator.init();
        boot_slab.addMemory(slab_mem);
        heap.setSlabAllocator(&boot_slab, @intFromPtr(slab_mem.ptr), slab_mem.len);
    }

    if (buddy_mem.len >= memory.PAGE_SIZE) {
        boot_buddy = memory.BuddyAllocator.init(@intFromPtr(buddy_mem.ptr), buddy_mem.len);
        heap.setBuddyAllocator(&boot_buddy.?);
    }

    kernel_heap = heap;
}

pub fn getHeap() ?*KernelHeap {
    if (kernel_heap) |*heap| return heap;
    return null;
}

/// Return a standard Zig Allocator backed by the global KernelHeap (for freestanding Ring 0 callers)
pub fn allocator() Basics.Allocator {
    return .{
        .ptr = undefined,
        .vtable = &kernel_heap_vtable,
    };
}

const kernel_heap_vtable = Basics.Allocator.VTable{
    .alloc = kheapAllocFn,
    .resize = kheapResizeFn,
    .remap = Basics.Allocator.noRemap,
    .free = kheapFreeFn,
};

fn kheapAllocFn(_: *anyopaque, len: usize, alignment: Basics.mem.Alignment, _: usize) ?[*]u8 {
    const heap = getHeap() orelse return null;
    const align_bytes = alignment.toByteUnits();
    const mem = heap.alloc(len, align_bytes) catch return null;
    return mem.ptr;
}

fn kheapResizeFn(_: *anyopaque, _: []u8, _: Basics.mem.Alignment, _: usize, _: usize) bool {
    return false;
}

fn kheapFreeFn(_: *anyopaque, mem: []u8, _: Basics.mem.Alignment, _: usize) void {
    const heap = getHeap() orelse return;
    heap.free(mem);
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
