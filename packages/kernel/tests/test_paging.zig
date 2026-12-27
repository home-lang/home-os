// Home OS Kernel - Paging & COW Tests
// Imports real kernel paging and COW modules to verify page-table flag invariants and COW ref transitions.

const std = @import("std");
const Basics = @import("basics");
const kernel = @import("kernel");
const paging = kernel.paging;
const cow = kernel.cow;
const memory = kernel.memory;

test "PageFlags size and bit layout invariants" {
    try Basics.testing.expectEqual(@as(usize, 8), @sizeOf(paging.PageFlags));
    try Basics.testing.expectEqual(@as(usize, 64), @bitSizeOf(paging.PageFlags));

    var entry = paging.PageFlags.new(0x0000_0000_0020_1000, .{
        .writable = true,
        .user = true,
        .no_execute = true,
    });
    try Basics.testing.expect(entry.present);
    try Basics.testing.expect(entry.writable);
    try Basics.testing.expect(entry.user);
    try Basics.testing.expect(entry.no_execute);
    try Basics.testing.expectEqual(@as(u64, 0x0000_0000_0020_1000), entry.getAddress());

    // Updating address must preserve permission flags
    entry.setAddress(0x0000_0000_DEAD_F000);
    try Basics.testing.expectEqual(@as(u64, 0x0000_0000_DEAD_F000), entry.getAddress());
    try Basics.testing.expect(entry.present);
    try Basics.testing.expect(entry.writable);
    try Basics.testing.expect(entry.user);
    try Basics.testing.expect(entry.no_execute);
}

test "PageFlags W^X separation" {
    const code_entry = paging.PageFlags.new(0x1000, .{
        .writable = false,
        .user = true,
        .no_execute = false,
    });
    try Basics.testing.expect(!code_entry.writable);
    try Basics.testing.expect(!code_entry.no_execute);

    const data_entry = paging.PageFlags.new(0x2000, .{
        .writable = true,
        .user = true,
        .no_execute = true,
    });
    try Basics.testing.expect(data_entry.writable);
    try Basics.testing.expect(data_entry.no_execute);
}

test "COW page reference count transitions" {
    const phys: memory.PhysicalAddress = 0x0040_0000;

    // Initial refcount is 0; increment for parent and child mappings
    const c0 = cow.PageRefCount.getRefCount(phys);
    cow.PageRefCount.incRef(phys);
    try Basics.testing.expectEqual(c0 + 1, cow.PageRefCount.getRefCount(phys));

    cow.PageRefCount.incRef(phys);
    try Basics.testing.expectEqual(c0 + 2, cow.PageRefCount.getRefCount(phys));

    // Decrement back down to baseline
    _ = cow.PageRefCount.decRef(phys);
    try Basics.testing.expectEqual(c0 + 1, cow.PageRefCount.getRefCount(phys));

    _ = cow.PageRefCount.decRef(phys);
    try Basics.testing.expectEqual(c0, cow.PageRefCount.getRefCount(phys));
}

test "PageMapper initialization and teardown" {
    const allocator = Basics.testing.allocator;
    var mapper = try paging.PageMapper.init(allocator);
    defer mapper.deinit();

    // Unmapped virtual address should not translate
    try Basics.testing.expectEqual(@as(?memory.PhysicalAddress, null), mapper.translate(0x0000_1234_5000));
}
