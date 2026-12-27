// Home Programming Language - Physical Memory Manager
// Bridges physical page frame allocation to the kernel memory subsystem.

const memory = @import("memory.zig");

pub const PhysicalAddress = memory.PhysicalAddress;
pub const PAGE_SIZE = memory.PAGE_SIZE;

/// Allocate a single 4 KiB physical page frame.
pub fn allocPage() !PhysicalAddress {
    return memory.allocateFrame();
}

/// Free a single 4 KiB physical page frame.
pub fn freePage(addr: PhysicalAddress) void {
    memory.freeFrame(addr);
}

/// Allocate `count` contiguous 4 KiB physical page frames.
pub fn allocPages(count: usize) ![]PhysicalAddress {
    if (memory.getPhysicalAllocator()) |alloc| {
        return alloc.allocPages(count);
    }
    return error.NoPageAllocator;
}
