// Home OS Kernel - Block Device Abstraction
// Provides a uniform sector-based I/O interface for filesystem drivers (ext4, etc.)

const std = @import("std");
const Basics = @import("basics");

pub const BlockError = error{
    InvalidBlockDevice,
    OutOfBounds,
    UnalignedBuffer,
    ReadOnly,
    IoError,
    Unsupported,
};

pub const BlockDevice = struct {
    name: []const u8 = "blk0",
    block_size: u32 = 512,
    sector_count: u64 = 0,
    read_only: bool = false,
    ctx: ?*anyopaque = null,
    read_fn: *const fn (ctx: ?*anyopaque, sector: u64, buffer: []u8) anyerror!void,
    write_fn: ?*const fn (ctx: ?*anyopaque, sector: u64, data: []const u8) anyerror!void = null,
    flush_fn: ?*const fn (ctx: ?*anyopaque) anyerror!void = null,

    /// Read one or more contiguous sectors starting at `sector` into `buffer`.
    pub fn read(self: *BlockDevice, sector: u64, buffer: []u8) !void {
        if (self.block_size == 0) return BlockError.InvalidBlockDevice;
        if (buffer.len == 0) return;
        const sectors_needed = std.math.divCeil(u64, @as(u64, @intCast(buffer.len)), self.block_size) catch
            return BlockError.OutOfBounds;
        const end_sector = std.math.add(u64, sector, sectors_needed) catch return BlockError.OutOfBounds;
        if (self.sector_count != 0 and end_sector > self.sector_count) {
            return BlockError.OutOfBounds;
        }
        try self.read_fn(self.ctx, sector, buffer);
    }

    /// Write one or more contiguous sectors starting at `sector` from `data`.
    pub fn write(self: *BlockDevice, sector: u64, data: []const u8) !void {
        if (self.block_size == 0) return BlockError.InvalidBlockDevice;
        if (self.read_only) return BlockError.ReadOnly;
        const write_cb = self.write_fn orelse return BlockError.Unsupported;
        if (data.len == 0) return;
        if (data.len % self.block_size != 0) return BlockError.UnalignedBuffer;
        const sectors_needed: u64 = @intCast(data.len / self.block_size);
        const end_sector = std.math.add(u64, sector, sectors_needed) catch return BlockError.OutOfBounds;
        if (self.sector_count != 0 and end_sector > self.sector_count) {
            return BlockError.OutOfBounds;
        }
        try write_cb(self.ctx, sector, data);
    }

    /// Flush cached writes to underlying storage.
    pub fn flush(self: *BlockDevice) !void {
        if (self.flush_fn) |flush_cb| {
            try flush_cb(self.ctx);
        }
    }
};

/// In-memory block device useful for ramdisks and unit tests.
pub const MemoryBlockDevice = struct {
    storage: []u8,
    block_size: u32,

    pub fn init(storage: []u8, block_size: u32) BlockError!MemoryBlockDevice {
        if (block_size == 0 or (storage.len % block_size) != 0) {
            return BlockError.InvalidBlockDevice;
        }
        return .{
            .storage = storage,
            .block_size = block_size,
        };
    }

    pub fn blockDevice(self: *MemoryBlockDevice) BlockDevice {
        return .{
            .name = "memblk0",
            .block_size = self.block_size,
            .sector_count = self.storage.len / self.block_size,
            .read_only = false,
            .ctx = self,
            .read_fn = memRead,
            .write_fn = memWrite,
            .flush_fn = null,
        };
    }

    fn memRead(ctx: ?*anyopaque, sector: u64, buffer: []u8) anyerror!void {
        const self: *MemoryBlockDevice = @ptrCast(@alignCast(ctx orelse return BlockError.InvalidBlockDevice));
        const byte_off = std.math.mul(u64, sector, self.block_size) catch return BlockError.OutOfBounds;
        const byte_end = std.math.add(u64, byte_off, @as(u64, @intCast(buffer.len))) catch return BlockError.OutOfBounds;
        if (byte_end > self.storage.len) return BlockError.OutOfBounds;
        const start: usize = @intCast(byte_off);
        @memcpy(buffer, self.storage[start .. start + buffer.len]);
    }

    fn memWrite(ctx: ?*anyopaque, sector: u64, data: []const u8) anyerror!void {
        const self: *MemoryBlockDevice = @ptrCast(@alignCast(ctx orelse return BlockError.InvalidBlockDevice));
        const byte_off = std.math.mul(u64, sector, self.block_size) catch return BlockError.OutOfBounds;
        const byte_end = std.math.add(u64, byte_off, @as(u64, @intCast(data.len))) catch return BlockError.OutOfBounds;
        if (byte_end > self.storage.len) return BlockError.OutOfBounds;
        const start: usize = @intCast(byte_off);
        @memcpy(self.storage[start .. start + data.len], data);
    }
};

test "memory block device read/write" {
    var backing: [2048]u8 = @splat(0);
    var mem_dev = try MemoryBlockDevice.init(&backing, 512);
    var dev = mem_dev.blockDevice();

    const payload: [512]u8 = @splat(0x5A);
    try dev.write(1, &payload);

    var out: [512]u8 = @splat(0);
    try dev.read(1, &out);
    try Basics.testing.expectEqualSlices(u8, &payload, &out);
}
