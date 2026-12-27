// TPM Sealing - Bind data to PCR state

const std = @import("std");
const pcr = @import("pcr.zig");
const compat = @import("compat.zig");

/// Distinguishes persistent/hardware-backed SRK from ephemeral software-emulated sealing
pub const SrkMode = enum {
    software_ephemeral,
    persistent_configured,
};

/// Internal Storage Root Key (SRK) - never exported in SealedData
var srk_mutex: std.Io.Mutex = .init;
var storage_root_key: [32]u8 = @splat(0);
var srk_initialized: bool = false;
var srk_mode: SrkMode = .software_ephemeral;

/// Configure an explicit persistent / hardware-backed SRK so sealed blobs survive restarts
pub fn setPersistentSrk(srk: [32]u8) void {
    const io = compat.io();
    srk_mutex.lockUncancelable(io);
    defer srk_mutex.unlock(io);

    storage_root_key = srk;
    srk_initialized = true;
    srk_mode = .persistent_configured;
}

/// Query whether sealing is backed by a persistent SRK or ephemeral software emulation
pub fn getSrkMode() SrkMode {
    const io = compat.io();
    srk_mutex.lockUncancelable(io);
    defer srk_mutex.unlock(io);
    return srk_mode;
}

fn getStorageRootKey() ![32]u8 {
    const io = compat.io();
    srk_mutex.lockUncancelable(io);
    defer srk_mutex.unlock(io);

    if (!srk_initialized) {
        try compat.randomSecure(&storage_root_key);
        srk_initialized = true;
        srk_mode = .software_ephemeral;
    }
    return storage_root_key;
}

fn constantTimeSliceEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a.len == 32) {
        return std.crypto.timing_safe.eql([32]u8, a[0..32].*, b[0..32].*);
    }
    var diff: u8 = 0;
    for (a, b) |x, y| {
        diff |= x ^ y;
    }
    return diff == 0;
}

/// Sealed data structure
pub const SealedData = struct {
    /// PCR selection that must match to unseal
    pcr_selection: pcr.PcrSelection,
    /// Expected PCR values
    expected_pcrs: std.ArrayList(pcr.PcrValue),
    /// AEAD-encrypted ciphertext (encrypted under SRK)
    data: []u8,
    /// AEAD nonce
    nonce: [12]u8,
    /// AEAD authentication tag
    auth_tag: [16]u8,
    /// Authorization policy digest (bound as AAD, never used as encryption key)
    policy_digest: [32]u8,
    /// True when sealed under an ephemeral software SRK (not hardware-persistent)
    software_emulated: bool = true,
    /// Allocator
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) SealedData {
        return .{
            .pcr_selection = pcr.PcrSelection.init(),
            .expected_pcrs = std.ArrayList(pcr.PcrValue).empty,
            .data = &[_]u8{},
            .nonce = @splat(0),
            .auth_tag = @splat(0),
            .policy_digest = @splat(0),
            .software_emulated = (getSrkMode() == .software_ephemeral),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *SealedData) void {
        self.expected_pcrs.deinit(self.allocator);
        if (self.data.len > 0) {
            self.allocator.free(self.data);
        }
    }

    pub fn addExpectedPcr(self: *SealedData, pcr_value: pcr.PcrValue) !void {
        try self.expected_pcrs.append(self.allocator, pcr_value);
        try self.pcr_selection.select(pcr_value.index);
    }
};

fn computePcrPolicyDigest(
    pcr_selection: pcr.PcrSelection,
    pcrs: []const pcr.PcrValue,
    auth_value: ?[]const u8,
) [32]u8 {
    var digest: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    // Bind PCR selection bitmap and canonical (index, value) pairs so clearing pcr_selection
    // or permuting/dropping PCRs invalidates the policy digest and AEAD AAD.
    hasher.update(&pcr_selection.mask);
    var idx: u8 = 0;
    while (idx < 24) : (idx += 1) {
        if (!pcr_selection.isSelected(idx)) continue;
        for (pcrs) |pcr_val| {
            if (pcr_val.index == idx) {
                hasher.update(&.{pcr_val.index});
                hasher.update(pcr_val.getValue());
                break;
            }
        }
    }
    hasher.final(&digest);

    if (auth_value) |auth| {
        var auth_hasher = std.crypto.hash.sha2.Sha256.init(.{});
        auth_hasher.update(&digest);
        auth_hasher.update(auth);
        auth_hasher.final(&digest);
    }
    return digest;
}

fn sealInternal(
    allocator: std.mem.Allocator,
    data: []const u8,
    pcr_indices: []const pcr.PcrIndex,
    auth_value: ?[]const u8,
) !SealedData {
    if (pcr_indices.len == 0) {
        return error.NoPcrsSelected;
    }

    var sealed = SealedData.init(allocator);
    errdefer sealed.deinit();

    // Read current PCR values (deduplicating selection cleanly)
    for (pcr_indices) |index| {
        if (sealed.pcr_selection.isSelected(index)) continue;
        const pcr_value = try pcr.readPcr(allocator, index);
        try sealed.addExpectedPcr(pcr_value);
    }

    // Compute policy digest bound to pcr_selection + canonical PCR state (and optional auth value)
    sealed.policy_digest = computePcrPolicyDigest(sealed.pcr_selection, sealed.expected_pcrs.items, auth_value);

    // Encrypt with AES-256-GCM under the TPM-held storage root key, binding policy_digest as AAD
    var srk = try getStorageRootKey();
    defer std.crypto.secureZero(u8, &srk);
    try compat.randomSecure(&sealed.nonce);

    sealed.data = try allocator.alloc(u8, data.len);
    std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(
        sealed.data,
        &sealed.auth_tag,
        data,
        &sealed.policy_digest,
        sealed.nonce,
        srk,
    );

    return sealed;
}

/// Seal data to TPM PCRs
pub fn seal(
    allocator: std.mem.Allocator,
    data: []const u8,
    pcr_indices: []const pcr.PcrIndex,
) !SealedData {
    return sealInternal(allocator, data, pcr_indices, null);
}

fn unsealInternal(
    allocator: std.mem.Allocator,
    sealed: *const SealedData,
    auth_value: ?[]const u8,
) ![]u8 {
    // Read selected PCR indices and reject empty or mismatched selection
    const indices = try sealed.pcr_selection.getSelectedIndices(allocator);
    defer allocator.free(indices);

    if (indices.len == 0 or indices.len != sealed.expected_pcrs.items.len) {
        return error.InvalidPcrSelection;
    }

    var current_pcrs = std.ArrayList(pcr.PcrValue).empty;
    defer current_pcrs.deinit(allocator);

    // Read live PCRs and verify every selected PCR matches expected values in constant time
    for (indices) |index| {
        const current = try pcr.readPcr(allocator, index);

        var found = false;
        for (sealed.expected_pcrs.items) |expected| {
            if (expected.index == index) {
                if (!constantTimeSliceEql(current.getValue(), expected.getValue())) {
                    return error.PcrMismatch;
                }
                found = true;
                break;
            }
        }

        if (!found) {
            return error.PcrNotFound;
        }
        try current_pcrs.append(allocator, current);
    }

    // Recompute policy digest directly from CURRENTLY READ PCRs + pcr_selection
    const live_policy = computePcrPolicyDigest(sealed.pcr_selection, current_pcrs.items, auth_value);
    if (!std.crypto.timing_safe.eql([32]u8, live_policy, sealed.policy_digest)) {
        return error.AuthorizationFailed;
    }

    // Decrypt using TPM-held storage key and verify AEAD tag + live policy AAD
    var srk = try getStorageRootKey();
    defer std.crypto.secureZero(u8, &srk);
    const unsealed = try allocator.alloc(u8, sealed.data.len);
    errdefer {
        std.crypto.secureZero(u8, unsealed);
        allocator.free(unsealed);
    }

    std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(
        unsealed,
        sealed.data,
        sealed.auth_tag,
        &live_policy,
        sealed.nonce,
        srk,
    ) catch return error.AuthenticationFailed;

    return unsealed;
}

/// Unseal data (only if PCRs match)
pub fn unseal(
    allocator: std.mem.Allocator,
    sealed: *const SealedData,
) ![]u8 {
    return unsealInternal(allocator, sealed, null);
}

/// Seal data with authorization
pub fn sealWithAuth(
    allocator: std.mem.Allocator,
    data: []const u8,
    pcr_indices: []const pcr.PcrIndex,
    auth_value: []const u8,
) !SealedData {
    return sealInternal(allocator, data, pcr_indices, auth_value);
}

/// Unseal data with authorization
pub fn unsealWithAuth(
    allocator: std.mem.Allocator,
    sealed: *const SealedData,
    auth_value: []const u8,
) ![]u8 {
    return unsealInternal(allocator, sealed, auth_value);
}

test "seal and unseal" {
    const testing = std.testing;

    const secret = "my_secret_data";
    const indices = [_]pcr.PcrIndex{ 7, 8 };

    var sealed = try seal(testing.allocator, secret, &indices);
    defer sealed.deinit();

    const unsealed = try unseal(testing.allocator, &sealed);
    defer testing.allocator.free(unsealed);

    try testing.expectEqualStrings(secret, unsealed);
}

test "seal with authorization" {
    const testing = std.testing;

    const secret = "secret_key";
    const indices = [_]pcr.PcrIndex{7};
    const auth = "password123";

    var sealed = try sealWithAuth(testing.allocator, secret, &indices, auth);
    defer sealed.deinit();

    // Correct auth should work
    const unsealed = try unsealWithAuth(testing.allocator, &sealed, auth);
    defer testing.allocator.free(unsealed);

    try testing.expectEqualStrings(secret, unsealed);

    // Wrong auth should fail
    const wrong_result = unsealWithAuth(testing.allocator, &sealed, "wrong");
    try testing.expectError(error.AuthorizationFailed, wrong_result);
}
