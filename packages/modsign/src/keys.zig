// Key generation and management for module signing

const std = @import("std");
const modsign = @import("modsign.zig");
const compat = @import("compat.zig");

/// Private key for signing modules
pub const PrivateKey = struct {
    algorithm: modsign.SignatureAlgorithm,
    key_data: []u8,
    key_id: [32]u8,
    description: []u8,
    allocator: std.mem.Allocator,

    pub fn generate(
        allocator: std.mem.Allocator,
        algorithm: modsign.SignatureAlgorithm,
        description: []const u8,
    ) !PrivateKey {
        const key_size = algorithm.keySize();
        const key_data = try allocator.alloc(u8, key_size);
        errdefer allocator.free(key_data);

        // Generate valid asymmetric secret key material (fail closed for unimplemented RSA)
        switch (algorithm) {
            .ecdsa_p256_sha256 => {
                const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
                var seed: [Ecdsa.KeyPair.seed_length]u8 = undefined;
                defer std.crypto.secureZero(u8, &seed);
                try compat.randomSecure(&seed);
                const kp = try Ecdsa.KeyPair.generateDeterministic(seed);
                const sk_bytes = kp.secret_key.toBytes();
                @memcpy(key_data[0..sk_bytes.len], &sk_bytes);
            },
            .ed25519 => {
                @memset(key_data, 0);
                try compat.randomSecure(key_data);
                _ = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(key_data[0..32].*);
            },
            .rsa_2048_sha256, .rsa_4096_sha256 => {
                return error.UnsupportedAlgorithm;
            },
        }

        const desc = try allocator.dupe(u8, description);
        errdefer allocator.free(desc);

        var key = PrivateKey{
            .algorithm = algorithm,
            .key_data = key_data,
            .key_id = @splat(0),
            .description = desc,
            .allocator = allocator,
        };

        // Key ID is the SHA-256 fingerprint of the derived PUBLIC key
        try key.generateKeyId();

        return key;
    }

    pub fn deinit(self: *PrivateKey) void {
        // Securely zero key material
        std.crypto.secureZero(u8, self.key_data);
        self.allocator.free(self.key_data);
        self.allocator.free(self.description);
    }

    /// Derive raw public key bytes without ever exposing private key material
    fn derivePublicKeyBytes(self: *const PrivateKey, out: []u8) !void {
        if (out.len != self.algorithm.publicKeySize()) return error.InvalidKeySize;
        @memset(out, 0);
        switch (self.algorithm) {
            .ecdsa_p256_sha256 => {
                const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
                if (self.key_data.len < 32) return error.InvalidKeySize;
                const sk = try Ecdsa.SecretKey.fromBytes(self.key_data[0..32].*);
                const kp = try Ecdsa.KeyPair.fromSecretKey(sk);
                const pk_sec1 = kp.public_key.toCompressedSec1();
                @memcpy(out[0..pk_sec1.len], &pk_sec1);
            },
            .ed25519 => {
                if (self.key_data.len < 32) return error.InvalidKeySize;
                const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(self.key_data[0..32].*);
                const pk_bytes = kp.public_key.toBytes();
                @memcpy(out[0..pk_bytes.len], &pk_bytes);
            },
            .rsa_2048_sha256, .rsa_4096_sha256 => {
                return error.UnsupportedAlgorithm;
            },
        }
    }

    pub fn generateKeyId(self: *PrivateKey) !void {
        const pub_size = self.algorithm.publicKeySize();
        var pub_buf: [512]u8 = undefined;
        const pub_slice = pub_buf[0..pub_size];
        try self.derivePublicKeyBytes(pub_slice);
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(pub_slice);
        hasher.final(&self.key_id);
    }

    pub fn getPublicKey(self: *const PrivateKey, allocator: std.mem.Allocator) !PublicKey {
        const pub_data = try allocator.alloc(u8, self.algorithm.publicKeySize());
        errdefer allocator.free(pub_data);

        try self.derivePublicKeyBytes(pub_data);

        const desc = try allocator.dupe(u8, self.description);
        errdefer allocator.free(desc);

        var key_id: [32]u8 = undefined;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(pub_data);
        hasher.final(&key_id);

        return PublicKey{
            .algorithm = self.algorithm,
            .key_data = pub_data,
            .key_id = key_id,
            .description = desc,
            .allocator = allocator,
        };
    }

    /// Save private key to file (PEM format with explicit Algorithm header and dynamic sizing)
    pub fn savePem(self: *const PrivateKey, file_path: []const u8) !void {
        const io = compat.io();
        const private_permissions: std.Io.File.Permissions = if (@bitSizeOf(std.Io.File.Permissions) == 0)
            .default_file
        else
            @enumFromInt(0o600);
        const file = try std.Io.Dir.cwd().createFile(io, file_path, .{ .permissions = private_permissions });
        defer file.close(io);

        try file.writeStreamingAll(io, "-----BEGIN PRIVATE KEY-----\n");
        try file.writeStreamingAll(io, "Algorithm: ");
        try file.writeStreamingAll(io, @tagName(self.algorithm));
        try file.writeStreamingAll(io, "\n");

        // Dynamically size base64 buffer and securely zero after write
        const encoder = std.base64.standard.Encoder;
        const b64_len = encoder.calcSize(self.key_data.len);
        const buf = try self.allocator.alloc(u8, b64_len);
        defer {
            std.crypto.secureZero(u8, buf);
            self.allocator.free(buf);
        }
        const encoded = encoder.encode(buf, self.key_data);

        // Write in 64-character lines
        var i: usize = 0;
        while (i < encoded.len) {
            const end = @min(i + 64, encoded.len);
            try file.writeStreamingAll(io, encoded[i..end]);
            try file.writeStreamingAll(io, "\n");
            i = end;
        }

        try file.writeStreamingAll(io, "-----END PRIVATE KEY-----\n");
    }

    fn parseAlgorithmTag(tag: []const u8) ?modsign.SignatureAlgorithm {
        return std.meta.stringToEnum(modsign.SignatureAlgorithm, tag);
    }

    /// Load private key from PEM file (securely zeroes all temporary secret buffers)
    pub fn loadPem(allocator: std.mem.Allocator, file_path: []const u8) !PrivateKey {
        const content = try std.Io.Dir.cwd().readFileAlloc(compat.io(), file_path, allocator, .limited(1024 * 1024));
        defer {
            std.crypto.secureZero(u8, content);
            allocator.free(content);
        }

        // Extract content between markers (handles both LF and CRLF line endings)
        const begin = "-----BEGIN PRIVATE KEY-----";
        const end = "-----END PRIVATE KEY-----";

        const start_idx = std.mem.indexOf(u8, content, begin) orelse return error.InvalidPemFormat;
        const payload_start = start_idx + begin.len;
        const payload_end = std.mem.indexOf(u8, content[payload_start..], end) orelse return error.InvalidPemFormat;
        var b64_data = std.mem.trim(u8, content[payload_start .. payload_start + payload_end], "\r\n");

        // Parse optional explicit "Algorithm: <name>" header to preserve Ed25519 vs ECDSA P-256
        var explicit_algorithm: ?modsign.SignatureAlgorithm = null;
        if (std.mem.startsWith(u8, b64_data, "Algorithm:")) {
            const nl = std.mem.indexOfScalar(u8, b64_data, '\n') orelse return error.InvalidPemFormat;
            const alg_name = std.mem.trim(u8, b64_data["Algorithm:".len..nl], " \t\r");
            explicit_algorithm = parseAlgorithmTag(alg_name) orelse return error.InvalidAlgorithm;
            b64_data = std.mem.trimStart(u8, b64_data[nl + 1 ..], "\r\n");
        }

        // Remove newlines
        var clean_data = std.ArrayList(u8).empty;
        defer {
            std.crypto.secureZero(u8, clean_data.items);
            clean_data.deinit(allocator);
        }

        for (b64_data) |c| {
            if (c != '\n' and c != '\r' and c != ' ') {
                try clean_data.append(allocator, c);
            }
        }

        // Decode base64
        const decoder = std.base64.standard.Decoder;
        const key_data = try allocator.alloc(u8, try decoder.calcSizeForSlice(clean_data.items));
        errdefer {
            std.crypto.secureZero(u8, key_data);
            allocator.free(key_data);
        }

        try decoder.decode(key_data, clean_data.items);

        const algorithm = explicit_algorithm orelse
            (modsign.SignatureAlgorithm.fromKeySize(key_data.len) orelse return error.InvalidKeySize);
        if (key_data.len != algorithm.keySize()) {
            return error.InvalidKeySize;
        }

        const desc = try allocator.dupe(u8, "loaded_key");
        errdefer allocator.free(desc);

        var key = PrivateKey{
            .algorithm = algorithm,
            .key_data = key_data,
            .key_id = @splat(0),
            .description = desc,
            .allocator = allocator,
        };

        try key.generateKeyId();

        return key;
    }
};

/// Public key for verifying module signatures
pub const PublicKey = struct {
    algorithm: modsign.SignatureAlgorithm,
    key_data: []u8,
    key_id: [32]u8,
    description: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PublicKey) void {
        self.allocator.free(self.key_data);
        self.allocator.free(self.description);
    }

    /// Save public key to file (dynamically sized base64 buffer + explicit Algorithm header)
    pub fn savePem(self: *const PublicKey, file_path: []const u8) !void {
        const io = compat.io();
        const file = try std.Io.Dir.cwd().createFile(io, file_path, .{});
        defer file.close(io);

        try file.writeStreamingAll(io, "-----BEGIN PUBLIC KEY-----\n");
        try file.writeStreamingAll(io, "Algorithm: ");
        try file.writeStreamingAll(io, @tagName(self.algorithm));
        try file.writeStreamingAll(io, "\n");

        const encoder = std.base64.standard.Encoder;
        const b64_len = encoder.calcSize(self.key_data.len);
        const buf = try self.allocator.alloc(u8, b64_len);
        defer self.allocator.free(buf);
        const encoded = encoder.encode(buf, self.key_data);

        var i: usize = 0;
        while (i < encoded.len) {
            const end = @min(i + 64, encoded.len);
            try file.writeStreamingAll(io, encoded[i..end]);
            try file.writeStreamingAll(io, "\n");
            i = end;
        }

        try file.writeStreamingAll(io, "-----END PUBLIC KEY-----\n");
    }

    /// Export key ID as hex string
    pub fn keyIdHex(self: *const PublicKey, allocator: std.mem.Allocator) ![]u8 {
        const hex = try allocator.alloc(u8, self.key_id.len * 2);
        _ = try std.fmt.bufPrint(hex, "{x}", .{self.key_id});
        return hex;
    }
};

/// Key pair for signing and verification
pub const KeyPair = struct {
    private_key: PrivateKey,
    public_key: PublicKey,

    pub fn generate(
        allocator: std.mem.Allocator,
        algorithm: modsign.SignatureAlgorithm,
        description: []const u8,
    ) !KeyPair {
        var private_key = try PrivateKey.generate(allocator, algorithm, description);
        errdefer private_key.deinit();

        const public_key = try private_key.getPublicKey(allocator);

        return .{
            .private_key = private_key,
            .public_key = public_key,
        };
    }

    pub fn deinit(self: *KeyPair) void {
        var priv = self.private_key;
        var pub_key = self.public_key;
        priv.deinit();
        pub_key.deinit();
    }
};

test "key generation" {
    const testing = std.testing;

    try testing.expectError(
        error.UnsupportedAlgorithm,
        PrivateKey.generate(testing.allocator, .rsa_2048_sha256, "rsa_unsupported"),
    );

    var key = try PrivateKey.generate(testing.allocator, .ed25519, "test_key");
    defer key.deinit();

    try testing.expectEqual(@as(usize, 32), key.key_data.len);
    try testing.expectEqualStrings("test_key", key.description);

    // Key ID should be non-zero
    var all_zero = true;
    for (key.key_id) |byte| {
        if (byte != 0) {
            all_zero = false;
            break;
        }
    }
    try testing.expect(!all_zero);
}

test "public key derivation" {
    const testing = std.testing;

    var priv_key = try PrivateKey.generate(testing.allocator, .ed25519, "test");
    defer priv_key.deinit();

    var pub_key = try priv_key.getPublicKey(testing.allocator);
    defer pub_key.deinit();

    try testing.expectEqual(priv_key.algorithm, pub_key.algorithm);
    try testing.expectEqualSlices(u8, &priv_key.key_id, &pub_key.key_id);

    const key_id_hex = try pub_key.keyIdHex(testing.allocator);
    defer testing.allocator.free(key_id_hex);
    const expected = std.fmt.bytesToHex(pub_key.key_id, .lower);
    try testing.expectEqualSlices(u8, &expected, key_id_hex);
}

test "key pair generation" {
    const testing = std.testing;

    var keypair = try KeyPair.generate(testing.allocator, .ecdsa_p256_sha256, "module_signer");
    defer keypair.deinit();

    try testing.expectEqualSlices(u8, &keypair.private_key.key_id, &keypair.public_key.key_id);
}

test "private key PEM roundtrip" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(compat.io(), &path_buffer);
    const suffix = try std.fmt.bufPrint(path_buffer[root_len..], "/private.pem", .{});
    const path = path_buffer[0 .. root_len + suffix.len];

    var key = try PrivateKey.generate(testing.allocator, .ecdsa_p256_sha256, "persisted");
    defer key.deinit();
    try key.savePem(path);

    var loaded = try PrivateKey.loadPem(testing.allocator, path);
    defer loaded.deinit();
    try testing.expectEqual(key.algorithm, loaded.algorithm);
    try testing.expectEqualSlices(u8, key.key_data, loaded.key_data);
    try testing.expectEqualSlices(u8, &key.key_id, &loaded.key_id);
}
