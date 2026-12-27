// Module signing functionality

const std = @import("std");
const modsign = @import("modsign.zig");
const keys = @import("keys.zig");
const compat = @import("compat.zig");

/// Sign a kernel module
pub fn signModule(
    allocator: std.mem.Allocator,
    module_data: []const u8,
    private_key: *const keys.PrivateKey,
) !modsign.ModuleSignature {
    var signature = try modsign.ModuleSignature.init(allocator, private_key.algorithm);
    errdefer signature.deinit();

    // Hash the module data
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(module_data);
    hasher.final(signature.module_hash[0..32]);
    signature.hash_len = 32;

    // Copy key ID
    @memcpy(&signature.key_id, &private_key.key_id);

    // Generate real asymmetric cryptographic signature
    try generateSignature(
        private_key.algorithm,
        signature.module_hash[0..signature.hash_len],
        private_key.key_data,
        signature.signature,
    );

    return signature;
}

/// Generate asymmetric cryptographic signature over module hash
fn generateSignature(
    algorithm: modsign.SignatureAlgorithm,
    hash: []const u8,
    key: []const u8,
    sig_out: []u8,
) !void {
    if (sig_out.len != algorithm.signatureSize() or sig_out.len == 0) {
        return error.InvalidSignatureLength;
    }
    if (hash.len != 32) {
        return error.InvalidHashLength;
    }
    @memset(sig_out, 0);

    switch (algorithm) {
        .ecdsa_p256_sha256 => {
            const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
            if (key.len < 32) return error.InvalidKeySize;
            const sk = try Ecdsa.SecretKey.fromBytes(key[0..32].*);
            const kp = try Ecdsa.KeyPair.fromSecretKey(sk);
            var noise: [Ecdsa.noise_length]u8 = undefined;
            defer std.crypto.secureZero(u8, &noise);
            try compat.randomSecure(&noise);
            const sig = try kp.sign(hash, noise);
            const sig_bytes = sig.toBytes();
            @memcpy(sig_out[0..sig_bytes.len], &sig_bytes);
        },
        .ed25519 => {
            const Ed25519 = std.crypto.sign.Ed25519;
            if (key.len < 32) return error.InvalidKeySize;
            const kp = try Ed25519.KeyPair.generateDeterministic(key[0..32].*);
            const sig = try kp.sign(hash, null);
            const sig_bytes = sig.toBytes();
            @memcpy(sig_out[0..sig_bytes.len], &sig_bytes);
        },
        .rsa_2048_sha256, .rsa_4096_sha256 => {
            return error.UnsupportedAlgorithm;
        },
    }
}

/// Sign module file and append signature (strips any prior signature; writes atomically via temp+rename)
pub fn signModuleFile(
    allocator: std.mem.Allocator,
    module_path: []const u8,
    private_key: *const keys.PrivateKey,
    output_path: ?[]const u8,
) !void {
    // Read module file
    const io = compat.io();
    const raw_data = try std.Io.Dir.cwd().readFileAlloc(io, module_path, allocator, .limited(100 * 1024 * 1024));
    defer allocator.free(raw_data);

    // Strip any existing appended signature so re-signing never double-signs
    var extracted = try extractSignature(allocator, raw_data);
    if (extracted.signature) |*old_sig| {
        old_sig.deinit();
    }
    const module_data = extracted.module_data;

    // Sign the module payload
    var signature = try signModule(allocator, module_data, private_key);
    defer signature.deinit();

    // Serialize signature
    const sig_bytes = try serializeSignature(allocator, &signature);
    defer allocator.free(sig_bytes);

    // Write signed module to temp file then atomically rename into place
    const out_path = output_path orelse module_path;
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{out_path});
    defer allocator.free(tmp_path);

    {
        const out_file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
        errdefer {
            out_file.close(io);
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        }

        // Write original module
        try out_file.writeStreamingAll(io, module_data);

        // Append signature
        try out_file.writeStreamingAll(io, sig_bytes);

        // Write signature magic and length at end
        const magic = "~Module signature appended~\n";
        try out_file.writeStreamingAll(io, magic);

        const sig_bytes_len_u32 = std.math.cast(u32, sig_bytes.len) orelse return error.InvalidSignatureLength;
        var sig_len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &sig_len_buf, sig_bytes_len_u32, .little);
        try out_file.writeStreamingAll(io, &sig_len_buf);

        out_file.close(io);
    }

    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    try std.Io.Dir.rename(.cwd(), tmp_path, .cwd(), out_path, io);
}

/// Serialize signature to binary format
pub fn serializeSignature(allocator: std.mem.Allocator, sig: *const modsign.ModuleSignature) ![]u8 {
    // Format: algorithm(1) | key_id(32) | hash_len(1) | hash(N) | sig_len(2) | signature(M)
    const hash_len_u8 = std.math.cast(u8, sig.hash_len) orelse return error.InvalidHashLength;
    const sig_len_u16 = std.math.cast(u16, sig.signature.len) orelse return error.InvalidSignatureLength;
    const total_len = 1 + 32 + 1 + sig.hash_len + 2 + sig.signature.len;
    const bytes = try allocator.alloc(u8, total_len);
    errdefer allocator.free(bytes);

    var offset: usize = 0;

    // Algorithm
    bytes[offset] = @intFromEnum(sig.algorithm);
    offset += 1;

    // Key ID
    @memcpy(bytes[offset..][0..32], &sig.key_id);
    offset += 32;

    // Hash length
    bytes[offset] = hash_len_u8;
    offset += 1;

    // Hash
    @memcpy(bytes[offset..][0..sig.hash_len], sig.module_hash[0..sig.hash_len]);
    offset += sig.hash_len;

    // Signature length
    std.mem.writeInt(u16, bytes[offset..][0..2], sig_len_u16, .little);
    offset += 2;

    // Signature
    @memcpy(bytes[offset..][0..sig.signature.len], sig.signature);

    return bytes;
}

/// Extract module data and signature from signed module file
pub fn extractSignature(
    allocator: std.mem.Allocator,
    signed_module: []const u8,
) !struct { module_data: []const u8, signature: ?modsign.ModuleSignature } {
    const magic = "~Module signature appended~\n";

    // Check for signature magic at end
    if (signed_module.len < magic.len + 4) {
        return .{ .module_data = signed_module, .signature = null };
    }

    const magic_start = signed_module.len - magic.len - 4;
    const found_magic = signed_module[magic_start..][0..magic.len];

    if (!std.mem.eql(u8, found_magic, magic)) {
        return .{ .module_data = signed_module, .signature = null };
    }

    // Read signature length
    const sig_len = std.mem.readInt(u32, signed_module[signed_module.len - 4 ..][0..4], .little);

    if (magic_start < sig_len) {
        return error.InvalidSignatureLength;
    }

    const sig_start = magic_start - sig_len;
    const sig_bytes = signed_module[sig_start..magic_start];

    // Deserialize signature
    const signature = try deserializeSignature(allocator, sig_bytes);

    return .{
        .module_data = signed_module[0..sig_start],
        .signature = signature,
    };
}

/// Deserialize binary signature format
pub fn deserializeSignature(allocator: std.mem.Allocator, bytes: []const u8) !modsign.ModuleSignature {
    if (bytes.len < 36) {
        return error.InvalidSignatureData;
    }

    var offset: usize = 0;

    // Algorithm (reject out-of-range enum tags instead of panicking)
    const algorithm = std.enums.fromInt(modsign.SignatureAlgorithm, bytes[offset]) orelse {
        return error.InvalidAlgorithm;
    };
    offset += 1;

    var sig = try modsign.ModuleSignature.init(allocator, algorithm);
    errdefer sig.deinit();

    // Key ID
    @memcpy(&sig.key_id, bytes[offset..][0..32]);
    offset += 32;

    // Hash length (must be SHA-256 = 32 bytes)
    const hash_len = bytes[offset];
    offset += 1;

    if (hash_len != 32) {
        return error.InvalidHashLength;
    }

    sig.hash_len = hash_len;

    // Hash
    if (offset + hash_len > bytes.len) {
        return error.InvalidSignatureData;
    }

    @memcpy(sig.module_hash[0..hash_len], bytes[offset..][0..hash_len]);
    offset += hash_len;

    // Signature length (must strictly match algorithm's expected non-zero signature size)
    if (offset + 2 > bytes.len) {
        return error.InvalidSignatureData;
    }

    const sig_len = std.mem.readInt(u16, bytes[offset..][0..2], .little);
    offset += 2;

    const expected_sig_len = algorithm.signatureSize();
    if (sig_len == 0 or sig_len != expected_sig_len) {
        return error.InvalidSignatureLength;
    }

    // Signature (reject both truncated AND trailing unauthenticated bytes)
    if (offset + sig_len != bytes.len) {
        return error.InvalidSignatureData;
    }

    @memcpy(sig.signature, bytes[offset..][0..sig_len]);

    return sig;
}

test "sign module" {
    const testing = std.testing;

    var key = try keys.PrivateKey.generate(testing.allocator, .ed25519, "test");
    defer key.deinit();

    const module_data = "fake kernel module data";

    var signature = try signModule(testing.allocator, module_data, &key);
    defer signature.deinit();

    try testing.expectEqual(@as(usize, 64), signature.signature.len);
    try testing.expectEqualSlices(u8, &key.key_id, &signature.key_id);
}

test "signature serialization" {
    const testing = std.testing;

    var key = try keys.PrivateKey.generate(testing.allocator, .ecdsa_p256_sha256, "test");
    defer key.deinit();

    const module_data = "module";

    var sig = try signModule(testing.allocator, module_data, &key);
    defer sig.deinit();

    const bytes = try serializeSignature(testing.allocator, &sig);
    defer testing.allocator.free(bytes);

    var deserialized = try deserializeSignature(testing.allocator, bytes);
    defer deserialized.deinit();

    try testing.expectEqual(sig.algorithm, deserialized.algorithm);
    try testing.expectEqualSlices(u8, &sig.key_id, &deserialized.key_id);
}

test "extract signature" {
    const testing = std.testing;

    var key = try keys.PrivateKey.generate(testing.allocator, .ed25519, "test");
    defer key.deinit();

    const module_data = "original module data";

    var signature = try signModule(testing.allocator, module_data, &key);
    defer signature.deinit();

    // Create signed module
    const sig_bytes = try serializeSignature(testing.allocator, &signature);
    defer testing.allocator.free(sig_bytes);

    const magic = "~Module signature appended~\n";
    var sig_len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &sig_len_buf, @truncate(sig_bytes.len), .little);

    const signed = try std.mem.concat(testing.allocator, u8, &[_][]const u8{
        module_data,
        sig_bytes,
        magic,
        &sig_len_buf,
    });
    defer testing.allocator.free(signed);

    // Extract
    var result = try extractSignature(testing.allocator, signed);
    defer if (result.signature) |*sig| sig.deinit();

    try testing.expectEqualStrings(module_data, result.module_data);
    try testing.expect(result.signature != null);
}
