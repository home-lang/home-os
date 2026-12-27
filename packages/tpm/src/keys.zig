// TPM Key Management

const std = @import("std");
const compat = @import("compat.zig");

/// TPM key types
pub const KeyType = enum {
    storage, // Storage Root Key (SRK)
    signing, // Attestation Identity Key (AIK)
    encryption, // Encryption key
    binding, // Binding key
    legacy, // Legacy key

    pub fn toString(self: KeyType) []const u8 {
        return @tagName(self);
    }
};

/// Key algorithm
pub const Algorithm = enum {
    rsa_2048,
    rsa_3072,
    rsa_4096,
    ecc_p256,
    ecc_p384,
    ecc_p521,

    pub fn toString(self: Algorithm) []const u8 {
        return @tagName(self);
    }

    pub fn keySize(self: Algorithm) usize {
        return switch (self) {
            .rsa_2048 => 2048 / 8,
            .rsa_3072 => 3072 / 8,
            .rsa_4096 => 4096 / 8,
            .ecc_p256 => 32,
            .ecc_p384 => 48,
            .ecc_p521 => 66,
        };
    }
};

/// TPM key handle
pub const KeyHandle = u32;

/// Special key handles
pub const KeyHandles = struct {
    pub const OWNER: KeyHandle = 0x40000001;
    pub const ENDORSEMENT: KeyHandle = 0x40000002;
    pub const PLATFORM: KeyHandle = 0x40000003;
    pub const NULL: KeyHandle = 0x40000007;
};

/// Key attributes
pub const KeyAttributes = struct {
    fixed_tpm: bool = false, // Key cannot be duplicated
    fixed_parent: bool = false, // Key has fixed parent
    sensitive_data_origin: bool = true, // TPM generated sensitive data
    user_with_auth: bool = false, // Requires user authorization
    admin_with_policy: bool = false, // Requires policy authorization
    no_da: bool = false, // Not subject to dictionary attack protection
    encrypted_duplication: bool = false, // Can be duplicated with encryption
    restricted: bool = false, // Restricted key (signing/decryption)
    decrypt: bool = false, // Can decrypt
    sign: bool = false, // Can sign

    pub fn forStorage() KeyAttributes {
        return .{
            .fixed_tpm = true,
            .fixed_parent = true,
            .sensitive_data_origin = true,
            .user_with_auth = true,
            .restricted = true,
            .decrypt = true,
        };
    }

    pub fn forSigning() KeyAttributes {
        return .{
            .fixed_tpm = true,
            .fixed_parent = true,
            .sensitive_data_origin = true,
            .user_with_auth = true,
            .sign = true,
        };
    }

    pub fn forEncryption() KeyAttributes {
        return .{
            .fixed_tpm = true,
            .sensitive_data_origin = true,
            .user_with_auth = true,
            .decrypt = true,
        };
    }
};

/// TPM key
pub const Key = struct {
    handle: KeyHandle,
    key_type: KeyType,
    algorithm: Algorithm,
    attributes: KeyAttributes,
    public_key: []u8,
    private_seed: [32]u8,
    auth_value: []u8,
    allocator: std.mem.Allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        handle: KeyHandle,
        key_type: KeyType,
        algorithm: Algorithm,
        attributes: KeyAttributes,
    ) !Key {
        const key_size = algorithm.keySize();
        const public_key = try allocator.alloc(u8, key_size);
        errdefer allocator.free(public_key);
        @memset(public_key, 0);

        var seed: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        try compat.randomSecure(&seed);
        var kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
        const pk_bytes = kp.public_key.toBytes();
        @memcpy(public_key[0..@min(pk_bytes.len, public_key.len)], pk_bytes[0..@min(pk_bytes.len, public_key.len)]);

        var key = Key{
            .handle = handle,
            .key_type = key_type,
            .algorithm = algorithm,
            .attributes = attributes,
            .public_key = public_key,
            .private_seed = seed,
            .auth_value = &[_]u8{},
            .allocator = allocator,
        };
        _ = &key;
        return key;
    }

    pub fn deinit(self: *Key) void {
        std.crypto.secureZero(u8, &self.private_seed);
        self.allocator.free(self.public_key);
        if (self.auth_value.len > 0) {
            // Secure erase
            std.crypto.secureZero(u8, self.auth_value);
            self.allocator.free(self.auth_value);
        }
    }

    pub fn setAuth(self: *Key, auth: []const u8) !void {
        const new_auth = try self.allocator.dupe(u8, auth);
        if (self.auth_value.len > 0) {
            std.crypto.secureZero(u8, self.auth_value);
            self.allocator.free(self.auth_value);
        }
        self.auth_value = new_auth;
    }

    pub fn getPublicKey(self: *const Key) []const u8 {
        return self.public_key;
    }
};

/// Create primary key (SRK, EK, etc.)
pub fn createPrimary(
    allocator: std.mem.Allocator,
    hierarchy: KeyHandle,
    key_type: KeyType,
    algorithm: Algorithm,
) !Key {
    _ = hierarchy;

    const attributes = switch (key_type) {
        .storage => KeyAttributes.forStorage(),
        .signing => KeyAttributes.forSigning(),
        .encryption => KeyAttributes.forEncryption(),
        else => KeyAttributes{},
    };

    // In production, would send TPM2_CreatePrimary command
    const handle: KeyHandle = 0x80000000; // Simulated transient handle

    return Key.init(allocator, handle, key_type, algorithm, attributes);
}

/// Create child key under parent
pub fn createKey(
    allocator: std.mem.Allocator,
    parent: *const Key,
    key_type: KeyType,
    algorithm: Algorithm,
    auth_value: ?[]const u8,
) !Key {
    _ = parent;

    const attributes = switch (key_type) {
        .signing => KeyAttributes.forSigning(),
        .encryption => KeyAttributes.forEncryption(),
        else => KeyAttributes{},
    };

    // In production, would send TPM2_Create command
    const handle: KeyHandle = 0x80000001; // Simulated transient handle

    var key = try Key.init(allocator, handle, key_type, algorithm, attributes);
    errdefer key.deinit();

    if (auth_value) |auth| {
        try key.setAuth(auth);
    }

    return key;
}

fn verifyKeyAuth(key: *const Key, supplied_auth: ?[]const u8) !void {
    if (key.auth_value.len == 0) return;
    const provided = supplied_auth orelse return error.AuthorizationRequired;
    if (provided.len != key.auth_value.len) return error.AuthorizationFailed;
    var diff: u8 = 0;
    for (provided, key.auth_value) |a, b| {
        diff |= a ^ b;
    }
    if (diff != 0) return error.AuthorizationFailed;
}

/// Wrap child key material under a storage parent key (AEAD AES-256-GCM)
pub fn wrapKey(
    allocator: std.mem.Allocator,
    parent: *const Key,
    child: *const Key,
) ![]u8 {
    if (!parent.attributes.decrypt or !parent.attributes.restricted) {
        return error.InvalidParentKey;
    }

    var plain: [34]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);
    plain[0] = @intFromEnum(child.key_type);
    plain[1] = @intFromEnum(child.algorithm);
    @memcpy(plain[2..34], &child.private_seed);

    var nonce: [12]u8 = undefined;
    try compat.randomSecure(&nonce);

    const blob = try allocator.alloc(u8, 12 + 16 + plain.len);
    errdefer allocator.free(blob);

    @memcpy(blob[0..12], &nonce);
    var tag: [16]u8 = undefined;
    var aad: [4]u8 = undefined;
    std.mem.writeInt(u32, &aad, parent.handle, .little);

    std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(
        blob[28..],
        &tag,
        &plain,
        &aad,
        nonce,
        parent.private_seed,
    );
    @memcpy(blob[12..28], &tag);
    return blob;
}

/// Load key into TPM by unwrapping an AEAD-protected key blob under parent
pub fn loadKey(
    allocator: std.mem.Allocator,
    parent: *const Key,
    key_blob: []const u8,
) !Key {
    if (!parent.attributes.decrypt or !parent.attributes.restricted) {
        return error.InvalidParentKey;
    }
    // Blob format: nonce(12) || tag(16) || ciphertext(key_type(1) || algorithm(1) || seed(32))
    if (key_blob.len != 12 + 16 + 34) {
        return error.InvalidKeyBlob;
    }

    const nonce = key_blob[0..12].*;
    const tag = key_blob[12..28].*;
    const ciphertext = key_blob[28..];

    var aad: [4]u8 = undefined;
    std.mem.writeInt(u32, &aad, parent.handle, .little);

    var plain: [34]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);

    std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(
        &plain,
        ciphertext,
        tag,
        &aad,
        nonce,
        parent.private_seed,
    ) catch return error.DecryptionFailed;

    const key_type = std.enums.fromInt(KeyType, plain[0]) orelse return error.InvalidKeyBlob;
    const algorithm = std.enums.fromInt(Algorithm, plain[1]) orelse return error.InvalidKeyBlob;

    const attributes = switch (key_type) {
        .storage => KeyAttributes.forStorage(),
        .signing => KeyAttributes.forSigning(),
        .encryption => KeyAttributes.forEncryption(),
        else => KeyAttributes{},
    };

    const key_size = algorithm.keySize();
    const public_key = try allocator.alloc(u8, key_size);
    errdefer allocator.free(public_key);
    @memset(public_key, 0);

    var seed: [32]u8 = plain[2..34].*;
    defer std.crypto.secureZero(u8, &seed);
    var kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
    const pk_bytes = kp.public_key.toBytes();
    @memcpy(public_key[0..@min(pk_bytes.len, public_key.len)], pk_bytes[0..@min(pk_bytes.len, public_key.len)]);

    return .{
        .handle = 0x80000002,
        .key_type = key_type,
        .algorithm = algorithm,
        .attributes = attributes,
        .public_key = public_key,
        .private_seed = seed,
        .auth_value = &[_]u8{},
        .allocator = allocator,
    };
}

/// Flush key from TPM (unload transient key)
pub fn flushKey(key: *Key) void {
    // In production, would send TPM2_FlushContext command
    key.deinit();
}

/// Make key persistent
pub fn evictControl(
    key: *const Key,
    persistent_handle: KeyHandle,
) !void {
    _ = key;
    _ = persistent_handle;

    // In production, would send TPM2_EvictControl command
}

/// Sign data with TPM key (enforces auth_value when set; zeroes stack secrets)
pub fn signWithAuth(
    allocator: std.mem.Allocator,
    key: *const Key,
    data: []const u8,
    auth_value: ?[]const u8,
) ![]u8 {
    if (!key.attributes.sign) {
        return error.KeyCannotSign;
    }
    try verifyKeyAuth(key, auth_value);

    const sig_len = @max(key.algorithm.keySize(), std.crypto.sign.Ed25519.Signature.encoded_length);
    const signature = try allocator.alloc(u8, sig_len);
    errdefer allocator.free(signature);
    @memset(signature, 0);

    var digest: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &digest);
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});

    var kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(key.private_seed);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
    const sig = try kp.sign(&digest, null);
    const sig_bytes = sig.toBytes();
    @memcpy(signature[0..sig_bytes.len], &sig_bytes);

    return signature;
}

/// Sign data with TPM key (fails closed if key has an auth_value configured)
pub fn sign(
    allocator: std.mem.Allocator,
    key: *const Key,
    data: []const u8,
) ![]u8 {
    return signWithAuth(allocator, key, data, null);
}

/// Encrypt data under TPM decryption key using AES-256-GCM (format: nonce(12) || tag(16) || ciphertext)
pub fn encrypt(
    allocator: std.mem.Allocator,
    key: *const Key,
    plaintext: []const u8,
) ![]u8 {
    if (!key.attributes.decrypt) {
        return error.KeyCannotDecrypt;
    }

    var nonce: [12]u8 = undefined;
    try compat.randomSecure(&nonce);

    const out = try allocator.alloc(u8, 12 + 16 + plaintext.len);
    errdefer allocator.free(out);

    @memcpy(out[0..12], &nonce);
    var tag: [16]u8 = undefined;
    var aad: [4]u8 = undefined;
    std.mem.writeInt(u32, &aad, key.handle, .little);

    std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(
        out[28..],
        &tag,
        plaintext,
        &aad,
        nonce,
        key.private_seed,
    );
    @memcpy(out[12..28], &tag);
    return out;
}

/// Decrypt AEAD-encrypted data with TPM key (enforces auth_value when set; fails closed on invalid ciphertext)
pub fn decryptWithAuth(
    allocator: std.mem.Allocator,
    key: *const Key,
    encrypted: []const u8,
    auth_value: ?[]const u8,
) ![]u8 {
    if (!key.attributes.decrypt) {
        return error.KeyCannotDecrypt;
    }
    try verifyKeyAuth(key, auth_value);

    // Must contain nonce(12) + auth_tag(16)
    if (encrypted.len < 28) {
        return error.InvalidCiphertext;
    }

    const nonce = encrypted[0..12].*;
    const tag = encrypted[12..28].*;
    const ciphertext = encrypted[28..];

    var aad: [4]u8 = undefined;
    std.mem.writeInt(u32, &aad, key.handle, .little);

    const plaintext = try allocator.alloc(u8, ciphertext.len);
    errdefer {
        std.crypto.secureZero(u8, plaintext);
        allocator.free(plaintext);
    }

    std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(
        plaintext,
        ciphertext,
        tag,
        &aad,
        nonce,
        key.private_seed,
    ) catch return error.DecryptionFailed;

    return plaintext;
}

/// Decrypt data with TPM key (fails closed if key has an auth_value configured)
pub fn decrypt(
    allocator: std.mem.Allocator,
    key: *const Key,
    encrypted: []const u8,
) ![]u8 {
    return decryptWithAuth(allocator, key, encrypted, null);
}

test "create primary key" {
    const testing = std.testing;

    var key = try createPrimary(
        testing.allocator,
        KeyHandles.OWNER,
        .storage,
        .rsa_2048,
    );
    defer key.deinit();

    try testing.expect(key.public_key.len == 256); // 2048 bits = 256 bytes
    try testing.expect(key.attributes.restricted);
    try testing.expect(key.attributes.decrypt);
}

test "create child key" {
    const testing = std.testing;

    var parent = try createPrimary(
        testing.allocator,
        KeyHandles.OWNER,
        .storage,
        .rsa_2048,
    );
    defer parent.deinit();

    var child = try createKey(
        testing.allocator,
        &parent,
        .signing,
        .rsa_2048,
        "my_auth_value",
    );
    defer child.deinit();

    try testing.expect(child.attributes.sign);
    try testing.expect(child.auth_value.len > 0);
}

test "sign with key" {
    const testing = std.testing;

    var key = try createPrimary(
        testing.allocator,
        KeyHandles.OWNER,
        .signing,
        .rsa_2048,
    );
    key.attributes.sign = true; // Override for test
    defer key.deinit();

    const data = "message to sign";
    const signature = try sign(testing.allocator, &key, data);
    defer testing.allocator.free(signature);

    try testing.expect(signature.len == 256);
}
