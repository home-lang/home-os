// Home OS Kernel - Password Hashing
// Secure password storage using bcrypt-style hashing

const std = @import("std");
const Basics = @import("basics");
const random = @import("random.zig");
const self_mod = @This();

// ============================================================================
// Password Hashing Constants
// ============================================================================

const SALT_LENGTH = 16; // 128 bits
const HASH_LENGTH = 32; // 256 bits
const MIN_COST: u8 = 12; // Floor: 4,096 rounds minimum
const DEFAULT_COST: u8 = 17; // 2^17 = 131,072 PBKDF2-HMAC-SHA256 rounds
const MAX_COST: u8 = 20; // Cap: 1,048,576 rounds (always fits 2 decimal digits)

// ============================================================================
// Password Hash Structure
// ============================================================================

pub const PasswordHash = struct {
    /// Salt (random bytes)
    salt: [SALT_LENGTH]u8,
    /// Hash output
    hash: [HASH_LENGTH]u8,
    /// Cost factor (iterations = 2^cost)
    cost: u8,

    /// Format: $2b$[cost]$[salt_hex][hash_hex] (full 16-byte salt + 32-byte hash)
    pub fn toString(self: *const PasswordHash, buffer: []u8) ![]const u8 {
        const required_len = 4 + 2 + 1 + (SALT_LENGTH * 2) + (HASH_LENGTH * 2);
        if (buffer.len < required_len) return error.BufferTooSmall;

        var pos: usize = 0;

        // Prefix
        @memcpy(buffer[pos .. pos + 4], "$2b$");
        pos += 4;

        // Cost (2 digits; reject out-of-range cost >= 100)
        if (self.cost > 99) return error.InvalidCost;
        buffer[pos] = '0' + (self.cost / 10);
        buffer[pos + 1] = '0' + (self.cost % 10);
        pos += 2;

        buffer[pos] = '$';
        pos += 1;

        const hex_chars = "0123456789abcdef";

        // Salt (hex encoded)
        for (self.salt) |byte| {
            buffer[pos] = hex_chars[byte >> 4];
            buffer[pos + 1] = hex_chars[byte & 0xF];
            pos += 2;
        }

        // Full 32-byte hash (hex encoded)
        for (self.hash) |byte| {
            buffer[pos] = hex_chars[byte >> 4];
            buffer[pos + 1] = hex_chars[byte & 0xF];
            pos += 2;
        }

        return buffer[0..pos];
    }
};

// ============================================================================
// Password Hashing Functions
// ============================================================================

/// Generate a random salt
fn generateSalt() [SALT_LENGTH]u8 {
    var salt: [SALT_LENGTH]u8 = undefined;
    random.getRandomBytes(&salt);
    return salt;
}

/// Key derivation using PBKDF2-HMAC-SHA256
fn deriveKey(password: []const u8, salt: []const u8, iterations: u32, output: []u8) !void {
    const rounds: u32 = if (iterations == 0) 1 else iterations;
    try std.crypto.pwhash.pbkdf2(output, password, salt, rounds, std.crypto.auth.hmac.sha2.HmacSha256);
}

/// Hash a password with automatic salt generation
pub fn hashPassword(password: []const u8, cost: u8) !PasswordHash {
    if (password.len == 0) return error.EmptyPassword;
    if (password.len > 128) return error.PasswordTooLong;
    if (cost < MIN_COST) return error.CostTooLow;
    if (cost > MAX_COST) return error.CostTooHigh;

    const salt = generateSalt();
    const iterations = @as(u32, 1) << @intCast(cost);

    var hash: [HASH_LENGTH]u8 = undefined;
    try deriveKey(password, &salt, iterations, &hash);

    return PasswordHash{
        .salt = salt,
        .hash = hash,
        .cost = cost,
    };
}

/// Hash a password with a specific salt (for verification)
pub fn hashPasswordWithSalt(password: []const u8, salt: []const u8, cost: u8) !PasswordHash {
    if (password.len == 0) return error.EmptyPassword;
    if (password.len > 128) return error.PasswordTooLong;
    if (cost < MIN_COST) return error.CostTooLow;
    if (cost > MAX_COST) return error.CostTooHigh;
    if (salt.len != SALT_LENGTH) return error.InvalidSalt;

    var salt_copy: [SALT_LENGTH]u8 = undefined;
    @memcpy(&salt_copy, salt);

    const iterations = @as(u32, 1) << @intCast(cost);

    var hash: [HASH_LENGTH]u8 = undefined;
    try deriveKey(password, salt, iterations, &hash);

    return PasswordHash{
        .salt = salt_copy,
        .hash = hash,
        .cost = cost,
    };
}

/// Verify a password against a hash
pub fn verifyPassword(password: []const u8, stored_hash: *const PasswordHash) !bool {
    // Hash the password with the same salt and cost
    const candidate = try hashPasswordWithSalt(password, &stored_hash.salt, stored_hash.cost);

    // Constant-time comparison to prevent timing attacks
    return constantTimeEqual(&candidate.hash, &stored_hash.hash);
}

/// Constant-time comparison of two byte arrays.
/// Always compares the full length of `a` to prevent timing side-channels.
fn constantTimeEqual(a: []const u8, b: []const u8) bool {
    // XOR-accumulate over the shorter length, then fold in the length mismatch.
    // This avoids an early return that would leak the length difference via timing.
    const min_len = @min(a.len, b.len);
    var result: u8 = 0;
    for (0..min_len) |i| {
        result |= a[i] ^ b[i];
    }
    // Lengths must match too — fold this into the result without branching.
    result |= @as(u8, @intFromBool(a.len != b.len));
    return result == 0;
}

// ============================================================================
// User Database Entry
// ============================================================================

pub const UserEntry = struct {
    username: [32]u8,
    username_len: usize,
    password_hash: PasswordHash,
    uid: u32,
    gid: u32,

    pub fn init(username: []const u8, password: []const u8, uid: u32, gid: u32) !UserEntry {
        if (username.len > 31) return error.UsernameTooLong;

        var entry: UserEntry = undefined;
        entry.username = @as([32]u8, @splat(0));

        // Copy username
        @memcpy(entry.username[0..username.len], username);
        entry.username_len = username.len;

        // Hash password
        entry.password_hash = try hashPassword(password, DEFAULT_COST);

        entry.uid = uid;
        entry.gid = gid;

        return entry;
    }

    pub fn getUsername(self: *const UserEntry) []const u8 {
        return self.username[0..self.username_len];
    }

    pub fn verifyPassword(self: *const UserEntry, candidate_password: []const u8) !bool {
        return self_mod.verifyPassword(candidate_password, &self.password_hash);
    }
};

// ============================================================================
// Tests
// ============================================================================

test "generate salt" {
    const salt1 = generateSalt();
    const salt2 = generateSalt();

    // Salts should be different (very high probability)
    var different = false;
    for (salt1, salt2) |b1, b2| {
        if (b1 != b2) {
            different = true;
            break;
        }
    }

    try Basics.testing.expect(different);
}

test "hash password" {
    const password = "test_password_123";
    const hash = try hashPassword(password, MIN_COST);

    try Basics.testing.expect(hash.cost == MIN_COST);
    try Basics.testing.expect(hash.salt.len == SALT_LENGTH);
    try Basics.testing.expect(hash.hash.len == HASH_LENGTH);
    try Basics.testing.expectError(error.CostTooLow, hashPassword(password, 4));
}

test "verify password success" {
    const password = "correct_password";
    const hash = try hashPassword(password, MIN_COST);

    const verified = try verifyPassword(password, &hash);
    try Basics.testing.expect(verified);
}

test "verify password failure" {
    const password = "correct_password";
    const wrong_password = "wrong_password";

    const hash = try hashPassword(password, MIN_COST);

    const verified = try verifyPassword(wrong_password, &hash);
    try Basics.testing.expect(!verified);
}

test "same password different salts" {
    const password = "same_password";

    const hash1 = try hashPassword(password, MIN_COST);
    const hash2 = try hashPassword(password, MIN_COST);

    // Salts should be different
    var salts_different = false;
    for (hash1.salt, hash2.salt) |b1, b2| {
        if (b1 != b2) {
            salts_different = true;
            break;
        }
    }

    try Basics.testing.expect(salts_different);

    // Hashes should be different (because salts are different)
    var hashes_different = false;
    for (hash1.hash, hash2.hash) |b1, b2| {
        if (b1 != b2) {
            hashes_different = true;
            break;
        }
    }

    try Basics.testing.expect(hashes_different);
}

test "constant time comparison" {
    const a = "hello";
    const b = "hello";
    const c = "world";

    try Basics.testing.expect(constantTimeEqual(a, b));
    try Basics.testing.expect(!constantTimeEqual(a, c));
}

test "user entry creation" {
    const entry = try UserEntry.init("testuser", "password123", 1000, 1000);

    try Basics.testing.expectEqualStrings("testuser", entry.getUsername());
    try Basics.testing.expect(entry.uid == 1000);
    try Basics.testing.expect(entry.gid == 1000);
}

test "empty password rejection" {
    const result = hashPassword("", MIN_COST);
    try Basics.testing.expectError(error.EmptyPassword, result);
}

test "password hash to string" {
    const hash = try hashPassword("test", MIN_COST);

    var buffer: [128]u8 = undefined;
    const str = try hash.toString(&buffer);

    // Should start with $2b$
    try Basics.testing.expect(str.len > 4);
    try Basics.testing.expect(str[0] == '$');
    try Basics.testing.expect(str[1] == '2');
    try Basics.testing.expect(str[2] == 'b');
    try Basics.testing.expect(str[3] == '$');
}
