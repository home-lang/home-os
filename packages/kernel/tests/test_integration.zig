const std = @import("std");
const testing = @import("testing");
const t = testing.t;
const memory = @import("memory");

/// Functional integration tests exercising real kernel memory subsystems
/// (BumpAllocator -> SlabAllocator + BuddyAllocator handoff, page utilities,
/// coalescing, double-free rejection, MMIO, and stress scenarios).
pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{}).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var framework = testing.ModernTest.init(allocator, .{
        .reporter = .pretty,
        .verbose = false,
    });
    defer framework.deinit();

    testing.global_test_framework = &framework;

    try t.describe("Boot-to-Heap Allocator Handoff", testBootToHeapHandoff);
    try t.describe("Slab and Buddy Integration", testSlabBuddyIntegration);
    try t.describe("Page Utilities & Alignment", testPageUtilitiesIntegration);
    try t.describe("MMIO Register Semantics", testMmioIntegration);
    try t.describe("Stress & Fragmentation Recovery", testStressScenarios);

    const results = try framework.run();

    std.debug.print("\n=== Integration Test Results ===\n", .{});
    std.debug.print("Total: {d}\n", .{results.total});
    std.debug.print("Passed: {d}\n", .{results.passed});
    std.debug.print("Failed: {d}\n", .{results.failed});

    if (results.failed > 0) {
        std.debug.print("\n❌ Some integration tests failed!\n", .{});
        std.process.exit(1);
    } else {
        std.debug.print("\n✅ All integration tests passed!\n", .{});
    }
}

// ============================================================================
// Boot-to-Heap Allocator Handoff
// ============================================================================

fn testBootToHeapHandoff() !void {
    try t.describe("early boot partitioning", struct {
        fn run() !void {
            try t.it("carves page-aligned regions from bump allocator for slab and buddy", testBumpCarvesSubsystems);
            try t.it("preserves non-overlapping isolation between carved arenas", testCarvedArenaIsolation);
            try t.it("rejects allocations once boot arena is exhausted", testBootArenaExhaustion);
        }
    }.run);
}

fn testBumpCarvesSubsystems(expect: *testing.ModernTest.Expect) !void {
    var boot_arena: [16 * memory.PAGE_SIZE]u8 align(memory.PAGE_SIZE) = @splat(0);
    var bump = memory.BumpAllocator.init(@intFromPtr(&boot_arena), boot_arena.len);

    const slab_region = try bump.allocPages(2);
    const buddy_region = try bump.allocPages(8);

    // Initialize real SlabAllocator and BuddyAllocator on carved regions
    var slab = memory.SlabAllocator.init(slab_region, 64);
    var buddy = memory.BuddyAllocator.init(@intFromPtr(buddy_region.ptr), buddy_region.len);

    const obj = try slab.alloc();
    const blk = try buddy.alloc(memory.PAGE_SIZE);

    expect.* = t.expect(expect.allocator, obj.len, expect.failures);
    try expect.toBe(@as(usize, 64));

    expect.* = t.expect(expect.allocator, blk.len, expect.failures);
    try expect.toBe(memory.PAGE_SIZE);

    expect.* = t.expect(expect.allocator, @intFromPtr(blk.ptr) % memory.PAGE_SIZE, expect.failures);
    try expect.toBe(@as(usize, 0));

    slab.free(obj);
    buddy.free(blk);
}

fn testCarvedArenaIsolation(expect: *testing.ModernTest.Expect) !void {
    var boot_arena: [8 * memory.PAGE_SIZE]u8 align(memory.PAGE_SIZE) = @splat(0);
    var bump = memory.BumpAllocator.init(@intFromPtr(&boot_arena), boot_arena.len);

    const region_a = try bump.allocPages(2);
    const region_b = try bump.allocPages(2);

    @memset(region_a, 0xAA);
    @memset(region_b, 0x55);

    var intact = true;
    for (region_a) |b| {
        if (b != 0xAA) intact = false;
    }
    for (region_b) |b| {
        if (b != 0x55) intact = false;
    }

    expect.* = t.expect(expect.allocator, intact, expect.failures);
    try expect.toBe(true);
}

fn testBootArenaExhaustion(expect: *testing.ModernTest.Expect) !void {
    var boot_arena: [2 * memory.PAGE_SIZE]u8 align(memory.PAGE_SIZE) = @splat(0);
    var bump = memory.BumpAllocator.init(@intFromPtr(&boot_arena), boot_arena.len);

    _ = try bump.allocPages(2);
    const overflow = bump.allocPages(1);

    expect.* = t.expect(expect.allocator, overflow, expect.failures);
    try expect.toBeError();
}

// ============================================================================
// Slab and Buddy Integration
// ============================================================================

fn testSlabBuddyIntegration() !void {
    try t.describe("coalescing and reuse", struct {
        fn run() !void {
            try t.it("splits higher-order buddy block and coalesces on free", testBuddySplitAndCoalesce);
            try t.it("rejects double-free without corrupting buddy free lists", testBuddyDoubleFreeSafety);
            try t.it("reuses freed slab objects deterministically", testSlabObjectReuse);
        }
    }.run);
}

fn testBuddySplitAndCoalesce(expect: *testing.ModernTest.Expect) !void {
    var backing: [8 * memory.PAGE_SIZE]u8 align(memory.PAGE_SIZE) = @splat(0);
    var buddy = memory.BuddyAllocator.init(@intFromPtr(&backing), backing.len);

    // Split into 8 single pages
    var pages: [8][]u8 = undefined;
    for (&pages, 0..) |*slot, i| {
        slot.* = try buddy.alloc(memory.PAGE_SIZE);
        @memset(slot.*, @as(u8, @truncate(i + 1)));
    }

    // Out of memory when all 8 pages are allocated
    const oom = buddy.alloc(memory.PAGE_SIZE);
    expect.* = t.expect(expect.allocator, oom, expect.failures);
    try expect.toBeError();

    // Free all 8 pages -> must coalesce back into a single 8-page block
    for (pages) |p| {
        buddy.free(p);
    }

    const big = try buddy.alloc(8 * memory.PAGE_SIZE);
    expect.* = t.expect(expect.allocator, big.len, expect.failures);
    try expect.toBe(8 * memory.PAGE_SIZE);
    buddy.free(big);
}

fn testBuddyDoubleFreeSafety(expect: *testing.ModernTest.Expect) !void {
    var backing: [4 * memory.PAGE_SIZE]u8 align(memory.PAGE_SIZE) = @splat(0);
    var buddy = memory.BuddyAllocator.init(@intFromPtr(&backing), backing.len);

    const p1 = try buddy.alloc(memory.PAGE_SIZE);
    const p2 = try buddy.alloc(memory.PAGE_SIZE);

    buddy.free(p1);
    // Double free must be ignored safely without forming a cycle
    buddy.free(p1);

    const p3 = try buddy.alloc(memory.PAGE_SIZE);
    const p4 = try buddy.alloc(memory.PAGE_SIZE);

    // Distinct pages must not alias
    expect.* = t.expect(expect.allocator, @intFromPtr(p3.ptr) != @intFromPtr(p4.ptr), expect.failures);
    try expect.toBe(true);

    buddy.free(p2);
    buddy.free(p3);
    buddy.free(p4);
}

fn testSlabObjectReuse(expect: *testing.ModernTest.Expect) !void {
    var slab_buf: [4096]u8 align(64) = @splat(0);
    var slab = memory.SlabAllocator.init(&slab_buf, 128);

    const a = try slab.alloc();
    const b = try slab.alloc();
    const a_addr = @intFromPtr(a.ptr);
    const b_addr = @intFromPtr(b.ptr);

    expect.* = t.expect(expect.allocator, a_addr != b_addr, expect.failures);
    try expect.toBe(true);

    slab.free(a);
    const c = try slab.alloc();
    expect.* = t.expect(expect.allocator, @intFromPtr(c.ptr), expect.failures);
    try expect.toBe(a_addr);

    slab.free(b);
    slab.free(c);
}

// ============================================================================
// Page Utilities & Alignment
// ============================================================================

fn testPageUtilitiesIntegration() !void {
    try t.describe("page arithmetic", struct {
        fn run() !void {
            try t.it("aligns addresses up and down to page boundaries", testPageAlignRoundTrip);
            try t.it("computes page counts accurately across boundary edges", testPageCountEdges);
        }
    }.run);
}

fn testPageAlignRoundTrip(expect: *testing.ModernTest.Expect) !void {
    const raw: usize = 0x12345;
    const down = memory.alignDown(raw, memory.PAGE_SIZE);
    const up = memory.alignUp(raw, memory.PAGE_SIZE);

    expect.* = t.expect(expect.allocator, down, expect.failures);
    try expect.toBe(@as(usize, 0x12000));

    expect.* = t.expect(expect.allocator, up, expect.failures);
    try expect.toBe(@as(usize, 0x13000));

    expect.* = t.expect(expect.allocator, memory.isAligned(down, memory.PAGE_SIZE), expect.failures);
    try expect.toBe(true);
    expect.* = t.expect(expect.allocator, !memory.isAligned(raw, memory.PAGE_SIZE), expect.failures);
    try expect.toBe(true);
}

fn testPageCountEdges(expect: *testing.ModernTest.Expect) !void {
    expect.* = t.expect(expect.allocator, memory.pageCount(0), expect.failures);
    try expect.toBe(@as(usize, 0));

    expect.* = t.expect(expect.allocator, memory.pageCount(1), expect.failures);
    try expect.toBe(@as(usize, 1));

    expect.* = t.expect(expect.allocator, memory.pageCount(memory.PAGE_SIZE), expect.failures);
    try expect.toBe(@as(usize, 1));

    expect.* = t.expect(expect.allocator, memory.pageCount(memory.PAGE_SIZE + 1), expect.failures);
    try expect.toBe(@as(usize, 2));
}

// ============================================================================
// MMIO Register Semantics
// ============================================================================

fn testMmioIntegration() !void {
    try t.describe("MMIO volatile read/write/modify", struct {
        fn run() !void {
            try t.it("performs register set, clear, and readback", testMmioBitOps);
        }
    }.run);
}

fn testMmioBitOps(expect: *testing.ModernTest.Expect) !void {
    var reg_storage: u32 = 0;
    const reg = memory.MMIO(u32).init(@intFromPtr(&reg_storage));

    reg.write(0x00FF_0000);
    expect.* = t.expect(expect.allocator, reg.read(), expect.failures);
    try expect.toBe(@as(u32, 0x00FF_0000));

    reg.setBits(0x0000_00F0);
    expect.* = t.expect(expect.allocator, reg.read(), expect.failures);
    try expect.toBe(@as(u32, 0x00FF_00F0));

    reg.clearBits(0x000F_0000);
    expect.* = t.expect(expect.allocator, reg.read(), expect.failures);
    try expect.toBe(@as(u32, 0x00F0_00F0));
}

// ============================================================================
// Stress & Fragmentation Recovery
// ============================================================================

fn testStressScenarios() !void {
    try t.describe("sustained alloc/free cycles", struct {
        fn run() !void {
            try t.it("survives 500 interleaved slab allocations without corruption", testSlabChurn);
            try t.it("survives 100 buddy split/coalesce rounds without leaks", testBuddyChurn);
        }
    }.run);
}

fn testSlabChurn(expect: *testing.ModernTest.Expect) !void {
    var backing: [8192]u8 align(64) = @splat(0);
    var slab = memory.SlabAllocator.init(&backing, 64);

    var live: [32]?[]u8 = @splat(null);
    var round: usize = 0;
    while (round < 500) : (round += 1) {
        const idx = round % live.len;
        if (live[idx]) |buf| {
            slab.free(buf);
            live[idx] = null;
        }
        const buf = try slab.alloc();
        @memset(buf, @as(u8, @truncate(round & 0xFF)));
        live[idx] = buf;
    }

    var all_valid = true;
    for (&live) |*slot| {
        if (slot.*) |buf| {
            if (buf.len != 64) all_valid = false;
            slab.free(buf);
            slot.* = null;
        }
    }

    expect.* = t.expect(expect.allocator, all_valid, expect.failures);
    try expect.toBe(true);
}

fn testBuddyChurn(expect: *testing.ModernTest.Expect) !void {
    var backing: [16 * memory.PAGE_SIZE]u8 align(memory.PAGE_SIZE) = @splat(0);
    var buddy = memory.BuddyAllocator.init(@intFromPtr(&backing), backing.len);

    var round: usize = 0;
    while (round < 100) : (round += 1) {
        const a = try buddy.alloc(memory.PAGE_SIZE);
        const b = try buddy.alloc(2 * memory.PAGE_SIZE);
        const c = try buddy.alloc(4 * memory.PAGE_SIZE);
        a[0] = @truncate(round);
        b[0] = @truncate(round +% 1);
        c[0] = @truncate(round +% 2);
        buddy.free(b);
        buddy.free(a);
        buddy.free(c);
    }

    // Full 16-page block must be recoverable after 100 rounds
    const full = try buddy.alloc(16 * memory.PAGE_SIZE);
    expect.* = t.expect(expect.allocator, full.len, expect.failures);
    try expect.toBe(16 * memory.PAGE_SIZE);
    buddy.free(full);
}
