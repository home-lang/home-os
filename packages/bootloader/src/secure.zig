// Secure Boot Implementation
// UEFI Secure Boot with signature verification

const std = @import("std");
const compat = @import("compat.zig");
const uefi = @import("uefi.zig");
const Io = std.Io;

/// Secure Boot status
pub const SecureBootStatus = enum {
    disabled,
    enabled,
    setup_mode,
    audit_mode,
};

/// Signature algorithm
pub const SignatureAlgorithm = enum {
    rsa2048_sha256,
    rsa3072_sha256,
    rsa4096_sha256,
    ecdsa_p256_sha256,
    ecdsa_p384_sha384,
    ed25519,
};

/// Certificate
pub const Certificate = struct {
    data: []const u8,
    algorithm: SignatureAlgorithm,
    subject: [256]u8,
    subject_len: usize,
    issuer: [256]u8,
    issuer_len: usize,
    not_before: i64,
    not_after: i64,

    pub fn init(data: []const u8, algorithm: SignatureAlgorithm) Certificate {
        var cert: Certificate = undefined;
        cert.data = data;
        cert.algorithm = algorithm;

        @memset(&cert.subject, 0);
        cert.subject_len = 0;

        @memset(&cert.issuer, 0);
        cert.issuer_len = 0;

        cert.not_before = 0;
        cert.not_after = 0;

        return cert;
    }

    pub fn getSubject(self: *const Certificate) []const u8 {
        return self.subject[0..self.subject_len];
    }

    pub fn getIssuer(self: *const Certificate) []const u8 {
        return self.issuer[0..self.issuer_len];
    }

    pub fn isValid(self: *const Certificate, current_time: i64) bool {
        return current_time >= self.not_before and current_time <= self.not_after;
    }
};

/// Signature
pub const Signature = struct {
    data: []const u8,
    algorithm: SignatureAlgorithm,
    certificate: ?*const Certificate,

    pub fn init(data: []const u8, algorithm: SignatureAlgorithm) Signature {
        return .{
            .data = data,
            .algorithm = algorithm,
            .certificate = null,
        };
    }
};

/// Secure Boot database
pub const SecureBootDB = struct {
    allowed_certificates: std.ArrayList(Certificate),
    forbidden_hashes: std.ArrayList([32]u8),
    allocator: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex,

    pub fn init(allocator: std.mem.Allocator) SecureBootDB {
        return initWithIo(allocator, compat.io());
    }

    pub fn initWithIo(allocator: std.mem.Allocator, io: Io) SecureBootDB {
        return .{
            .allowed_certificates = std.ArrayList(Certificate).empty,
            .forbidden_hashes = std.ArrayList([32]u8).empty,
            .allocator = allocator,
            .io = io,
            .mutex = .init,
        };
    }

    pub fn deinit(self: *SecureBootDB) void {
        for (self.allowed_certificates.items) |cert| {
            self.allocator.free(cert.data);
        }
        self.allowed_certificates.deinit(self.allocator);
        self.forbidden_hashes.deinit(self.allocator);
    }

    pub fn addCertificate(self: *SecureBootDB, cert: Certificate) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var owned_cert = cert;
        const owned_data = try self.allocator.dupe(u8, cert.data);
        errdefer self.allocator.free(owned_data);
        owned_cert.data = owned_data;

        try self.allowed_certificates.append(self.allocator, owned_cert);
    }

    pub fn addForbiddenHash(self: *SecureBootDB, hash: [32]u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        try self.forbidden_hashes.append(self.allocator, hash);
    }

    pub fn findAllowedCertificate(self: *SecureBootDB, cert: *const Certificate) ?Certificate {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.allowed_certificates.items) |allowed| {
            if (std.mem.eql(u8, allowed.data, cert.data)) {
                return allowed;
            }
        }

        return null;
    }

    pub fn isCertificateAllowed(self: *SecureBootDB, cert: *const Certificate) bool {
        return self.findAllowedCertificate(cert) != null;
    }

    pub fn isHashForbidden(self: *SecureBootDB, hash: [32]u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.forbidden_hashes.items) |*forbidden| {
            if (std.mem.eql(u8, forbidden, &hash)) {
                return true;
            }
        }

        return false;
    }
};

/// Secure Boot verifier
pub const SecureBootVerifier = struct {
    database: SecureBootDB,
    status: SecureBootStatus,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) SecureBootVerifier {
        return initWithIo(allocator, compat.io());
    }

    pub fn initWithIo(allocator: std.mem.Allocator, io: Io) SecureBootVerifier {
        return .{
            .database = SecureBootDB.initWithIo(allocator, io),
            .status = .disabled,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *SecureBootVerifier) void {
        self.database.deinit();
    }

    pub fn enable(self: *SecureBootVerifier) void {
        self.status = .enabled;
    }

    pub fn disable(self: *SecureBootVerifier) void {
        self.status = .disabled;
    }

    pub fn isEnabled(self: *const SecureBootVerifier) bool {
        return self.status == .enabled;
    }

    /// Verify binary signature
    pub fn verifyBinary(
        self: *SecureBootVerifier,
        binary: []const u8,
        signature: *const Signature,
    ) !bool {
        return self.verifyBinaryWithIo(self.database.io, binary, signature);
    }

    pub fn verifyBinaryWithIo(
        self: *SecureBootVerifier,
        io: Io,
        binary: []const u8,
        signature: *const Signature,
    ) !bool {
        return self.verifyBinaryAt(Io.Clock.real.now(io).toSeconds(), binary, signature);
    }

    pub fn verifyBinaryAt(
        self: *SecureBootVerifier,
        current_time: i64,
        binary: []const u8,
        signature: *const Signature,
    ) !bool {
        if (!self.isEnabled()) {
            return true; // Secure boot disabled, allow everything
        }

        // Look up the authoritative trusted certificate record from DB;
        // never trust caller-supplied expiry or algorithm metadata!
        const untrusted_cert = signature.certificate orelse return error.NoCertificate;
        const trusted_cert = self.database.findAllowedCertificate(untrusted_cert) orelse {
            return error.CertificateNotTrusted;
        };

        if (!trusted_cert.isValid(current_time)) {
            return error.CertificateExpired;
        }

        if (signature.algorithm != trusted_cert.algorithm) {
            return error.AlgorithmMismatch;
        }

        // Compute hash of binary
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(binary, &hash, .{});

        // Check if hash is forbidden (dbx)
        if (self.database.isHashForbidden(hash)) {
            return error.BinaryForbidden;
        }

        // Cryptographically verify signature against trusted DB certificate public key (fail closed)
        if (signature.data.len == 0) {
            return error.InvalidSignature;
        }

        switch (trusted_cert.algorithm) {
            .ecdsa_p256_sha256 => {
                const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
                if (signature.data.len != Ecdsa.Signature.encoded_length) {
                    return error.InvalidSignature;
                }
                const pk = Ecdsa.PublicKey.fromSec1(trusted_cert.data) catch return error.InvalidSignature;
                const sig = Ecdsa.Signature.fromBytes(signature.data[0..Ecdsa.Signature.encoded_length].*);
                sig.verify(binary, pk) catch return error.InvalidSignature;
                return true;
            },
            .ecdsa_p384_sha384 => {
                const Ecdsa = std.crypto.sign.ecdsa.EcdsaP384Sha384;
                if (signature.data.len != Ecdsa.Signature.encoded_length) {
                    return error.InvalidSignature;
                }
                const pk = Ecdsa.PublicKey.fromSec1(trusted_cert.data) catch return error.InvalidSignature;
                const sig = Ecdsa.Signature.fromBytes(signature.data[0..Ecdsa.Signature.encoded_length].*);
                sig.verify(binary, pk) catch return error.InvalidSignature;
                return true;
            },
            .ed25519 => {
                const Ed25519 = std.crypto.sign.Ed25519;
                if (trusted_cert.data.len != Ed25519.PublicKey.encoded_length or
                    signature.data.len != Ed25519.Signature.encoded_length)
                {
                    return error.InvalidSignature;
                }
                const pk = Ed25519.PublicKey.fromBytes(trusted_cert.data[0..Ed25519.PublicKey.encoded_length].*) catch return error.InvalidSignature;
                const sig = Ed25519.Signature.fromBytes(signature.data[0..Ed25519.Signature.encoded_length].*);
                sig.verify(binary, pk) catch return error.InvalidSignature;
                return true;
            },
            .rsa2048_sha256, .rsa3072_sha256, .rsa4096_sha256 => {
                // Fail closed until an RSA PKCS#1 v1.5 / PSS verifier is linked
                return error.UnsupportedAlgorithm;
            },
        }
    }

    /// Load UEFI Secure Boot variables
    pub fn loadUEFIVariables(self: *SecureBootVerifier) !void {
        _ = self;

        // In production, would read UEFI variables:
        // - SecureBoot: Current status
        // - SetupMode: Setup mode flag
        // - PK: Platform Key
        // - KEK: Key Exchange Keys
        // - db: Authorized database
        // - dbx: Forbidden database

        // For now, just mark as enabled
    }
};

/// UEFI Secure Boot variable names
pub const UEFISecureBootVars = struct {
    pub const SECURE_BOOT_VAR: []const u8 = "SecureBoot";
    pub const SETUP_MODE_VAR: []const u8 = "SetupMode";
    pub const PK_VAR: []const u8 = "PK";
    pub const KEK_VAR: []const u8 = "KEK";
    pub const DB_VAR: []const u8 = "db";
    pub const DBX_VAR: []const u8 = "dbx";

    /// EFI Global Variable GUID
    pub const EFI_GLOBAL_VARIABLE_GUID = uefi.Guid{
        .data1 = 0x8BE4DF61,
        .data2 = 0x93CA,
        .data3 = 0x11d2,
        .data4 = [_]u8{ 0xAA, 0x0D, 0x00, 0xE0, 0x98, 0x03, 0x2B, 0x8C },
    };
};

test "certificate validity" {
    const testing = std.testing;

    const cert_data: [64]u8 = @splat(0x01);
    var cert = Certificate.init(&cert_data, .rsa2048_sha256);

    cert.not_before = 1000;
    cert.not_after = 2000;

    try testing.expect(cert.isValid(1500));
    try testing.expect(!cert.isValid(500));
    try testing.expect(!cert.isValid(3000));
}

test "secure boot database" {
    const testing = std.testing;

    var db = SecureBootDB.init(testing.allocator);
    defer db.deinit();

    // Add certificate
    const cert_data: [64]u8 = @splat(0x01);
    const cert = Certificate.init(&cert_data, .rsa2048_sha256);
    try db.addCertificate(cert);

    try testing.expect(db.isCertificateAllowed(&cert));

    // Add forbidden hash
    const hash: [32]u8 = @splat(0xFF);
    try db.addForbiddenHash(hash);

    try testing.expect(db.isHashForbidden(hash));

    const other_hash: [32]u8 = @splat(0x00);
    try testing.expect(!db.isHashForbidden(other_hash));
}

fn populateDatabaseForAllocationFailure(allocator: std.mem.Allocator) !void {
    var db = SecureBootDB.initWithIo(allocator, std.testing.io);
    defer db.deinit();

    const cert_data: [64]u8 = @splat(0x01);
    try db.addCertificate(Certificate.init(&cert_data, .rsa2048_sha256));
    try db.addForbiddenHash(@splat(0xFF));
}

test "secure boot database releases every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        populateDatabaseForAllocationFailure,
        .{},
    );
}

test "secure boot verifier" {
    const testing = std.testing;

    var verifier = SecureBootVerifier.init(testing.allocator);
    defer verifier.deinit();

    // Initially disabled
    try testing.expect(!verifier.isEnabled());

    // Enable
    verifier.enable();
    try testing.expect(verifier.isEnabled());

    // Disable
    verifier.disable();
    try testing.expect(!verifier.isEnabled());
}

test "signature verification" {
    const testing = std.testing;
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

    var verifier = SecureBootVerifier.initWithIo(testing.allocator, testing.io);
    defer verifier.deinit();

    const binary = "test binary data";
    const seed: [Ecdsa.KeyPair.seed_length]u8 = @splat(0x42);
    const kp = try Ecdsa.KeyPair.generateDeterministic(seed);
    const pk_sec1 = kp.public_key.toCompressedSec1();
    const raw_sig = try kp.sign(binary, null);
    const sig_bytes = raw_sig.toBytes();

    var signature = Signature.init(&sig_bytes, .ecdsa_p256_sha256);

    // Should succeed when disabled
    const result = try verifier.verifyBinary(binary, &signature);
    try testing.expect(result);

    var cert = Certificate.init(&pk_sec1, .ecdsa_p256_sha256);
    cert.not_before = 1000;
    cert.not_after = 2000;
    try verifier.database.addCertificate(cert);
    signature.certificate = &cert;
    verifier.enable();

    try testing.expect(try verifier.verifyBinaryAt(1500, binary, &signature));
    // Tampered binary must fail verification
    try testing.expectError(
        error.InvalidSignature,
        verifier.verifyBinaryAt(1500, "tampered binary", &signature),
    );
    try testing.expectError(
        error.CertificateExpired,
        verifier.verifyBinaryAt(2001, binary, &signature),
    );

    // Caller mutating its own cert copy cannot bypass DB-stored expiry
    cert.not_before = 0;
    cert.not_after = std.math.maxInt(i64);
    try testing.expectError(
        error.CertificateExpired,
        verifier.verifyBinaryAt(2001, binary, &signature),
    );
    // Update the trusted DB record to verify wall-clock path
    verifier.database.allowed_certificates.items[0].not_before = 0;
    verifier.database.allowed_certificates.items[0].not_after = std.math.maxInt(i64);
    try testing.expect(try verifier.verifyBinaryWithIo(testing.io, binary, &signature));

    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(binary, &hash, .{});
    try verifier.database.addForbiddenHash(hash);
    try testing.expectError(
        error.BinaryForbidden,
        verifier.verifyBinaryAt(1500, binary, &signature),
    );
}
