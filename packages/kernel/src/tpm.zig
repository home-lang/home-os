// Home OS Kernel - TPM (Trusted Platform Module) Support
// Hardware-backed secure storage and attestation

const std = @import("std");
const Basics = @import("basics");
const sync = @import("sync.zig");
const atomic = @import("atomic.zig");
const audit = @import("audit.zig");
const random = @import("random.zig");
const capabilities = @import("capabilities.zig");
const process = @import("process.zig");

fn requireTpmPrivilege() !void {
    if (process.getCurrentProcess() != null and !capabilities.hasCapability(.CAP_SYS_ADMIN)) {
        return error.PermissionDenied;
    }
}

// ============================================================================
// TPM Constants
// ============================================================================

pub const TPM_VERSION = enum(u8) {
    TPM_1_2 = 1,
    TPM_2_0 = 2,
};

pub const PCR_COUNT = 24; // TPM 2.0 has 24 PCRs

// ============================================================================
// Platform Configuration Registers (PCRs)
// ============================================================================

pub const PcrBank = enum(u8) {
    SHA1 = 0,
    SHA256 = 1,
    SHA384 = 2,
    SHA512 = 3,
};

pub const Pcr = struct {
    /// PCR index (0-23)
    index: u8,
    /// Current value (hash)
    value: [64]u8, // Max 512 bits
    /// Value length
    value_len: usize,
    /// Extend count
    extend_count: atomic.AtomicU64,
    /// Lock for extensions
    lock: sync.Spinlock,

    pub fn init(index: u8, hash_size: usize) Pcr {
        return .{
            .index = index,
            .value = @as([64]u8, @splat(0)),
            .value_len = hash_size,
            .extend_count = atomic.AtomicU64.init(0),
            .lock = sync.Spinlock.init(),
        };
    }

    /// Snapshot of a PCR value copied safely under lock
    pub const ValueCopy = struct {
        bytes: [64]u8,
        len: usize,

        pub fn slice(self: *const ValueCopy) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    /// Extend PCR: PCR_new = Hash(PCR_old || Hash(data)) covering full bank hash width
    pub fn extend(self: *Pcr, data: []const u8) void {
        self.lock.acquire();
        defer self.lock.release();

        switch (self.value_len) {
            20 => {
                var data_digest: [20]u8 = undefined;
                std.crypto.hash.Sha1.hash(data, &data_digest, .{});
                var hasher = std.crypto.hash.Sha1.init(.{});
                hasher.update(self.value[0..20]);
                hasher.update(&data_digest);
                var out: [20]u8 = undefined;
                hasher.final(&out);
                @memcpy(self.value[0..20], &out);
            },
            48 => {
                var data_digest: [48]u8 = undefined;
                std.crypto.hash.sha2.Sha384.hash(data, &data_digest, .{});
                var hasher = std.crypto.hash.sha2.Sha384.init(.{});
                hasher.update(self.value[0..48]);
                hasher.update(&data_digest);
                var out: [48]u8 = undefined;
                hasher.final(&out);
                @memcpy(self.value[0..48], &out);
            },
            64 => {
                var data_digest: [64]u8 = undefined;
                std.crypto.hash.sha2.Sha512.hash(data, &data_digest, .{});
                var hasher = std.crypto.hash.sha2.Sha512.init(.{});
                hasher.update(self.value[0..64]);
                hasher.update(&data_digest);
                var out: [64]u8 = undefined;
                hasher.final(&out);
                @memcpy(self.value[0..64], &out);
            },
            else => {
                var data_digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(data, &data_digest, .{});
                var hasher = std.crypto.hash.sha2.Sha256.init(.{});
                hasher.update(self.value[0..@min(self.value_len, self.value.len)]);
                hasher.update(&data_digest);
                var out: [32]u8 = undefined;
                hasher.final(&out);
                const copy_len = @min(self.value_len, out.len);
                @memcpy(self.value[0..copy_len], out[0..copy_len]);
            },
        }

        _ = self.extend_count.fetchAdd(1, .Release);
    }

    /// Reset PCR (only allowed for resettable indices 16-23 by CAP_SYS_ADMIN)
    pub fn reset(self: *Pcr) !void {
        try requireTpmPrivilege();

        // Only certain PCRs can be reset (16-23 in TPM 2.0)
        if (self.index < 16) {
            return error.PcrNotResettable;
        }

        self.lock.acquire();
        defer self.lock.release();

        for (self.value[0..self.value_len]) |*byte| {
            byte.* = 0;
        }

        audit.logSecurityViolation("PCR reset");
    }

    /// Return a lock-protected value copy of this PCR (no aliasing data race)
    pub fn copyValue(self: *Pcr) ValueCopy {
        self.lock.acquire();
        defer self.lock.release();

        var copy = ValueCopy{
            .bytes = @as([64]u8, @splat(0)),
            .len = self.value_len,
        };
        @memcpy(copy.bytes[0..self.value_len], self.value[0..self.value_len]);
        return copy;
    }

    /// Get current value (caller must hold self.lock)
    pub fn getValue(self: *const Pcr) []const u8 {
        return self.value[0..self.value_len];
    }
};

// ============================================================================
// TPM Device
// ============================================================================

pub const TpmDevice = struct {
    /// TPM version
    version: TPM_VERSION,
    /// PCRs (24 for TPM 2.0)
    pcrs: [PCR_COUNT]Pcr,
    /// Random number generator available
    has_rng: bool,
    /// Endorsement Key (EK) present
    has_ek: bool,
    /// Storage Root Key (SRK) present
    has_srk: bool,
    /// Device lock
    lock: sync.RwLock,
    /// Initialized flag
    initialized: atomic.AtomicBool,

    pub fn init(version: TPM_VERSION) TpmDevice {
        var device: TpmDevice = undefined;
        device.version = version;
        device.has_rng = false; // Detected during init
        device.has_ek = false;
        device.has_srk = false;
        device.lock = sync.RwLock.init();
        device.initialized = atomic.AtomicBool.init(false);

        // Initialize PCRs
        const hash_size = switch (version) {
            .TPM_1_2 => 20, // SHA-1
            .TPM_2_0 => 32, // SHA-256
        };

        for (&device.pcrs, 0..) |*pcr, i| {
            pcr.* = Pcr.init(@intCast(i), hash_size);
        }

        return device;
    }

    /// Initialize TPM device
    pub fn initDevice(self: *TpmDevice) !void {
        if (!capabilities.hasCapability(.CAP_SYS_ADMIN)) {
            return error.PermissionDenied;
        }

        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        if (self.initialized.load(.Acquire)) {
            return error.AlreadyInitialized;
        }

        // Simulate TPM detection (production would communicate with real TPM)
        self.has_rng = true;
        self.has_ek = true;
        self.has_srk = true;

        self.initialized.store(true, .Release);

        audit.logSecurityViolation("TPM initialized");
    }

    /// Read PCR safely by returning a lock-protected value copy (no unlocked aliasing slice)
    pub fn readPcr(self: *TpmDevice, index: u8) !Pcr.ValueCopy {
        if (!self.initialized.load(.Acquire)) {
            return error.NotInitialized;
        }

        if (index >= PCR_COUNT) {
            return error.InvalidPcrIndex;
        }

        self.lock.acquireRead();
        defer self.lock.releaseRead();

        return self.pcrs[index].copyValue();
    }

    /// Extend PCR (requires CAP_SYS_ADMIN when called from a user process)
    pub fn extendPcr(self: *TpmDevice, index: u8, data: []const u8) !void {
        try requireTpmPrivilege();

        if (!self.initialized.load(.Acquire)) {
            return error.NotInitialized;
        }

        if (index >= PCR_COUNT) {
            return error.InvalidPcrIndex;
        }

        self.lock.acquireRead();
        defer self.lock.releaseRead();

        self.pcrs[index].extend(data);

        var buf: [128]u8 = undefined;
        const msg = Basics.fmt.bufPrint(&buf, "PCR[{}] extended", .{index}) catch "pcr_extend";
        audit.logSecurityViolation(msg);
    }

    /// Get random bytes from TPM RNG
    pub fn getRandomBytes(self: *TpmDevice, output: []u8) !void {
        if (!self.initialized.load(.Acquire)) {
            return error.NotInitialized;
        }

        if (!self.has_rng) {
            return error.NoTpmRng;
        }

        // Simulate TPM RNG (production would use real TPM)
        for (output) |*byte| {
            byte.* = @truncate(random.getRandom());
        }
    }

    /// Get TPM quote (attestation)
    pub fn getQuote(self: *TpmDevice, nonce: []const u8, pcr_selection: []const u8) !Quote {
        if (!self.initialized.load(.Acquire)) {
            return error.NotInitialized;
        }

        self.lock.acquireRead();
        defer self.lock.releaseRead();

        var quote = Quote.init();

        // Copy nonce
        const nonce_len = @min(nonce.len, 32);
        @memcpy(quote.nonce[0..nonce_len], nonce[0..nonce_len]);
        quote.nonce_len = nonce_len;

        // Copy selected PCRs under per-PCR lock
        for (pcr_selection) |pcr_idx| {
            if (pcr_idx < PCR_COUNT and quote.pcr_count < 24) {
                const pcr_copy = self.pcrs[pcr_idx].copyValue();
                const pcr_value = pcr_copy.slice();
                @memcpy(quote.pcr_values[quote.pcr_count][0..pcr_value.len], pcr_value);
                quote.pcr_indices[quote.pcr_count] = pcr_idx;
                quote.pcr_count += 1;
            }
        }

        // Generate signature (simplified - real TPM would sign with AIK)
        quote.generateSignature();

        return quote;
    }
};

// ============================================================================
// TPM Quote (Attestation)
// ============================================================================

pub const Quote = struct {
    /// Nonce provided by challenger
    nonce: [32]u8,
    /// Nonce length
    nonce_len: usize,
    /// PCR indices included
    pcr_indices: [24]u8,
    /// PCR values
    pcr_values: [24][64]u8,
    /// PCR count
    pcr_count: usize,
    /// Signature over nonce + PCRs
    signature: [256]u8,
    /// Signature length
    signature_len: usize,
    /// Timestamp
    timestamp: u64,

    pub fn init() Quote {
        return .{
            .nonce = @as([32]u8, @splat(0)),
            .nonce_len = 0,
            .pcr_indices = @as([24]u8, @splat(0)),
            .pcr_values = @as([24][64]u8, @splat(@as([64]u8, @splat(0)))),
            .pcr_count = 0,
            .signature = @as([256]u8, @splat(0)),
            .signature_len = 0,
            .timestamp = @import("timer.zig").getNanoseconds(),
        };
    }

    fn computeQuoteDigest(self: *const Quote) [32]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("home-tpm-quote-v1");
        const nlen = @min(self.nonce_len, self.nonce.len);
        hasher.update(self.nonce[0..nlen]);
        const count = @min(self.pcr_count, 24);
        var count_le: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_le, @intCast(count), .little);
        hasher.update(&count_le);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            hasher.update(&.{self.pcr_indices[i]});
            hasher.update(&self.pcr_values[i]);
        }
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        return digest;
    }

    fn generateSignature(self: *Quote) void {
        const Ed25519 = std.crypto.sign.Ed25519;
        const aik = getTpmAikKeyPair();
        const digest = self.computeQuoteDigest();
        const sig = aik.sign(&digest, null) catch {
            self.signature_len = 0;
            return;
        };
        const sig_bytes = sig.toBytes();
        @memcpy(self.signature[0..sig_bytes.len], &sig_bytes);
        self.signature_len = Ed25519.Signature.encoded_length;
    }

    /// Verify quote signature cryptographically against TPM AIK public key
    pub fn verify(self: *const Quote) bool {
        const Ed25519 = std.crypto.sign.Ed25519;
        if (self.signature_len != Ed25519.Signature.encoded_length) return false;
        const aik = getTpmAikKeyPair();
        const digest = self.computeQuoteDigest();
        const sig_bytes: [Ed25519.Signature.encoded_length]u8 = self.signature[0..Ed25519.Signature.encoded_length].*;
        const sig = Ed25519.Signature.fromBytes(sig_bytes);
        sig.verify(&digest, aik.public_key) catch return false;
        return true;
    }
};

// Internal TPM-held AIK and SRK (synchronized initialization via sync.Once)
var tpm_keys_once = sync.Once.init();
var tpm_aik_keypair: std.crypto.sign.Ed25519.KeyPair = undefined;
var tpm_srk: [32]u8 = @splat(0);

fn initTpmInternalKeys() void {
    var seed: [32]u8 = undefined;
    random.getRandomBytes(&seed);
    tpm_aik_keypair = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed) catch unreachable;
    std.crypto.secureZero(u8, &seed);
    random.getRandomBytes(&tpm_srk);
}

fn getTpmAikKeyPair() std.crypto.sign.Ed25519.KeyPair {
    tpm_keys_once.call(initTpmInternalKeys, .{});
    return tpm_aik_keypair;
}

fn getTpmSrk() [32]u8 {
    tpm_keys_once.call(initTpmInternalKeys, .{});
    return tpm_srk;
}

// ============================================================================
// Sealed Storage
// ============================================================================

pub const SealedData = struct {
    /// PCR selection (which PCRs must match to unseal)
    pcr_selection: [24]u8,
    /// PCR count
    pcr_count: usize,
    /// Expected PCR values
    expected_pcr_values: [24][64]u8,
    /// AES-256-GCM nonce
    nonce: [12]u8,
    /// AES-256-GCM authentication tag
    auth_tag: [16]u8,
    /// AEAD-encrypted data
    encrypted_data: [1024]u8,
    /// Data length
    data_len: usize,

    pub fn init() SealedData {
        return .{
            .pcr_selection = @as([24]u8, @splat(0)),
            .pcr_count = 0,
            .expected_pcr_values = @as([24][64]u8, @splat(@as([64]u8, @splat(0)))),
            .nonce = @as([12]u8, @splat(0)),
            .auth_tag = @as([16]u8, @splat(0)),
            .encrypted_data = @as([1024]u8, @splat(0)),
            .data_len = 0,
        };
    }
};

pub const TpmSealing = struct {
    device: *TpmDevice,

    pub fn init(device: *TpmDevice) TpmSealing {
        return .{ .device = device };
    }

    fn computeSealAad(pcr_selection: *const [24]u8, pcr_values: *const [24][64]u8, pcr_count: usize) [32]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("home-tpm-seal-aad-v1");
        var count_le: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_le, @intCast(pcr_count), .little);
        hasher.update(&count_le);
        var i: usize = 0;
        while (i < pcr_count) : (i += 1) {
            hasher.update(&.{pcr_selection[i]});
            hasher.update(&pcr_values[i]);
        }
        var aad: [32]u8 = undefined;
        hasher.final(&aad);
        return aad;
    }

    /// Seal data to PCRs using AES-256-GCM under internal TPM SRK with PCR state bound as AAD
    pub fn seal(self: *TpmSealing, data: []const u8, pcr_indices: []const u8) !SealedData {
        if (data.len > 1024) {
            return error.DataTooLarge;
        }
        if (pcr_indices.len == 0 or pcr_indices.len > 24) {
            return error.InvalidPcrSelection;
        }

        var sealed = SealedData.init();

        // Snapshot current PCR values once (zero TOCTOU)
        for (pcr_indices) |pcr_idx| {
            if (pcr_idx >= PCR_COUNT) return error.InvalidPcrIndex;
            const pcr_copy = try self.device.readPcr(pcr_idx);
            const pcr_value = pcr_copy.slice();
            @memcpy(sealed.expected_pcr_values[sealed.pcr_count][0..pcr_value.len], pcr_value);
            sealed.pcr_selection[sealed.pcr_count] = pcr_idx;
            sealed.pcr_count += 1;
        }

        sealed.data_len = data.len;
        const aad = computeSealAad(&sealed.pcr_selection, &sealed.expected_pcr_values, sealed.pcr_count);
        random.getRandomBytes(&sealed.nonce);
        var srk = getTpmSrk();
        defer std.crypto.secureZero(u8, &srk);

        std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(
            sealed.encrypted_data[0..data.len],
            &sealed.auth_tag,
            data,
            &aad,
            sealed.nonce,
            srk,
        );

        return sealed;
    }

    /// Unseal data (only if authorized, live PCRs match, and AEAD tag/AAD verifies)
    pub fn unseal(self: *TpmSealing, sealed: *const SealedData, output: []u8) !void {
        try requireTpmPrivilege();

        if (sealed.data_len > sealed.encrypted_data.len) {
            return error.InvalidSealedData;
        }
        if (sealed.pcr_count == 0 or sealed.pcr_count > 24) {
            return error.InvalidPcrSelection;
        }
        if (output.len < sealed.data_len) {
            return error.OutputTooSmall;
        }

        // Single-read live PCRs into a local snapshot and verify against expected values
        var live_values: [24][64]u8 = @splat(@as([64]u8, @splat(0)));
        var i: usize = 0;
        while (i < sealed.pcr_count) : (i += 1) {
            const pcr_idx = sealed.pcr_selection[i];
            if (pcr_idx >= PCR_COUNT) return error.InvalidPcrIndex;
            const current_copy = try self.device.readPcr(pcr_idx);
            const current_pcr = current_copy.slice();
            @memcpy(live_values[i][0..current_pcr.len], current_pcr);

            if (!Basics.mem.eql(u8, current_pcr, sealed.expected_pcr_values[i][0..current_pcr.len])) {
                audit.logSecurityViolation("TPM unseal failed - PCR mismatch");
                return error.PcrMismatch;
            }
        }

        // Recompute AAD from live PCR snapshot and authenticate + decrypt with AES-256-GCM
        const live_aad = computeSealAad(&sealed.pcr_selection, &live_values, sealed.pcr_count);
        var srk = getTpmSrk();
        defer std.crypto.secureZero(u8, &srk);
        std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(
            output[0..sealed.data_len],
            sealed.encrypted_data[0..sealed.data_len],
            sealed.auth_tag,
            &live_aad,
            sealed.nonce,
            srk,
        ) catch {
            std.crypto.secureZero(u8, output[0..sealed.data_len]);
            audit.logSecurityViolation("TPM unseal failed - AEAD authentication failed");
            return error.AuthenticationFailed;
        };

        audit.logSecurityViolation("TPM unseal successful");
    }
};

// ============================================================================
// Global TPM
// ============================================================================

var global_tpm: TpmDevice = undefined;
var tpm_initialized = false;

pub fn init() !void {
    if (tpm_initialized) return;

    global_tpm = TpmDevice.init(.TPM_2_0);
    try global_tpm.initDevice();

    tpm_initialized = true;
}

pub fn getTpm() *TpmDevice {
    return &global_tpm;
}

// ============================================================================
// Tests
// ============================================================================

test "pcr extend" {
    var pcr = Pcr.init(0, 32);

    pcr.extend("test data");

    try Basics.testing.expect(pcr.extend_count.load(.Acquire) == 1);

    // Value should be non-zero after extend
    var has_nonzero = false;
    for (pcr.getValue()) |byte| {
        if (byte != 0) {
            has_nonzero = true;
            break;
        }
    }

    try Basics.testing.expect(has_nonzero);
}

test "tpm device initialization" {
    var tpm = TpmDevice.init(.TPM_2_0);

    try tpm.initDevice();

    try Basics.testing.expect(tpm.initialized.load(.Acquire));
    try Basics.testing.expect(tpm.has_rng);
}

test "tpm extend pcr" {
    var tpm = TpmDevice.init(.TPM_2_0);
    try tpm.initDevice();

    try tpm.extendPcr(0, "test_measurement");

    const pcr_value = try tpm.readPcr(0);
    try Basics.testing.expect(pcr_value.slice().len == 32);
}

test "tpm random bytes" {
    var tpm = TpmDevice.init(.TPM_2_0);
    try tpm.initDevice();

    var random_bytes: [32]u8 = undefined;
    try tpm.getRandomBytes(&random_bytes);

    // Should have some non-zero bytes
    var has_nonzero = false;
    for (random_bytes) |byte| {
        if (byte != 0) {
            has_nonzero = true;
            break;
        }
    }

    try Basics.testing.expect(has_nonzero);
}

test "tpm quote" {
    var tpm = TpmDevice.init(.TPM_2_0);
    try tpm.initDevice();

    try tpm.extendPcr(0, "measurement1");
    try tpm.extendPcr(1, "measurement2");

    const nonce = "challenge_nonce";
    const pcr_selection = [_]u8{ 0, 1 };

    const quote = try tpm.getQuote(nonce, &pcr_selection);

    try Basics.testing.expect(quote.pcr_count == 2);
    try Basics.testing.expect(quote.verify());
}

test "tpm sealing" {
    var tpm = TpmDevice.init(.TPM_2_0);
    try tpm.initDevice();

    try tpm.extendPcr(7, "boot_measurement");

    var sealing = TpmSealing.init(&tpm);

    const secret_data = "secret_key_12345";
    const pcr_indices = [_]u8{7};

    const sealed = try sealing.seal(secret_data, &pcr_indices);

    var unsealed: [32]u8 = undefined;
    try sealing.unseal(&sealed, &unsealed);

    try Basics.testing.expect(Basics.mem.eql(u8, unsealed[0..secret_data.len], secret_data));
}

test "tpm unseal fails with changed pcr" {
    var tpm = TpmDevice.init(.TPM_2_0);
    try tpm.initDevice();

    try tpm.extendPcr(7, "boot_measurement");

    var sealing = TpmSealing.init(&tpm);

    const secret_data = "secret";
    const pcr_indices = [_]u8{7};

    const sealed = try sealing.seal(secret_data, &pcr_indices);

    // Change PCR after sealing
    try tpm.extendPcr(7, "tampered");

    var unsealed: [32]u8 = undefined;
    const result = sealing.unseal(&sealed, &unsealed);

    try Basics.testing.expect(result == error.PcrMismatch);
}
