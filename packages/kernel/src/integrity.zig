// Home OS Kernel - File Integrity Monitoring (FIM)
// Verifies integrity of critical files and kernel modules

const std = @import("std");
const Basics = @import("basics");
const sync = @import("sync.zig");
const audit = @import("audit.zig");
const crypto = @import("crypto.zig");

// ============================================================================
// Hash Algorithm (Simple SHA-256-like)
// ============================================================================

const HASH_SIZE = 32; // 256 bits

pub const Hash = struct {
    bytes: [HASH_SIZE]u8,

    pub fn init() Hash {
        return .{ .bytes = @as([HASH_SIZE]u8, @splat(0)) };
    }

    pub fn equal(self: *const Hash, other: *const Hash) bool {
        return std.crypto.timing_safe.eql([HASH_SIZE]u8, self.bytes, other.bytes);
    }

    /// Convert hash to hex string
    pub fn toHex(self: *const Hash, buffer: []u8) ![]const u8 {
        if (buffer.len < HASH_SIZE * 2) return error.BufferTooSmall;

        const hex_chars = "0123456789abcdef";
        for (self.bytes, 0..) |byte, i| {
            buffer[i * 2] = hex_chars[byte >> 4];
            buffer[i * 2 + 1] = hex_chars[byte & 0xF];
        }

        return buffer[0 .. HASH_SIZE * 2];
    }
};

/// Cryptographic SHA-256 hash function
pub fn hashData(data: []const u8) Hash {
    return .{ .bytes = crypto.sha256(data) };
}

// ============================================================================
// File Integrity Record
// ============================================================================

pub const IntegrityRecord = struct {
    /// File path
    path: [256]u8,
    path_len: usize,
    /// Expected hash
    expected_hash: Hash,
    /// Last verification time
    last_check: u64,
    /// Check failures count
    failures: u32,

    pub fn init(path: []const u8, hash: Hash) !IntegrityRecord {
        if (path.len > 255) return error.PathTooLong;

        var record: IntegrityRecord = undefined;
        @memcpy(record.path[0..path.len], path);
        record.path_len = path.len;
        record.expected_hash = hash;
        record.last_check = 0;
        record.failures = 0;

        return record;
    }

    pub fn getPath(self: *const IntegrityRecord) []const u8 {
        return self.path[0..self.path_len];
    }
};

// ============================================================================
// Integrity Database
// ============================================================================

const MAX_MONITORED_FILES = 256;

pub const IntegrityDB = struct {
    records: [MAX_MONITORED_FILES]?IntegrityRecord,
    count: usize,
    lock: sync.RwLock,

    pub fn init() IntegrityDB {
        return .{
            .records = @as([MAX_MONITORED_FILES]?IntegrityRecord, @splat(null)),
            .count = 0,
            .lock = sync.RwLock.init(),
        };
    }

    /// Add file to integrity monitoring (replaces existing entry for the same path to prevent shadowing)
    pub fn addFile(self: *IntegrityDB, path: []const u8, hash: Hash) !void {
        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        const record = try IntegrityRecord.init(path, hash);

        // Replace existing record if path is already monitored
        for (&self.records) |*slot| {
            if (slot.*) |*existing| {
                if (Basics.mem.eql(u8, existing.getPath(), path)) {
                    existing.* = record;
                    return;
                }
            }
        }

        if (self.count >= MAX_MONITORED_FILES) {
            return error.DatabaseFull;
        }

        // Find empty slot
        for (&self.records) |*slot| {
            if (slot.* == null) {
                slot.* = record;
                self.count += 1;
                return;
            }
        }

        return error.DatabaseFull;
    }

    /// Verify file integrity
    pub fn verifyFile(self: *IntegrityDB, path: []const u8, data: []const u8) !bool {
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        // Find record
        for (&self.records) |*slot| {
            if (slot.*) |*record| {
                if (Basics.mem.eql(u8, record.getPath(), path)) {
                    // Hash the current data
                    const current_hash = hashData(data);

                    // Compare with expected hash
                    if (!current_hash.equal(&record.expected_hash)) {
                        // Integrity violation!
                        return false;
                    }

                    return true;
                }
            }
        }

        // File not monitored
        return error.FileNotMonitored;
    }

    /// Check if file is monitored
    pub fn isMonitored(self: *IntegrityDB, path: []const u8) bool {
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        for (self.records) |slot| {
            if (slot) |record| {
                if (Basics.mem.eql(u8, record.getPath(), path)) {
                    return true;
                }
            }
        }

        return false;
    }

    /// Update expected hash for a file (requires CAP_SYS_ADMIN and unlocked integrity policy)
    pub fn updateHash(self: *IntegrityDB, path: []const u8, new_hash: Hash) !void {
        const capabilities = @import("capabilities.zig");
        if (integrity_locked_down.load(.Acquire)) {
            return error.KernelLockedDown;
        }
        if (!capabilities.hasCapability(.CAP_SYS_ADMIN)) {
            return error.PermissionDenied;
        }

        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        for (&self.records) |*slot| {
            if (slot.*) |*record| {
                if (Basics.mem.eql(u8, record.getPath(), path)) {
                    record.expected_hash = new_hash;
                    return;
                }
            }
        }

        return error.FileNotMonitored;
    }
};

// Global integrity database (SMP-safe initialization via sync.Once)
var global_integrity_db: IntegrityDB = undefined;
var integrity_once = sync.Once.init();
var integrity_locked_down = @import("atomic.zig").AtomicBool.init(false);

/// Seal integrity database and trusted module keyring (irreversible kernel lockdown)
pub fn sealIntegrityPolicy() void {
    integrity_locked_down.store(true, .Release);
}

fn initIntegrityOnce() void {
    global_integrity_db = IntegrityDB.init();
}

/// Initialize integrity monitoring
pub fn init() void {
    integrity_once.call(initIntegrityOnce, .{});
}

/// Register a real measured hash for a critical system binary from boot manifest/initramfs
pub fn registerMeasuredFile(path: []const u8, expected_hash: Hash) !void {
    const capabilities = @import("capabilities.zig");
    if (integrity_locked_down.load(.Acquire)) {
        return error.KernelLockedDown;
    }
    if (!capabilities.hasCapability(.CAP_SYS_ADMIN)) {
        return error.PermissionDenied;
    }
    init();
    try global_integrity_db.addFile(path, expected_hash);
}

/// Verify file integrity before execution
pub fn verifyBeforeExec(path: []const u8, data: []const u8) !void {
    init();

    // Check if file is monitored
    if (!global_integrity_db.isMonitored(path)) {
        // Not a critical file, allow execution
        return;
    }

    // Verify integrity
    const verified = global_integrity_db.verifyFile(path, data) catch |err| {
        if (err == error.FileNotMonitored) return;
        return err;
    };

    if (!verified) {
        // Integrity violation!
        audit.logSecurityViolation("File integrity violation detected");

        var buf: [512]u8 = undefined;
        const msg = Basics.fmt.bufPrint(&buf, "Integrity check failed for: {s}", .{path}) catch "integrity_violation";
        audit.logSecurityViolation(msg);

        return error.IntegrityViolation;
    }
}

/// Add file to integrity monitoring (requires CAP_SYS_ADMIN and unlocked policy)
pub fn addMonitoredFile(path: []const u8, data: []const u8) !void {
    const capabilities = @import("capabilities.zig");
    if (integrity_locked_down.load(.Acquire)) {
        return error.KernelLockedDown;
    }
    if (!capabilities.hasCapability(.CAP_SYS_ADMIN)) {
        return error.PermissionDenied;
    }
    init();

    const hash = hashData(data);
    try global_integrity_db.addFile(path, hash);
}

// ============================================================================
// Pinned Trusted Kernel Module Keyring
// ============================================================================

const MAX_TRUSTED_KEYS: usize = 32;
var trusted_keys: [MAX_TRUSTED_KEYS][32]u8 = @splat(@as([32]u8, @splat(0)));
var trusted_key_count: usize = 0;
var trusted_keys_lock = sync.RwLock.init();

/// Register a trusted Ed25519 public key into the pinned kernel keyring
/// Requires CAP_SYS_MODULE (or CAP_SYS_ADMIN) and must occur before kernel lockdown seal.
pub fn addTrustedModuleKey(pub_key: [32]u8) !void {
    const capabilities = @import("capabilities.zig");
    if (integrity_locked_down.load(.Acquire)) {
        return error.KernelLockedDown;
    }
    if (!capabilities.hasCapability(.CAP_SYS_MODULE) and !capabilities.hasCapability(.CAP_SYS_ADMIN)) {
        return error.PermissionDenied;
    }

    trusted_keys_lock.acquireWrite();
    defer trusted_keys_lock.releaseWrite();

    if (trusted_key_count >= MAX_TRUSTED_KEYS) return error.KeyringFull;
    trusted_keys[trusted_key_count] = pub_key;
    trusted_key_count += 1;
}

/// Remove a trusted public key from the keyring (test/teardown helper)
fn removeTrustedModuleKey(pub_key: [32]u8) void {
    trusted_keys_lock.acquireWrite();
    defer trusted_keys_lock.releaseWrite();

    var i: usize = 0;
    while (i < trusted_key_count) : (i += 1) {
        if (std.crypto.timing_safe.eql([32]u8, trusted_keys[i], pub_key)) {
            trusted_keys[i] = trusted_keys[trusted_key_count - 1];
            trusted_keys[trusted_key_count - 1] = @splat(0);
            trusted_key_count -= 1;
            return;
        }
    }
}

/// Check in constant time whether a public key is pinned in the kernel keyring
pub fn isTrustedModuleKey(pub_key: [32]u8) bool {
    trusted_keys_lock.acquireRead();
    defer trusted_keys_lock.releaseRead();

    var found: bool = false;
    var i: usize = 0;
    while (i < trusted_key_count) : (i += 1) {
        if (std.crypto.timing_safe.eql([32]u8, trusted_keys[i], pub_key)) {
            found = true;
        }
    }
    return found;
}

// ============================================================================
// Kernel Module Verification
// ============================================================================

pub const ModuleSignature = struct {
    /// Module SHA-256 hash
    hash: Hash,
    /// Ed25519 signer public key (32 bytes, MUST match a pinned trusted kernel key)
    public_key: [32]u8 = @as([32]u8, @splat(0)),
    /// Ed25519 signature bytes (first 64 bytes used)
    signature: [256]u8 = @as([256]u8, @splat(0)),
    signature_len: usize = 0,

    pub fn verify(self: *const ModuleSignature, module_data: []const u8) bool {
        const Ed25519 = std.crypto.sign.Ed25519;

        // Reject any untrusted/self-signed public key not pinned in the kernel keyring
        if (!isTrustedModuleKey(self.public_key)) {
            return false;
        }

        const computed_hash = hashData(module_data);
        if (!computed_hash.equal(&self.hash)) {
            return false;
        }

        if (self.signature_len != Ed25519.Signature.encoded_length) {
            return false;
        }

        const sig_bytes: [Ed25519.Signature.encoded_length]u8 = self.signature[0..Ed25519.Signature.encoded_length].*;
        const sig = Ed25519.Signature.fromBytes(sig_bytes);
        const pk = Ed25519.PublicKey.fromBytes(self.public_key) catch return false;

        sig.verify(&computed_hash.bytes, pk) catch return false;
        return true;
    }
};

/// Verify kernel module before loading (signatures enforced by default)
pub fn verifyKernelModule(module_data: []const u8, signature: ?*const ModuleSignature) !void {
    const require_signatures = true;

    if (require_signatures) {
        const sig = signature orelse {
            audit.logSecurityViolation("Unsigned kernel module rejected");
            return error.MissingSignature;
        };

        if (!sig.verify(module_data)) {
            audit.logSecurityViolation("Kernel module signature verification failed");
            return error.InvalidSignature;
        }
    } else {
        if (signature) |sig| {
            if (!sig.verify(module_data)) {
                audit.logSecurityViolation("Kernel module integrity check failed");
                return error.IntegrityCheckFailed;
            }
        }
    }
}

// ============================================================================
// Tests
// ============================================================================

test "hash data" {
    const data1 = "hello world";
    const data2 = "hello world";
    const data3 = "goodbye world";

    const hash1 = hashData(data1);
    const hash2 = hashData(data2);
    const hash3 = hashData(data3);

    try Basics.testing.expect(hash1.equal(&hash2));
    try Basics.testing.expect(!hash1.equal(&hash3));
}

test "integrity database add file" {
    var db = IntegrityDB.init();

    const hash = hashData("test data");
    try db.addFile("/test/file", hash);

    try Basics.testing.expect(db.isMonitored("/test/file"));
    try Basics.testing.expect(!db.isMonitored("/other/file"));
}

test "integrity database verify file" {
    var db = IntegrityDB.init();

    const data = "correct data";
    const hash = hashData(data);
    try db.addFile("/test/file", hash);

    // Verify with correct data
    const result1 = try db.verifyFile("/test/file", data);
    try Basics.testing.expect(result1);

    // Verify with wrong data
    const wrong_data = "wrong data";
    const result2 = try db.verifyFile("/test/file", wrong_data);
    try Basics.testing.expect(!result2);
}

test "hash to hex" {
    const data = "test";
    const hash = hashData(data);

    var buffer: [64]u8 = undefined;
    const hex = try hash.toHex(&buffer);

    try Basics.testing.expect(hex.len == 64); // 32 bytes = 64 hex chars
}

test "module signature verification" {
    const Ed25519 = std.crypto.sign.Ed25519;
    const process = @import("process.zig");
    const module_data = "module code here";
    const hash = hashData(module_data);

    const kp = try Ed25519.KeyPair.generateDeterministic(@as([32]u8, @splat(0x42)));
    const ed_sig = try kp.sign(&hash.bytes, null);
    const sig_bytes = ed_sig.toBytes();

    // Register test key with privileged process context (and clean up afterward)
    const root_proc = try process.Process.create(Basics.testing.allocator, "test_modsign");
    defer root_proc.destroy(Basics.testing.allocator);
    process.setCurrent(root_proc);
    defer process.setCurrent(null);

    try addTrustedModuleKey(kp.public_key.bytes);
    defer removeTrustedModuleKey(kp.public_key.bytes);

    var sig = ModuleSignature{
        .hash = hash,
        .public_key = kp.public_key.bytes,
        .signature = @as([256]u8, @splat(0)),
        .signature_len = sig_bytes.len,
    };
    @memcpy(sig.signature[0..sig_bytes.len], &sig_bytes);

    try Basics.testing.expect(sig.verify(module_data));

    const wrong_data = "wrong module code";
    try Basics.testing.expect(!sig.verify(wrong_data));

    // Tampered signature must fail
    sig.signature[0] ^= 0xFF;
    try Basics.testing.expect(!sig.verify(module_data));
}
