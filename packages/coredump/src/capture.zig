// Core dump capture functionality

const std = @import("std");
const coredump = @import("coredump.zig");

/// Memory region types
pub const RegionType = enum {
    stack,
    heap,
    code,
    data,
    registers,
    unknown,
};

/// Memory region
pub const MemoryRegion = struct {
    type: RegionType,
    start_addr: usize,
    end_addr: usize,
    permissions: u8, // rwx
    data: []u8,
    allocator: std.mem.Allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        region_type: RegionType,
        start: usize,
        end: usize,
        perms: u8,
    ) !MemoryRegion {
        if (end < start) return error.InvalidRange;
        const region_size = end - start;
        const data = try allocator.alloc(u8, region_size);
        @memset(data, 0);

        return .{
            .type = region_type,
            .start_addr = start,
            .end_addr = end,
            .permissions = perms,
            .data = data,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *MemoryRegion) void {
        std.crypto.secureZero(u8, self.data);
        self.allocator.free(self.data);
    }

    pub fn size(self: *const MemoryRegion) usize {
        return self.end_addr - self.start_addr;
    }

    pub fn isReadable(self: *const MemoryRegion) bool {
        return (self.permissions & 0x4) != 0;
    }

    pub fn isWritable(self: *const MemoryRegion) bool {
        return (self.permissions & 0x2) != 0;
    }

    pub fn isExecutable(self: *const MemoryRegion) bool {
        return (self.permissions & 0x1) != 0;
    }
};

/// Process state snapshot
pub const ProcessSnapshot = struct {
    pid: u32,
    tid: u32,
    regions: std.ArrayList(MemoryRegion),
    registers: [32]u64, // General purpose registers
    signal: u32,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, pid: u32) ProcessSnapshot {
        return .{
            .pid = pid,
            .tid = 0,
            .regions = std.ArrayList(MemoryRegion).empty,
            .registers = @splat(0),
            .signal = 0,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ProcessSnapshot) void {
        for (self.regions.items) |*region| {
            region.deinit();
        }
        self.regions.deinit(self.allocator);
        std.crypto.secureZero(u8, std.mem.asBytes(&self.registers));
    }

    pub fn addRegion(self: *ProcessSnapshot, region: MemoryRegion) !void {
        try self.regions.append(self.allocator, region);
    }

    pub fn totalSize(self: *const ProcessSnapshot) usize {
        var total: usize = 0;
        for (self.regions.items) |*region| {
            total +|= region.size();
        }
        return total;
    }

    pub fn serialize(self: *const ProcessSnapshot, allocator: std.mem.Allocator) ![]u8 {
        var buffer = std.ArrayList(u8).empty;
        defer buffer.deinit(allocator);

        var buf4: [4]u8 = undefined;
        var buf8: [8]u8 = undefined;

        // Write PID, TID, signal in deterministic little-endian format
        std.mem.writeInt(u32, &buf4, self.pid, .little);
        try buffer.appendSlice(allocator, &buf4);
        std.mem.writeInt(u32, &buf4, self.tid, .little);
        try buffer.appendSlice(allocator, &buf4);
        std.mem.writeInt(u32, &buf4, self.signal, .little);
        try buffer.appendSlice(allocator, &buf4);

        // Write registers as fixed-width u64 little-endian
        for (self.registers) |reg| {
            std.mem.writeInt(u64, &buf8, reg, .little);
            try buffer.appendSlice(allocator, &buf8);
        }

        // Write region count (validate fits in u32)
        if (self.regions.items.len > std.math.maxInt(u32)) return error.TooManyRegions;
        const region_count: u32 = @intCast(self.regions.items.len);
        std.mem.writeInt(u32, &buf4, region_count, .little);
        try buffer.appendSlice(allocator, &buf4);

        // Write each region using fixed-width little-endian fields (no arch-dependent usize/u3)
        for (self.regions.items) |*region| {
            try buffer.append(allocator, @as(u8, @intFromEnum(region.type)));
            std.mem.writeInt(u64, &buf8, @intCast(region.start_addr), .little);
            try buffer.appendSlice(allocator, &buf8);
            std.mem.writeInt(u64, &buf8, @intCast(region.end_addr), .little);
            try buffer.appendSlice(allocator, &buf8);
            try buffer.append(allocator, region.permissions);

            const size: u64 = @intCast(region.data.len);
            std.mem.writeInt(u64, &buf8, size, .little);
            try buffer.appendSlice(allocator, &buf8);
            try buffer.appendSlice(allocator, region.data);
        }

        return buffer.toOwnedSlice(allocator);
    }
};

/// Capture process snapshot (simplified)
pub fn captureProcess(allocator: std.mem.Allocator, pid: u32, config: coredump.DumpConfig) !ProcessSnapshot {
    var snapshot = ProcessSnapshot.init(allocator, pid);
    errdefer snapshot.deinit();

    // In production, would read from /proc/[pid]/maps and /proc/[pid]/mem
    // For demonstration, create dummy regions respecting config.max_dump_size
    var total_captured: usize = 0;

    if (config.encrypt_stack) {
        const stack_size: usize = 0x1000;
        if (total_captured +| stack_size > config.max_dump_size) return error.DumpTooLarge;
        var stack = try MemoryRegion.init(allocator, .stack, 0x7fff_0000, 0x7fff_1000, 0x6);
        errdefer stack.deinit();
        // Fill with dummy data
        @memset(stack.data, 0xAA);
        try snapshot.addRegion(stack);
        total_captured += stack_size;
    }

    if (config.encrypt_heap) {
        const heap_size: usize = 0x1000;
        if (total_captured +| heap_size > config.max_dump_size) return error.DumpTooLarge;
        var heap = try MemoryRegion.init(allocator, .heap, 0x0000_1000, 0x0000_2000, 0x6);
        errdefer heap.deinit();
        @memset(heap.data, 0xBB);
        try snapshot.addRegion(heap);
        total_captured += heap_size;
    }

    if (config.encrypt_registers) {
        // Dummy register values
        var i: usize = 0;
        while (i < 32) : (i += 1) {
            snapshot.registers[i] = 0x1000 + i;
        }
    }

    snapshot.signal = 11; // SIGSEGV

    return snapshot;
}

/// Filter sensitive regions
pub fn filterSensitiveRegions(snapshot: *ProcessSnapshot, config: coredump.DumpConfig) void {
    if (!config.redact_sensitive) return;

    // Zero out regions that might contain sensitive data
    for (snapshot.regions.items) |*region| {
        // Redact writable regions (likely contain runtime data)
        if (region.isWritable() and !region.isExecutable()) {
            // Scan for potential sensitive patterns
            redactSensitivePatterns(region.data);
        }
    }
}

fn isCoredumpDelimiter(ch: u8) bool {
    return ch == 0 or ch == '\n' or ch == '\r' or ch == ' ' or ch == '\t' or
        ch == ';' or ch == '&' or ch == '"' or ch == '\'';
}

fn redactSensitivePatterns(data: []u8) void {
    const prefixes = [_][]const u8{
        "PASSWORD=",
        "API_KEY=",
        "SECRET=",
        "TOKEN=",
        "KEY=",
    };

    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        var matched_len: usize = 0;
        for (prefixes) |prefix| {
            if (i + prefix.len <= data.len and std.ascii.eqlIgnoreCase(data[i..][0..prefix.len], prefix)) {
                matched_len = prefix.len;
                break;
            }
        }
        if (matched_len > 0) {
            var val_end = i + matched_len;
            while (val_end < data.len and !isCoredumpDelimiter(data[val_end])) : (val_end += 1) {}
            std.crypto.secureZero(u8, data[i + matched_len .. val_end]);
            i = if (val_end > 0) val_end - 1 else i;
        }
    }
}

test "memory region" {
    const testing = std.testing;

    const region = try MemoryRegion.init(testing.allocator, .stack, 0x1000, 0x2000, 0x6);
    defer {
        var mut_region = region;
        mut_region.deinit();
    }

    try testing.expectEqual(@as(usize, 0x1000), region.size());
    try testing.expect(region.isReadable());
    try testing.expect(region.isWritable());
    try testing.expect(!region.isExecutable());
}

test "process snapshot" {
    const testing = std.testing;

    var snapshot = ProcessSnapshot.init(testing.allocator, 1234);
    defer snapshot.deinit();

    const region = try MemoryRegion.init(testing.allocator, .heap, 0x1000, 0x2000, 0x6);
    try snapshot.addRegion(region);

    try testing.expectEqual(@as(usize, 0x1000), snapshot.totalSize());
}

test "capture process" {
    const testing = std.testing;

    const config = coredump.DumpConfig{};

    var snapshot = try captureProcess(testing.allocator, 9999, config);
    defer snapshot.deinit();

    try testing.expect(snapshot.regions.items.len > 0);
    try testing.expect(snapshot.totalSize() > 0);
}
