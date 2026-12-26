// Signature verification functionality

const std = @import("std");
const modsign = @import("modsign.zig");
const keys = @import("keys.zig");
const sign = @import("sign.zig");
const compat = @import("compat.zig");

/// Verification result
pub const VerifyResult = enum {
    valid,
    invalid_signature,
    hash_mismatch,
    no_signature,
    key_not_found,
    algorithm_mismatch,
};

/// Verify module signature
pub fn verifySignature(
    module_data: []const u8,
    signature: *const modsign.ModuleSignature,
    public_key: *const keys.PublicKey,
) !VerifyResult {
    // Check algorithm matches
    if (signature.algorithm != public_key.algorithm) {
        return .algorithm_mismatch;
    }

    // Check key ID matches (constant-time)
    if (!std.crypto.timing_safe.eql([32]u8, signature.key_id, public_key.key_id)) {
        return .key_not_found;
    }

    // Validate hash and signature lengths up front
    if (signature.hash_len != 32) {
        return .hash_mismatch;
    }
    const expected_sig_len = signature.algorithm.signatureSize();
    if (signature.signature.len == 0 or signature.signature.len != expected_sig_len) {
        return .invalid_signature;
    }

    // Recompute module hash
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(module_data);
    var computed_hash: [32]u8 = undefined;
    hasher.final(&computed_hash);

    // Compare hashes in constant time
    if (!std.crypto.timing_safe.eql([32]u8, computed_hash, signature.module_hash[0..32].*)) {
        return .hash_mismatch;
    }

    // Verify asymmetric signature
    const valid = verifySignatureData(
        signature.algorithm,
        &computed_hash,
        public_key.key_data,
        signature.signature,
    );

    return if (valid) .valid else .invalid_signature;
}

/// Verify asymmetric cryptographic signature against public key
fn verifySignatureData(
    algorithm: modsign.SignatureAlgorithm,
    hash: []const u8,
    pub_key: []const u8,
    signature: []const u8,
) bool {
    if (hash.len != 32) return false;
    if (signature.len == 0 or signature.len != algorithm.signatureSize()) return false;
    if (pub_key.len != algorithm.publicKeySize()) return false;

    switch (algorithm) {
        .ecdsa_p256_sha256 => {
            const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
            const pk = Ecdsa.PublicKey.fromSec1(pub_key) catch return false;
            const sig = Ecdsa.Signature.fromBytes(signature[0..64].*);
            sig.verify(hash, pk) catch return false;
            return true;
        },
        .ed25519, .rsa_2048_sha256, .rsa_4096_sha256 => {
            const Ed25519 = std.crypto.sign.Ed25519;
            // Trailing envelope padding in BOTH signature and public key must be strictly zero
            // to prevent key-ID / signature malleability
            for (signature[64..]) |b| {
                if (b != 0) return false;
            }
            for (pub_key[32..]) |b| {
                if (b != 0) return false;
            }
            const pk = Ed25519.PublicKey.fromBytes(pub_key[0..32].*) catch return false;
            const sig = Ed25519.Signature.fromBytes(signature[0..64].*);
            sig.verify(hash, pk) catch return false;
            return true;
        },
    }
}

/// Verify signed module file
pub fn verifyModuleFile(
    allocator: std.mem.Allocator,
    module_path: []const u8,
    public_key: *const keys.PublicKey,
) !VerifyResult {
    // Read signed module
    const signed_data = try std.Io.Dir.cwd().readFileAlloc(compat.io(), module_path, allocator, .limited(100 * 1024 * 1024));
    defer allocator.free(signed_data);

    // Extract signature
    var result = try sign.extractSignature(allocator, signed_data);
    defer if (result.signature) |*sig| sig.deinit();

    if (result.signature == null) {
        return .no_signature;
    }

    // Verify signature
    return try verifySignature(result.module_data, &result.signature.?, public_key);
}

/// Key ring for managing trusted public keys
pub const KeyRing = struct {
    keys: std.ArrayList(keys.PublicKey),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) KeyRing {
        return .{
            .keys = std.ArrayList(keys.PublicKey).empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *KeyRing) void {
        for (self.keys.items) |*key| {
            key.deinit();
        }
        self.keys.deinit(self.allocator);
    }

    pub fn addKey(self: *KeyRing, key: keys.PublicKey) !void {
        try self.keys.append(self.allocator, key);
    }

    pub fn findKey(self: *const KeyRing, key_id: []const u8) ?*const keys.PublicKey {
        for (self.keys.items) |*key| {
            if (std.mem.eql(u8, &key.key_id, key_id)) {
                return key;
            }
        }
        return null;
    }

    pub fn removeKey(self: *KeyRing, key_id: []const u8) bool {
        for (self.keys.items, 0..) |*key, i| {
            if (std.mem.eql(u8, &key.key_id, key_id)) {
                var removed = self.keys.orderedRemove(i);
                removed.deinit();
                return true;
            }
        }
        return false;
    }

    /// Load keys from directory
    pub fn loadFromDirectory(self: *KeyRing, dir_path: []const u8) !void {
        const io = compat.io();
        const dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);

        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) continue;

            // Check for PEM key files
            const ext = std.fs.path.extension(entry.name);
            if (!std.mem.eql(u8, ext, ".pem") and !std.mem.eql(u8, ext, ".pub")) continue;

            // Read key file
            const key_data = try dir.readFileAlloc(io, entry.name, self.allocator, .limited(64 * 1024));
            defer self.allocator.free(key_data);

            // Parse PEM format
            const begin = "-----BEGIN PUBLIC KEY-----";
            const end = "-----END PUBLIC KEY-----";
            if (std.mem.indexOf(u8, key_data, begin)) |start| {
                const payload_start = start + begin.len;
                if (std.mem.indexOf(u8, key_data[payload_start..], end)) |payload_len| {
                    var pem_content = std.mem.trimStart(u8, key_data[payload_start .. payload_start + payload_len], "\r\n");

                    var explicit_algorithm: ?modsign.SignatureAlgorithm = null;
                    if (std.mem.startsWith(u8, pem_content, "Algorithm:")) {
                        const nl = std.mem.indexOfScalar(u8, pem_content, '\n') orelse return error.InvalidPemFormat;
                        const alg_name = std.mem.trim(u8, pem_content["Algorithm:".len..nl], " \t\r");
                        inline for (@typeInfo(modsign.SignatureAlgorithm).@"enum".fields) |field| {
                            if (std.mem.eql(u8, alg_name, field.name)) {
                                explicit_algorithm = @enumFromInt(field.value);
                            }
                        }
                        if (explicit_algorithm == null) return error.InvalidAlgorithm;
                        pem_content = pem_content[nl + 1 ..];
                    }

                    // Remove newlines and decode base64
                    var encoded = std.ArrayList(u8).empty;
                    defer encoded.deinit(self.allocator);

                    for (pem_content) |c| {
                        if (c != '\n' and c != '\r' and c != ' ') {
                            try encoded.append(self.allocator, c);
                        }
                    }

                    // Create public key from decoded data
                    const decoder = std.base64.standard.Decoder;
                    const key_copy = try self.allocator.alloc(u8, try decoder.calcSizeForSlice(encoded.items));
                    errdefer self.allocator.free(key_copy);
                    try decoder.decode(key_copy, encoded.items);

                    const algorithm = explicit_algorithm orelse
                        (modsign.SignatureAlgorithm.fromPublicKeySize(key_copy.len) orelse return error.InvalidKeySize);
                    if (key_copy.len != algorithm.publicKeySize()) return error.InvalidKeySize;

                    const desc = try self.allocator.dupe(u8, entry.name);
                    errdefer self.allocator.free(desc);

                    var pub_key = keys.PublicKey{
                        .algorithm = algorithm,
                        .key_data = key_copy,
                        .key_id = undefined,
                        .description = desc,
                        .allocator = self.allocator,
                    };

                    // Generate key ID from hash of key data
                    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
                    hasher.update(key_copy);
                    hasher.final(&pub_key.key_id);

                    try self.addKey(pub_key);
                }
            }
        }
    }
};

/// Verify module with key ring
pub fn verifyWithKeyRing(
    module_data: []const u8,
    signature: *const modsign.ModuleSignature,
    keyring: *const KeyRing,
) !VerifyResult {
    // Find matching key
    const public_key = keyring.findKey(&signature.key_id) orelse {
        return .key_not_found;
    };

    // Verify with found key
    return try verifySignature(module_data, signature, public_key);
}

test "verify valid signature" {
    const testing = std.testing;

    // Generate key pair
    var keypair = try keys.KeyPair.generate(testing.allocator, .rsa_2048_sha256, "test");
    defer keypair.deinit();

    const module_data = "test module data";

    // Sign module
    var signature = try sign.signModule(testing.allocator, module_data, &keypair.private_key);
    defer signature.deinit();

    // Verify signature
    const result = try verifySignature(module_data, &signature, &keypair.public_key);

    try testing.expectEqual(VerifyResult.valid, result);
}

test "verify invalid signature" {
    const testing = std.testing;

    var keypair = try keys.KeyPair.generate(testing.allocator, .rsa_2048_sha256, "test");
    defer keypair.deinit();

    const module_data = "test module";

    var signature = try sign.signModule(testing.allocator, module_data, &keypair.private_key);
    defer signature.deinit();

    // Corrupt signature
    signature.signature[0] ^= 0xFF;

    const result = try verifySignature(module_data, &signature, &keypair.public_key);
    try testing.expectEqual(VerifyResult.invalid_signature, result);
}

test "verify hash mismatch" {
    const testing = std.testing;

    var keypair = try keys.KeyPair.generate(testing.allocator, .ecdsa_p256_sha256, "test");
    defer keypair.deinit();

    var signature = try sign.signModule(testing.allocator, "original", &keypair.private_key);
    defer signature.deinit();

    // Different data
    const result = try verifySignature("modified", &signature, &keypair.public_key);
    try testing.expectEqual(VerifyResult.hash_mismatch, result);
}

test "keyring operations" {
    const testing = std.testing;

    var keyring = KeyRing.init(testing.allocator);
    defer keyring.deinit();

    var keypair = try keys.KeyPair.generate(testing.allocator, .rsa_2048_sha256, "key1");
    defer keypair.deinit();

    // Duplicate public key for keyring
    const pub_key_copy = try keypair.public_key.allocator.create(keys.PublicKey);
    defer keypair.public_key.allocator.destroy(pub_key_copy);

    const key_data = try testing.allocator.dupe(u8, keypair.public_key.key_data);
    const desc = try testing.allocator.dupe(u8, keypair.public_key.description);

    pub_key_copy.* = .{
        .algorithm = keypair.public_key.algorithm,
        .key_data = key_data,
        .key_id = keypair.public_key.key_id,
        .description = desc,
        .allocator = testing.allocator,
    };

    try keyring.addKey(pub_key_copy.*);

    const found = keyring.findKey(&keypair.public_key.key_id);
    try testing.expect(found != null);
}

test "signed module file roundtrip" {
    const testing = std.testing;
    const io = compat.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "module.ko", .data = "persisted module" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const suffix = try std.fmt.bufPrint(path_buffer[root_len..], "/module.ko", .{});
    const path = path_buffer[0 .. root_len + suffix.len];

    var keypair = try keys.KeyPair.generate(testing.allocator, .rsa_2048_sha256, "signer");
    defer keypair.deinit();
    try sign.signModuleFile(testing.allocator, path, &keypair.private_key, null);
    try testing.expectEqual(VerifyResult.valid, try verifyModuleFile(testing.allocator, path, &keypair.public_key));
}

test "persisted public key verifies through keyring" {
    const testing = std.testing;
    const io = compat.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const suffix = try std.fmt.bufPrint(path_buffer[root_len..], "/trusted.pub", .{});
    const key_path = path_buffer[0 .. root_len + suffix.len];

    var keypair = try keys.KeyPair.generate(testing.allocator, .rsa_2048_sha256, "trusted");
    defer keypair.deinit();
    try keypair.public_key.savePem(key_path);

    var keyring = KeyRing.init(testing.allocator);
    defer keyring.deinit();
    try keyring.loadFromDirectory(path_buffer[0..root_len]);
    try testing.expectEqual(@as(usize, 1), keyring.keys.items.len);

    const module_data = "module from disk";
    var signature = try sign.signModule(testing.allocator, module_data, &keypair.private_key);
    defer signature.deinit();
    try testing.expectEqual(VerifyResult.valid, try verifyWithKeyRing(module_data, &signature, &keyring));
}
