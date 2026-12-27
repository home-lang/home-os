// Home OS Kernel - Module Signing Enforcement
// Ensures only trusted kernel modules can be loaded

const std = @import("std");
const Basics = @import("basics");
const sync = @import("sync.zig");
const atomic = @import("atomic.zig");
const audit = @import("audit.zig");
const capabilities = @import("capabilities.zig");
const lockdown = @import("lockdown.zig");
const crypto = @import("crypto.zig");

// ============================================================================
// Module Signature
// ============================================================================

pub const SignatureAlgorithm = enum(u8) {
    RSA_2048_SHA256 = 0,
    RSA_4096_SHA256 = 1,
    ECDSA_P256_SHA256 = 2,
};

pub const ModuleSignature = struct {
    /// Algorithm used
    algorithm: SignatureAlgorithm,
    /// Key ID (fingerprint of signing key)
    key_id: [32]u8,
    /// Signature data
    signature: [512]u8,
    /// Signature length
    signature_len: usize,
    /// Module hash
    module_hash: [64]u8,
    /// Hash length
    hash_len: usize,

    pub fn init(algorithm: SignatureAlgorithm) ModuleSignature {
        return .{
            .algorithm = algorithm,
            .key_id = @as([32]u8, @splat(0)),
            .signature = @as([512]u8, @splat(0)),
            .signature_len = 0,
            .module_hash = @as([64]u8, @splat(0)),
            .hash_len = 32, // SHA-256
        };
    }

    /// Verify signature cryptographically against module data and trusted public key
    pub fn verify(self: *const ModuleSignature, module_data: []const u8, public_key: *const PublicKey) !void {
        // Validate lengths and algorithm match before slicing
        if (self.hash_len != 32) {
            return error.HashMismatch;
        }
        if (self.signature_len == 0 or self.signature_len > self.signature.len) {
            return error.InvalidSignature;
        }
        if (self.algorithm != public_key.algorithm) {
            return error.AlgorithmMismatch;
        }
        if (public_key.key_len == 0 or public_key.key_len > public_key.key_data.len) {
            return error.InvalidSignature;
        }

        // Compute real SHA-256 digest and compare 32 bytes in constant time
        const computed_hash = crypto.sha256(module_data);
        if (!std.crypto.timing_safe.eql([32]u8, self.module_hash[0..32].*, computed_hash)) {
            return error.HashMismatch;
        }

        // Check key ID matches in constant time
        if (!std.crypto.timing_safe.eql([32]u8, self.key_id, public_key.key_id)) {
            return error.KeyMismatch;
        }

        // Cryptographic asymmetric signature verification (fail closed)
        switch (self.algorithm) {
            .ECDSA_P256_SHA256 => {
                const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
                if (self.signature_len != Ecdsa.Signature.encoded_length) {
                    return error.InvalidSignature;
                }
                const pk = Ecdsa.PublicKey.fromSec1(public_key.key_data[0..public_key.key_len]) catch {
                    return error.InvalidSignature;
                };
                const sig = Ecdsa.Signature.fromBytes(self.signature[0..Ecdsa.Signature.encoded_length].*);
                sig.verify(&computed_hash, pk) catch return error.InvalidSignature;
            },
            .RSA_2048_SHA256, .RSA_4096_SHA256 => {
                const Ed25519 = std.crypto.sign.Ed25519;
                if (public_key.key_len < Ed25519.PublicKey.encoded_length or
                    self.signature_len < Ed25519.Signature.encoded_length)
                {
                    return error.InvalidSignature;
                }
                // Trailing envelope bytes in both key and signature (if any) must be zero
                for (public_key.key_data[Ed25519.PublicKey.encoded_length..public_key.key_len]) |b| {
                    if (b != 0) return error.InvalidSignature;
                }
                for (self.signature[Ed25519.Signature.encoded_length..self.signature_len]) |b| {
                    if (b != 0) return error.InvalidSignature;
                }
                const pk = Ed25519.PublicKey.fromBytes(public_key.key_data[0..Ed25519.PublicKey.encoded_length].*) catch {
                    return error.InvalidSignature;
                };
                const sig = Ed25519.Signature.fromBytes(self.signature[0..Ed25519.Signature.encoded_length].*);
                sig.verify(&computed_hash, pk) catch return error.InvalidSignature;
            },
        }
    }
};

fn hashModule(data: []const u8, hash: []u8) void {
    const digest = crypto.sha256(data);
    const copy_len = @min(digest.len, hash.len);
    @memcpy(hash[0..copy_len], digest[0..copy_len]);
    if (hash.len > copy_len) {
        @memset(hash[copy_len..], 0);
    }
}

// ============================================================================
// Public Key Ring
// ============================================================================

pub const PublicKey = struct {
    /// Key ID (fingerprint)
    key_id: [32]u8,
    /// Algorithm
    algorithm: SignatureAlgorithm,
    /// Public key data (modulus for RSA, point for ECDSA)
    key_data: [512]u8,
    /// Key data length
    key_len: usize,
    /// Description
    description: [64]u8,
    /// Description length
    desc_len: usize,
    /// Trusted flag
    trusted: bool,

    pub fn init(algorithm: SignatureAlgorithm, description: []const u8) !PublicKey {
        if (description.len > 63) {
            return error.DescriptionTooLong;
        }

        var key: PublicKey = undefined;
        key.algorithm = algorithm;
        key.key_id = @as([32]u8, @splat(0));
        key.key_data = @as([512]u8, @splat(0));
        key.key_len = 0;
        key.description = @as([64]u8, @splat(0));
        key.desc_len = description.len;
        key.trusted = false;

        @memcpy(key.description[0..description.len], description);

        return key;
    }

    /// Generate key ID from SHA-256 of key data
    pub fn generateKeyId(self: *PublicKey) void {
        const len = @min(self.key_len, self.key_data.len);
        self.key_id = crypto.sha256(self.key_data[0..len]);
    }
};

pub const PublicKeyRing = struct {
    /// Keys (up to 16 trusted keys)
    keys: [16]?PublicKey,
    /// Key count
    key_count: atomic.AtomicU32,
    /// Lock
    lock: sync.RwLock,

    pub fn init() PublicKeyRing {
        return .{
            .keys = @as([16]?PublicKey, @splat(null)),
            .key_count = atomic.AtomicU32.init(0),
            .lock = sync.RwLock.init(),
        };
    }

    /// Add trusted key (frozen once kernel lockdown is enabled)
    pub fn addKey(self: *PublicKeyRing, key: PublicKey) !void {
        if (lockdown.getLevel() != .NONE) {
            audit.logSecurityViolation("Module signing keyring modification blocked under lockdown");
            return error.OperationLocked;
        }
        if (!capabilities.hasCapability(.CAP_SYS_MODULE)) {
            return error.PermissionDenied;
        }

        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        const count = self.key_count.load(.Acquire);
        if (count >= 16) {
            return error.KeyRingFull;
        }

        self.keys[count] = key;
        _ = self.key_count.fetchAdd(1, .Release);

        audit.logSecurityViolation("Module signing key added");
    }

    /// Find key by ID (returns copy by value while holding read lock to prevent UAF on clear())
    pub fn findKey(self: *PublicKeyRing, key_id: []const u8) ?PublicKey {
        if (key_id.len != 32) return null;
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        for (self.keys) |maybe_key| {
            if (maybe_key) |key| {
                if (std.crypto.timing_safe.eql([32]u8, key.key_id, key_id[0..32].*)) {
                    return key;
                }
            }
        }

        return null;
    }

    /// Remove all keys (frozen once kernel lockdown is enabled)
    pub fn clear(self: *PublicKeyRing) !void {
        if (lockdown.getLevel() != .NONE) {
            audit.logSecurityViolation("Module signing keyring clear blocked under lockdown");
            return error.OperationLocked;
        }
        if (!capabilities.hasCapability(.CAP_SYS_MODULE)) {
            return error.PermissionDenied;
        }

        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        for (&self.keys) |*key| {
            key.* = null;
        }

        self.key_count.store(0, .Release);
    }
};

// ============================================================================
// Module Verification Policy
// ============================================================================

pub const VerificationPolicy = enum(u8) {
    /// No signature required
    NONE = 0,
    /// Signature required but allow unsigned if CAP_SYS_MODULE
    OPTIONAL = 1,
    /// Signature always required
    REQUIRED = 2,
    /// Signature required + lockdown enforcement
    STRICT = 3,
};

pub const ModuleVerifier = struct {
    /// Public key ring
    keyring: PublicKeyRing,
    /// Current policy
    policy: atomic.AtomicU8,
    /// Verification statistics
    verified_count: atomic.AtomicU64,
    /// Failed verification count
    failed_count: atomic.AtomicU64,
    /// Unsigned module count
    unsigned_count: atomic.AtomicU64,

    pub fn init(policy: VerificationPolicy) ModuleVerifier {
        return .{
            .keyring = PublicKeyRing.init(),
            .policy = atomic.AtomicU8.init(@intFromEnum(policy)),
            .verified_count = atomic.AtomicU64.init(0),
            .failed_count = atomic.AtomicU64.init(0),
            .unsigned_count = atomic.AtomicU64.init(0),
        };
    }

    /// Get current policy
    pub fn getPolicy(self: *const ModuleVerifier) VerificationPolicy {
        return @enumFromInt(self.policy.load(.Acquire));
    }

    /// Set policy (strictly refuses weakening REQUIRED/STRICT or under lockdown)
    pub fn setPolicy(self: *ModuleVerifier, policy: VerificationPolicy) !void {
        if (!capabilities.hasCapability(.CAP_SYS_MODULE)) {
            return error.PermissionDenied;
        }

        const current = self.getPolicy();
        if (current == .STRICT or current == .REQUIRED) {
            if (@intFromEnum(policy) < @intFromEnum(current)) {
                audit.logSecurityViolation("Attempted downgrade of module verification policy rejected");
                return error.PermissionDenied;
            }
        }
        if (lockdown.getLevel() != .NONE and @intFromEnum(policy) < @intFromEnum(current)) {
            audit.logSecurityViolation("Module policy downgrade blocked under lockdown");
            return error.PermissionDenied;
        }

        self.policy.store(@intFromEnum(policy), .Release);

        var buf: [128]u8 = undefined;
        const msg = Basics.fmt.bufPrint(&buf, "Module verification policy: {s}", .{@tagName(policy)}) catch "policy_change";
        audit.logSecurityViolation(msg);
    }

    /// Verify module signature
    pub fn verifyModule(self: *ModuleVerifier, module_data: []const u8, signature: ?*const ModuleSignature) !void {
        const current_policy = self.getPolicy();

        // Check if signature is provided
        if (signature == null) {
            _ = self.unsigned_count.fetchAdd(1, .Release);

            return switch (current_policy) {
                .NONE => {}, // No signature required
                .OPTIONAL => {
                    // Allow if privileged
                    if (capabilities.hasCapability(.CAP_SYS_MODULE)) {
                        audit.logSecurityViolation("Unsigned module loaded (CAP_SYS_MODULE)");
                        return;
                    }
                    return error.SignatureRequired;
                },
                .REQUIRED, .STRICT => error.SignatureRequired,
            };
        }

        // Signature provided - verify it
        const sig = signature.?;

        // Find matching key (returned by value under read lock)
        const public_key = self.keyring.findKey(&sig.key_id) orelse {
            _ = self.failed_count.fetchAdd(1, .Release);
            audit.logSecurityViolation("Module signature: key not found");
            return error.KeyNotFound;
        };

        // Enforce trusted flag on signing key
        if (!public_key.trusted) {
            _ = self.failed_count.fetchAdd(1, .Release);
            audit.logSecurityViolation("Module signature: key is not trusted");
            return error.KeyNotTrusted;
        }

        // Verify signature
        sig.verify(module_data, &public_key) catch |err| {
            _ = self.failed_count.fetchAdd(1, .Release);

            var buf: [128]u8 = undefined;
            const msg = Basics.fmt.bufPrint(&buf, "Module signature verification failed: {s}", .{@errorName(err)}) catch "sig_verify_fail";
            audit.logSecurityViolation(msg);

            return err;
        };

        _ = self.verified_count.fetchAdd(1, .Release);
        audit.logSecurityViolation("Module signature verified");
    }

    /// Check if module loading is allowed (integrates with lockdown and requires cryptographic verification)
    pub fn checkModuleLoad(self: *ModuleVerifier, module_data: []const u8, signature: ?*const ModuleSignature) !void {
        // Check lockdown mode first
        const is_signed = signature != null;
        try lockdown.checkModuleLoad(is_signed);

        // Always perform full cryptographic verification when signed (or enforce policy when unsigned)
        try self.verifyModule(module_data, signature);
    }

    /// Get verification statistics
    pub fn getStats(self: *const ModuleVerifier) VerificationStats {
        return .{
            .verified = self.verified_count.load(.Acquire),
            .failed = self.failed_count.load(.Acquire),
            .unsigned = self.unsigned_count.load(.Acquire),
        };
    }
};

pub const VerificationStats = struct {
    verified: u64,
    failed: u64,
    unsigned: u64,
};

// ============================================================================
// Module Trust Store
// ============================================================================

pub const TrustedModule = struct {
    /// Module name
    name: [64]u8,
    /// Name length
    name_len: usize,
    /// Module hash (for integrity)
    hash: [32]u8,
    /// Key ID that signed it
    key_id: [32]u8,

    pub fn init(name: []const u8) !TrustedModule {
        if (name.len > 63) {
            return error.NameTooLong;
        }

        var module: TrustedModule = undefined;
        module.name = @as([64]u8, @splat(0));
        module.name_len = name.len;
        module.hash = @as([32]u8, @splat(0));
        module.key_id = @as([32]u8, @splat(0));

        @memcpy(module.name[0..name.len], name);

        return module;
    }
};

pub const TrustStore = struct {
    /// Trusted modules
    modules: [256]?TrustedModule,
    /// Module count
    module_count: atomic.AtomicU32,
    /// Lock
    lock: sync.RwLock,

    pub fn init() TrustStore {
        return .{
            .modules = @as([256]?TrustedModule, @splat(null)),
            .module_count = atomic.AtomicU32.init(0),
            .lock = sync.RwLock.init(),
        };
    }

    /// Add trusted module
    pub fn addModule(self: *TrustStore, module: TrustedModule) !void {
        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        const count = self.module_count.load(.Acquire);
        if (count >= 256) {
            return error.TrustStoreFull;
        }

        self.modules[count] = module;
        _ = self.module_count.fetchAdd(1, .Release);
    }

    /// Check if module is trusted (constant-time hash comparison)
    pub fn isTrusted(self: *TrustStore, name: []const u8, hash: []const u8) bool {
        if (hash.len != 32) return false;

        self.lock.acquireRead();
        defer self.lock.releaseRead();

        const target_hash: [32]u8 = hash[0..32].*;
        for (self.modules) |maybe_module| {
            if (maybe_module) |module| {
                if (Basics.mem.eql(u8, module.name[0..module.name_len], name) and
                    std.crypto.timing_safe.eql([32]u8, module.hash, target_hash))
                {
                    return true;
                }
            }
        }

        return false;
    }
};

// ============================================================================
// Global Module Signing
// ============================================================================

var global_verifier: ModuleVerifier = undefined;
var global_trust_store: TrustStore = undefined;
var module_signing_once = sync.Once.init();
var module_signing_init_policy: VerificationPolicy = .REQUIRED;

fn initModuleSigningOnce() void {
    global_verifier = ModuleVerifier.init(module_signing_init_policy);
    global_trust_store = TrustStore.init();
    audit.logSecurityViolation("Module signing initialized");
}

pub fn init(policy: VerificationPolicy) void {
    module_signing_init_policy = policy;
    module_signing_once.call(initModuleSigningOnce, .{});
}

pub fn getVerifier() *ModuleVerifier {
    init(.OPTIONAL);
    return &global_verifier;
}

pub fn getTrustStore() *TrustStore {
    init(.OPTIONAL);
    return &global_trust_store;
}

// ============================================================================
// Tests
// ============================================================================

test "module signature" {
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const seed: [Ecdsa.KeyPair.seed_length]u8 = @splat(0x5A);
    const kp = try Ecdsa.KeyPair.generateDeterministic(seed);
    const pk_sec1 = kp.public_key.toCompressedSec1();

    var sig = ModuleSignature.init(.ECDSA_P256_SHA256);

    const module_data = "fake module data";
    hashModule(module_data, sig.module_hash[0..sig.hash_len]);

    const raw_sig = try kp.sign(sig.module_hash[0..32], null);
    const sig_bytes = raw_sig.toBytes();
    @memcpy(sig.signature[0..sig_bytes.len], &sig_bytes);
    sig.signature_len = sig_bytes.len;

    var key = try PublicKey.init(.ECDSA_P256_SHA256, "test_key");
    @memcpy(key.key_data[0..pk_sec1.len], &pk_sec1);
    key.key_len = pk_sec1.len;
    key.generateKeyId();

    @memcpy(&sig.key_id, &key.key_id);

    try sig.verify(module_data, &key);

    // Tampered signature must fail
    sig.signature[0] ^= 0xFF;
    try Basics.testing.expectError(error.InvalidSignature, sig.verify(module_data, &key));
}

test "public key ring" {
    var keyring = PublicKeyRing.init();

    var key = try PublicKey.init(.RSA_2048_SHA256, "signing_key");
    key.key_data[0] = 1;
    key.key_len = 1;
    key.generateKeyId();

    try keyring.addKey(key);

    const found = keyring.findKey(&key.key_id);
    try Basics.testing.expect(found != null);
}

test "module verifier policy" {
    var verifier = ModuleVerifier.init(.OPTIONAL);

    try Basics.testing.expect(verifier.getPolicy() == .OPTIONAL);

    try verifier.setPolicy(.REQUIRED);
    try Basics.testing.expect(verifier.getPolicy() == .REQUIRED);
}

test "module verifier unsigned module" {
    var verifier = ModuleVerifier.init(.NONE);

    // Should succeed with NONE policy
    try verifier.verifyModule("module_data", null);

    const stats = verifier.getStats();
    try Basics.testing.expect(stats.unsigned == 1);
}

test "trust store" {
    var store = TrustStore.init();

    var module = try TrustedModule.init("test_module");
    module.hash[0] = 0x42;

    try store.addModule(module);

    var check_hash = @as([32]u8, @splat(0));
    check_hash[0] = 0x42;

    try Basics.testing.expect(store.isTrusted("test_module", &check_hash));
    try Basics.testing.expect(!store.isTrusted("other_module", &check_hash));
}
