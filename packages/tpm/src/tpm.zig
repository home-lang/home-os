// Home Programming Language - TPM (Trusted Platform Module) Support
// User-space API for hardware-backed secure storage and attestation
//
// This module provides:
// - PCR (Platform Configuration Register) management
// - Secure key storage and sealing
// - Remote attestation
// - Hardware random number generation
// - Measured boot support

const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat.zig");

pub const pcr = @import("pcr.zig");
pub const keys = @import("keys.zig");
pub const attestation = @import("attestation.zig");
pub const seal = @import("seal.zig");

// Re-export commonly used types
pub const PcrIndex = pcr.PcrIndex;
pub const PcrValue = pcr.PcrValue;
pub const SealedData = seal.SealedData;
pub const Quote = attestation.Quote;

/// TPM version
pub const Version = enum {
    none,
    tpm_1_2,
    tpm_2_0,
    software, // Software TPM emulation

    pub fn toString(self: Version) []const u8 {
        return switch (self) {
            .none => "None",
            .tpm_1_2 => "TPM 1.2",
            .tpm_2_0 => "TPM 2.0",
            .software => "Software TPM",
        };
    }
};

/// TPM capabilities
pub const Capabilities = struct {
    version: Version,
    has_rng: bool,
    has_nvram: bool,
    has_endorsement_key: bool,
    pcr_count: u8,
    max_sealed_data_size: usize,

    fn probeTpmDevice(path: []const u8) bool {
        const io = compat.io();
        const file = std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write }) catch return false;
        defer file.close(io);

        // Minimal TPM2_GetCapability (TPM_CAP_TPM_PROPERTIES, propertyCount=1)
        const cmd = [_]u8{
            0x80, 0x01, // TPM_ST_NO_SESSIONS
            0x00, 0x00, 0x00, 0x16, // commandSize = 22 bytes
            0x00, 0x00, 0x01, 0x7A, // TPM_CC_GetCapability
            0x00, 0x00, 0x00, 0x06, // TPM_CAP_TPM_PROPERTIES
            0x00, 0x00, 0x01, 0x00, // TPM_PT_FAMILY_INDICATOR
            0x00, 0x00, 0x00, 0x01, // propertyCount = 1
        };
        file.writeStreamingAll(io, &cmd) catch return false;

        var resp: [64]u8 = @splat(0);
        const n = file.readStreaming(io, &.{&resp}) catch return false;
        // Valid TPM 2.0 response header is >= 10 bytes with tag 0x8001 and responseCode == 0
        if (n < 10) return false;
        const tag = std.mem.readInt(u16, resp[0..2], .big);
        const rc = std.mem.readInt(u32, resp[6..10], .big);
        return tag == 0x8001 and rc == 0;
    }

    /// Probe hardware TPM devices (/dev/tpmrm0, fallback /dev/tpm0) via TPM2_GetCapability.
    /// Returns `version = .none` when no hardware TPM is accessible (never fabricates hardware TPM).
    pub fn detect() !Capabilities {
        if (probeTpmDevice("/dev/tpmrm0") or probeTpmDevice("/dev/tpm0")) {
            return .{
                .version = .tpm_2_0,
                .has_rng = true,
                .has_nvram = true,
                .has_endorsement_key = true,
                .pcr_count = 24,
                .max_sealed_data_size = 1024,
            };
        }

        return .{
            .version = .none,
            .has_rng = false,
            .has_nvram = false,
            .has_endorsement_key = false,
            .pcr_count = 0,
            .max_sealed_data_size = 0,
        };
    }
};

/// TPM context
pub const Context = struct {
    allocator: std.mem.Allocator,
    capabilities: Capabilities,
    device_path: ?[]const u8,

    pub fn init(allocator: std.mem.Allocator) !*Context {
        const ctx = try allocator.create(Context);
        errdefer allocator.destroy(ctx);
        ctx.* = .{
            .allocator = allocator,
            .capabilities = try Capabilities.detect(),
            .device_path = null,
        };
        return ctx;
    }

    pub fn deinit(self: *Context) void {
        if (self.device_path) |path| {
            self.allocator.free(path);
        }
        self.allocator.destroy(self);
    }

    /// Get TPM version
    pub fn getVersion(self: *Context) Version {
        return self.capabilities.version;
    }

    /// Check if TPM has hardware RNG
    pub fn hasRng(self: *Context) bool {
        return self.capabilities.has_rng;
    }

    /// Get random bytes from TPM / OS CSPRNG
    pub fn getRandomBytes(self: *Context, buffer: []u8) !void {
        if (!self.capabilities.has_rng) {
            return error.NoHardwareRng;
        }

        try compat.randomSecure(buffer);
    }
};

/// Create TPM context
pub fn createContext(allocator: std.mem.Allocator) !*Context {
    return Context.init(allocator);
}

test "tpm context creation" {
    const testing = std.testing;

    var ctx = try createContext(testing.allocator);
    defer ctx.deinit();

    try testing.expect(ctx.hasRng());
}

test "tpm random bytes" {
    const testing = std.testing;

    var ctx = try createContext(testing.allocator);
    defer ctx.deinit();

    var buffer: [32]u8 = undefined;
    try ctx.getRandomBytes(&buffer);

    // Should have some non-zero bytes
    var has_nonzero = false;
    for (buffer) |byte| {
        if (byte != 0) {
            has_nonzero = true;
            break;
        }
    }
    try testing.expect(has_nonzero);
}

test {
    _ = pcr;
    _ = keys;
    _ = attestation;
    _ = seal;
}
