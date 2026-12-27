// Core dump format utilities

const std = @import("std");
const coredump = @import("coredump.zig");
const encrypt = @import("encrypt.zig");
const decrypt = @import("decrypt.zig");
const compat = @import("compat.zig");

/// Display dump information
pub fn printDumpInfo(dump: *const encrypt.EncryptedDump, writer: anytype) !void {
    try writer.print("Encrypted Core Dump:\n", .{});
    try writer.print("  {f}\n", .{dump.metadata});
    try writer.print("  Algorithm: {s}\n", .{dump.metadata.algorithm.name()});
    try writer.print("  Key ID: ", .{});
    for (dump.key_id) |byte| {
        try writer.print("{x:0>2}", .{byte});
    }
    try writer.print("\n", .{});
    try writer.print("  Data Size: {d} bytes\n", .{dump.encrypted_data.len});
}

/// Display dump analysis
pub fn printAnalysis(analysis: *const decrypt.DumpAnalysis, writer: anytype) !void {
    try writer.print("{f}", .{analysis.*});
}

/// Get dump file extension
pub fn dumpExtension(encrypted: bool) []const u8 {
    return if (encrypted) ".ecore" else ".core";
}

/// Generate dump filename with sanitized process name (no path separators or traversal)
pub fn generateDumpFilename(
    allocator: std.mem.Allocator,
    metadata: *const coredump.DumpMetadata,
    encrypted: bool,
) ![]u8 {
    const ext = dumpExtension(encrypted);
    const raw_name = metadata.getProcessName();

    var safe_buf: [64]u8 = undefined;
    const copy_len = @min(raw_name.len, safe_buf.len);
    var out_len: usize = 0;
    for (raw_name[0..copy_len]) |ch| {
        const is_safe = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '_' or ch == '-';
        safe_buf[out_len] = if (is_safe) ch else '_';
        out_len += 1;
    }
    const safe_name: []const u8 = if (out_len > 0) safe_buf[0..out_len] else "unknown";

    return try std.fmt.allocPrint(
        allocator,
        "core.{s}.{d}.{d}{s}",
        .{
            safe_name,
            metadata.pid,
            metadata.timestamp,
            ext,
        },
    );
}

/// Dump statistics
pub const DumpStatistics = struct {
    total_dumps: usize,
    encrypted_dumps: usize,
    total_size: usize,
    oldest_timestamp: i64,
    newest_timestamp: i64,

    pub fn init() DumpStatistics {
        return .{
            .total_dumps = 0,
            .encrypted_dumps = 0,
            .total_size = 0,
            .oldest_timestamp = std.math.maxInt(i64),
            .newest_timestamp = std.math.minInt(i64),
        };
    }

    pub fn update(self: *DumpStatistics, metadata: *const coredump.DumpMetadata, size: usize, encrypted: bool) void {
        self.total_dumps += 1;
        if (encrypted) self.encrypted_dumps += 1;
        self.total_size +|= size;

        if (metadata.timestamp < self.oldest_timestamp) {
            self.oldest_timestamp = metadata.timestamp;
        }
        if (metadata.timestamp > self.newest_timestamp) {
            self.newest_timestamp = metadata.timestamp;
        }
    }

    pub fn format(
        self: DumpStatistics,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print("Core Dump Statistics:\n", .{});
        try writer.print("  Total Dumps: {d}\n", .{self.total_dumps});
        try writer.print("  Encrypted: {d}\n", .{self.encrypted_dumps});
        try writer.print("  Total Size: {d} bytes\n", .{self.total_size});

        if (self.total_dumps > 0) {
            try writer.print("  Oldest: {d}\n", .{self.oldest_timestamp});
            try writer.print("  Newest: {d}\n", .{self.newest_timestamp});
        }
    }
};

/// Scan directory for dumps
pub fn scanDumpDirectory(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
) !std.ArrayList([]const u8) {
    var dumps = std.ArrayList([]const u8).empty;
    errdefer {
        for (dumps.items) |item| {
            allocator.free(item);
        }
        dumps.deinit(allocator);
    }

    const io = compat.io();
    const dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;

        // Check for .core or .ecore extension
        if (std.mem.endsWith(u8, entry.name, ".core") or
            std.mem.endsWith(u8, entry.name, ".ecore"))
        {
            const path = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name });
            errdefer allocator.free(path);
            try dumps.append(allocator, path);
        }
    }

    return dumps;
}

/// Verify full dump header structure, version, algorithm, metadata, and exact payload length
pub fn verifyDumpIntegrity(path: []const u8) !bool {
    const io = compat.io();
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    const HEADER_LEN: usize = 8 + 2 + 1 + 16 + 12 + 16 + coredump.DumpMetadata.WIRE_SIZE + 8;
    const stat = try file.stat(io);
    if (stat.size < HEADER_LEN) return false;

    var header: [HEADER_LEN]u8 = undefined;
    if (try file.readPositionalAll(io, &header, 0) != HEADER_LEN) return false;

    if (!std.mem.eql(u8, header[0..8], "HOMECORE")) return false;

    const version = std.mem.readInt(u16, header[8..10], .little);
    if (version != 1 and version != 2) return false;

    // Validate algorithm enum byte
    const header_algo = std.enums.fromInt(coredump.EncryptionAlgorithm, header[10]) orelse return false;

    // Validate auth_tag is non-zero (at offset 8+2+1+16+12 = 39..55)
    var tag_nonzero = false;
    for (header[39..55]) |b| {
        if (b != 0) {
            tag_nonzero = true;
            break;
        }
    }
    if (!tag_nonzero) return false;

    // Deserialize and validate DumpMetadata and algorithm consistency
    const meta_start: usize = 55;
    const meta = coredump.DumpMetadata.deserialize(header[meta_start..][0..coredump.DumpMetadata.WIRE_SIZE]) catch return false;
    if (meta.algorithm != header_algo) return false;

    const data_len_offset = HEADER_LEN - 8;
    const data_len = std.mem.readInt(u64, header[data_len_offset..HEADER_LEN], .little);
    if (data_len > decrypt.MAX_LOAD_DUMP_SIZE) return false;
    const expected_size = std.math.add(u64, HEADER_LEN, data_len) catch return false;
    return stat.size == expected_size;
}

/// Get dump size
pub fn getDumpSize(path: []const u8) !usize {
    const io = compat.io();
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    const stat = try file.stat(io);
    return std.math.cast(usize, stat.size) orelse error.DumpTooLarge;
}

test "generate dump filename" {
    const testing = std.testing;

    var metadata = try coredump.DumpMetadata.init(1234, "myapp", 11);

    const filename = try generateDumpFilename(testing.allocator, &metadata, true);
    defer testing.allocator.free(filename);

    try testing.expect(std.mem.indexOf(u8, filename, "myapp") != null);
    try testing.expect(std.mem.indexOf(u8, filename, "1234") != null);
    try testing.expect(std.mem.endsWith(u8, filename, ".ecore"));
}

test "dump statistics" {
    const testing = std.testing;

    var stats = DumpStatistics.init();

    var metadata1 = try coredump.DumpMetadata.init(100, "app1", 11);
    stats.update(&metadata1, 1024, true);

    var metadata2 = try coredump.DumpMetadata.init(200, "app2", 6);
    stats.update(&metadata2, 2048, false);

    try testing.expectEqual(@as(usize, 2), stats.total_dumps);
    try testing.expectEqual(@as(usize, 1), stats.encrypted_dumps);
    try testing.expectEqual(@as(usize, 3072), stats.total_size);
}

test "scan and inspect dump files" {
    const testing = std.testing;
    const io = compat.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const HEADER_LEN: usize = 8 + 2 + 1 + 16 + 12 + 16 + coredump.DumpMetadata.WIRE_SIZE + 8;
    var valid_dump: [HEADER_LEN + 7]u8 = @splat(0);
    @memcpy(valid_dump[0..8], "HOMECORE");
    std.mem.writeInt(u16, valid_dump[8..10], 1, .little);
    valid_dump[10] = @intFromEnum(coredump.EncryptionAlgorithm.aes_256_gcm);
    valid_dump[39] = 0xAA; // non-zero auth_tag
    std.mem.writeInt(u64, valid_dump[HEADER_LEN - 8 .. HEADER_LEN], 7, .little);
    @memcpy(valid_dump[HEADER_LEN..], "payload");
    try tmp.dir.writeFile(io, .{ .sub_path = "one.ecore", .data = &valid_dump });
    try tmp.dir.writeFile(io, .{ .sub_path = "ignore.txt", .data = "not a dump" });

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..root_len];
    var dumps = try scanDumpDirectory(testing.allocator, root);
    defer {
        for (dumps.items) |path| testing.allocator.free(path);
        dumps.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 1), dumps.items.len);
    try testing.expect(try verifyDumpIntegrity(dumps.items[0]));
    try testing.expectEqual(@as(usize, HEADER_LEN + 7), try getDumpSize(dumps.items[0]));
}
