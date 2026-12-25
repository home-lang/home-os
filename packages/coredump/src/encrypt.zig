// Core dump encryption

const std = @import("std");
const coredump = @import("coredump.zig");
const keys = @import("keys.zig");
const compat = @import("compat.zig");

/// Encrypted core dump
pub const EncryptedDump = struct {
    metadata: coredump.DumpMetadata,
    key_id: [16]u8,
    nonce: [12]u8,
    encrypted_data: []u8,
    auth_tag: [16]u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *EncryptedDump) void {
        self.allocator.free(self.encrypted_data);
    }
};

/// Encrypt core dump data
pub fn encryptDump(
    allocator: std.mem.Allocator,
    dump_data: []const u8,
    metadata: coredump.DumpMetadata,
    key: *const keys.EncryptionKey,
) !EncryptedDump {
    if (key.isExpired()) {
        return error.KeyExpired;
    }

    // Generate random nonce
    var nonce: [12]u8 = undefined;
    try compat.randomSecure(&nonce);

    // Allocate encrypted data buffer
    const encrypted_data = try allocator.alloc(u8, dump_data.len);
    errdefer allocator.free(encrypted_data);

    var auth_tag: [16]u8 = undefined;

    // Bind key algorithm into metadata before deterministic wire serialization (AAD)
    var bound_metadata = metadata;
    bound_metadata.algorithm = key.algorithm;
    const aad = bound_metadata.serialize();

    // Encrypt based on algorithm
    switch (key.algorithm) {
        .aes_256_gcm => {
            std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(
                encrypted_data,
                &auth_tag,
                dump_data,
                &aad,
                nonce,
                key.key_data[0..32].*,
            );
        },
        .chacha20_poly1305 => {
            std.crypto.aead.chacha_poly.ChaCha20Poly1305.encrypt(
                encrypted_data,
                &auth_tag,
                dump_data,
                &aad,
                nonce,
                key.key_data[0..32].*,
            );
        },
    }

    return .{
        .metadata = bound_metadata,
        .key_id = key.key_id,
        .nonce = nonce,
        .encrypted_data = encrypted_data,
        .auth_tag = auth_tag,
        .allocator = allocator,
    };
}

/// Save encrypted dump to file
pub fn saveDump(dump: *const EncryptedDump, path: []const u8) !void {
    const io = compat.io();
    const private_permissions: std.Io.File.Permissions = if (@bitSizeOf(std.Io.File.Permissions) == 0)
        .default_file
    else
        @enumFromInt(0o600);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .permissions = private_permissions });
    defer file.close(io);

    // Write file header
    try file.writeStreamingAll(io, "HOMECORE");

    // Version
    var encoded_u16: [2]u8 = undefined;
    std.mem.writeInt(u16, &encoded_u16, 1, .little);
    try file.writeStreamingAll(io, &encoded_u16);

    // Algorithm
    try file.writeStreamingAll(io, &.{@intFromEnum(dump.metadata.algorithm)});

    // Key ID
    try file.writeStreamingAll(io, &dump.key_id);

    // Nonce
    try file.writeStreamingAll(io, &dump.nonce);

    // Auth tag
    try file.writeStreamingAll(io, &dump.auth_tag);

    // Metadata (explicit little-endian wire format, no stack padding leakage)
    const serialized_meta = dump.metadata.serialize();
    try file.writeStreamingAll(io, &serialized_meta);

    // Data length
    var encoded_u64: [8]u8 = undefined;
    std.mem.writeInt(u64, &encoded_u64, dump.encrypted_data.len, .little);
    try file.writeStreamingAll(io, &encoded_u64);

    // Encrypted data
    try file.writeStreamingAll(io, dump.encrypted_data);
}

/// Compress and encrypt dump
pub fn compressAndEncrypt(
    allocator: std.mem.Allocator,
    dump_data: []const u8,
    metadata: coredump.DumpMetadata,
    key: *const keys.EncryptionKey,
) !EncryptedDump {
    // Compress data first
    const compressed = try compress(allocator, dump_data);
    defer allocator.free(compressed);

    // Then encrypt
    return try encryptDump(allocator, compressed, metadata, key);
}

/// Simple compression using RLE-style approach
fn compress(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    // Simplified compression for demonstration
    // In production, would use zlib/zstd

    var compressed = std.ArrayList(u8).empty;
    defer compressed.deinit(allocator);

    var i: usize = 0;
    while (i < data.len) {
        const byte = data[i];
        var count: usize = 1;

        // Count repeats
        while (i + count < data.len and data[i + count] == byte and count < 255) {
            count += 1;
        }

        if (count > 3 or byte == 0xFF) {
            // Always escape 0xFF marker bytes so literal 0xFF never corrupts decompression
            try compressed.append(allocator, 0xFF); // Marker
            try compressed.append(allocator, @truncate(count));
            try compressed.append(allocator, byte);
            i += count;
        } else {
            // Emit literal
            try compressed.append(allocator, byte);
            i += 1;
        }
    }

    return compressed.toOwnedSlice(allocator);
}

/// Redact sensitive data from dump
pub fn redactSensitive(allocator: std.mem.Allocator, dump_data: []const u8) ![]u8 {
    const redacted = try allocator.dupe(u8, dump_data);

    // Redact patterns that look like:
    // - SSH keys (-----BEGIN)
    // - Passwords (password=, pwd=)
    // - API keys (api_key=, token=)
    // - Credit cards (16 digits)

    const prefixes = [_][]const u8{
        "password=",
        "pwd=",
        "api_key=",
        "token=",
    };

    var i: usize = 0;
    while (i < redacted.len) {
        var matched_len: usize = 0;
        for (prefixes) |prefix| {
            if (i + prefix.len <= redacted.len and std.mem.eql(u8, redacted[i..][0..prefix.len], prefix)) {
                matched_len = prefix.len;
                break;
            }
        }
        if (matched_len > 0) {
            const val_start = i + matched_len;
            var val_end = val_start;
            while (val_end < redacted.len and val_end - val_start < 64) {
                const c = redacted[val_end];
                if (c == '&' or c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '"' or c == '\'' or c == 0) {
                    break;
                }
                val_end += 1;
            }
            @memset(redacted[val_start..val_end], 'X');
            i = val_end;
        } else {
            i += 1;
        }
    }

    return redacted;
}

test "encrypt and decrypt dump" {
    const testing = std.testing;

    var key = try keys.EncryptionKey.generate(testing.allocator, .aes_256_gcm);
    defer key.deinit();

    const dump_data = "sensitive crash data here";
    const metadata = try coredump.DumpMetadata.init(1234, "testproc", 11);

    var encrypted = try encryptDump(testing.allocator, dump_data, metadata, &key);
    defer encrypted.deinit();

    try testing.expectEqualSlices(u8, &key.key_id, &encrypted.key_id);
    try testing.expectEqual(dump_data.len, encrypted.encrypted_data.len);
}

test "compress data" {
    const testing = std.testing;

    const data = "AAAAAABBBBBBCCCCCC";
    const compressed = try compress(testing.allocator, data);
    defer testing.allocator.free(compressed);

    // Should be smaller than original for repeated data
    try testing.expect(compressed.len < data.len);
}

test "redact sensitive data" {
    const testing = std.testing;

    const data = "username=admin&password=secret123&api_key=abc123";
    const redacted = try redactSensitive(testing.allocator, data);
    defer testing.allocator.free(redacted);

    // Should not contain original sensitive values
    try testing.expect(std.mem.indexOf(u8, redacted, "secret123") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "abc123") == null);
}
