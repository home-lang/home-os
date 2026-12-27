// TPM Attestation - Remote attestation and quotes

const std = @import("std");
const pcr = @import("pcr.zig");
const compat = @import("compat.zig");

const Ed25519 = std.crypto.sign.Ed25519;

var aik_mutex: std.Io.Mutex = .init;
var aik_seed: [32]u8 = @splat(0);
var aik_initialized: bool = false;

fn getAikKeyPair() !Ed25519.KeyPair {
    const io = compat.io();
    var seed_copy: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed_copy);

    aik_mutex.lockUncancelable(io);
    defer aik_mutex.unlock(io);

    if (!aik_initialized) {
        try compat.randomSecure(&aik_seed);
        aik_initialized = true;
    }
    seed_copy = aik_seed;
    return try Ed25519.KeyPair.generateDeterministic(seed_copy);
}

/// Export the TPM Attestation Identity Key (AIK) Ed25519 public key
pub fn getAikPublicKey() ![Ed25519.PublicKey.encoded_length]u8 {
    var kp = try getAikKeyPair();
    defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
    return kp.public_key.toBytes();
}

fn computeQuoteDigest(nonce: *const [32]u8, timestamp: i64, pcr_values: []const pcr.PcrValue) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(nonce);
    var ts_buf: [8]u8 = undefined;
    std.mem.writeInt(i64, &ts_buf, timestamp, .big);
    hasher.update(&ts_buf);
    var count_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &count_buf, @intCast(pcr_values.len), .big);
    hasher.update(&count_buf);
    for (pcr_values) |pcr_val| {
        hasher.update(&[_]u8{pcr_val.index});
        const val = pcr_val.getValue();
        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(val.len), .big);
        hasher.update(&len_buf);
        hasher.update(val);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn hasDuplicateOrInvalidPcrs(pcr_values: []const pcr.PcrValue) bool {
    var seen: [24]bool = @splat(false);
    for (pcr_values) |pcr_val| {
        if (pcr_val.index >= 24) return true;
        if (seen[pcr_val.index]) return true;
        seen[pcr_val.index] = true;
    }
    return false;
}

/// TPM Quote - signed statement of PCR values
pub const Quote = struct {
    /// Nonce from challenger (prevents replay)
    nonce: [32]u8,
    /// PCR selection
    pcr_selection: pcr.PcrSelection,
    /// PCR values at quote time
    pcr_values: std.ArrayList(pcr.PcrValue),
    /// Quote signature (signed by AIK)
    signature: []u8,
    /// Timestamp
    timestamp: i64,
    /// Allocator
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Quote {
        return .{
            .nonce = @splat(0),
            .pcr_selection = pcr.PcrSelection.init(),
            .pcr_values = std.ArrayList(pcr.PcrValue).empty,
            .signature = &[_]u8{},
            .timestamp = compat.timestamp(),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Quote) void {
        self.pcr_values.deinit(self.allocator);
        if (self.signature.len > 0) {
            self.allocator.free(self.signature);
        }
    }

    /// Verify quote Ed25519 signature against AIK public key
    pub fn verify(self: *const Quote, public_key: []const u8) !bool {
        if (public_key.len != Ed25519.PublicKey.encoded_length) {
            return false;
        }
        if (self.signature.len != Ed25519.Signature.encoded_length) {
            return false;
        }

        if (hasDuplicateOrInvalidPcrs(self.pcr_values.items)) {
            return false;
        }

        const pk = Ed25519.PublicKey.fromBytes(public_key[0..Ed25519.PublicKey.encoded_length].*) catch return false;
        const sig = Ed25519.Signature.fromBytes(self.signature[0..Ed25519.Signature.encoded_length].*);
        const digest = computeQuoteDigest(&self.nonce, self.timestamp, self.pcr_values.items);
        sig.verify(&digest, pk) catch return false;
        return true;
    }

    pub fn format(
        self: Quote,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print("Quote(timestamp={d}, pcrs={d}, signature_len={d})\n", .{
            self.timestamp,
            self.pcr_values.items.len,
            self.signature.len,
        });

        for (self.pcr_values.items) |pcr_val| {
            try writer.print("  {f}\n", .{pcr_val});
        }
    }
};

/// Generate TPM quote
pub fn generateQuote(
    allocator: std.mem.Allocator,
    nonce: []const u8,
    pcr_indices: []const pcr.PcrIndex,
) !Quote {
    var quote = Quote.init(allocator);
    errdefer quote.deinit();

    // Copy nonce
    const nonce_len = @min(nonce.len, 32);
    @memcpy(quote.nonce[0..nonce_len], nonce[0..nonce_len]);

    // Read current PCR values (reject duplicate indices)
    for (pcr_indices) |index| {
        if (quote.pcr_selection.isSelected(index)) {
            return error.DuplicatePcrIndex;
        }
        const pcr_value = try pcr.readPcr(allocator, index);
        try quote.pcr_values.append(allocator, pcr_value);
        try quote.pcr_selection.select(index);
    }

    // Sign canonical quote digest (including timestamp) with TPM AIK (Ed25519)
    var kp = try getAikKeyPair();
    defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
    const digest = computeQuoteDigest(&quote.nonce, quote.timestamp, quote.pcr_values.items);
    const sig = try kp.sign(&digest, null);
    const sig_bytes = sig.toBytes();

    quote.signature = try allocator.alloc(u8, sig_bytes.len);
    @memcpy(quote.signature, &sig_bytes);

    return quote;
}

/// Attestation challenge-response
pub const AttestationChallenge = struct {
    nonce: [32]u8,
    pcr_selection: pcr.PcrSelection,
    timestamp: i64,

    pub fn init() !AttestationChallenge {
        var challenge: AttestationChallenge = undefined;
        try compat.randomSecure(&challenge.nonce);
        challenge.pcr_selection = pcr.PcrSelection.init();
        challenge.timestamp = compat.timestamp();
        return challenge;
    }

    pub fn withPcrs(self: *AttestationChallenge, indices: []const pcr.PcrIndex) !void {
        for (indices) |index| {
            try self.pcr_selection.select(index);
        }
    }
};

/// Verify attestation quote matches challenge
pub fn verifyAttestation(
    allocator: std.mem.Allocator,
    challenge: *const AttestationChallenge,
    quote: *const Quote,
    public_key: []const u8,
) !bool {

    // Verify nonce matches in constant time
    if (!std.crypto.timing_safe.eql([32]u8, challenge.nonce, quote.nonce)) {
        return false;
    }

    // Reject duplicate or out-of-range PCR indices
    if (hasDuplicateOrInvalidPcrs(quote.pcr_values.items)) {
        return false;
    }

    // Verify timestamp (quote should be recent; guard against i64 overflow)
    const now = compat.timestamp();
    const age = std.math.sub(i64, now, quote.timestamp) catch return false;
    if (age < 0 or age > 300) { // 5 minute window
        return false;
    }

    // Verify signature
    if (!try quote.verify(public_key)) {
        return false;
    }

    // Verify all requested PCRs are present
    const requested_indices = try challenge.pcr_selection.getSelectedIndices(allocator);
    defer allocator.free(requested_indices);

    for (requested_indices) |index| {
        var found = false;
        for (quote.pcr_values.items) |pcr_val| {
            if (pcr_val.index == index) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }

    return true;
}

/// Expected PCR values for attestation
pub const ExpectedPcrs = struct {
    values: std.AutoHashMap(pcr.PcrIndex, pcr.PcrValue),

    pub fn init(allocator: std.mem.Allocator) ExpectedPcrs {
        return .{
            .values = std.AutoHashMap(pcr.PcrIndex, pcr.PcrValue).init(allocator),
        };
    }

    pub fn deinit(self: *ExpectedPcrs) void {
        self.values.deinit();
    }

    pub fn expect(self: *ExpectedPcrs, pcr_value: pcr.PcrValue) !void {
        try self.values.put(pcr_value.index, pcr_value);
    }

    /// Verify quote contains every expected PCR and all values match
    pub fn verify(self: *const ExpectedPcrs, quote: *const Quote) !bool {
        var iter = self.values.iterator();
        while (iter.next()) |entry| {
            const expected_idx = entry.key_ptr.*;
            const expected_val = entry.value_ptr.getValue();

            var matched = false;
            for (quote.pcr_values.items) |pcr_val| {
                if (pcr_val.index == expected_idx) {
                    const actual_val = pcr_val.getValue();
                    if (actual_val.len != expected_val.len) return false;
                    if (!std.mem.eql(u8, expected_val, actual_val)) return false;
                    matched = true;
                    break;
                }
            }
            if (!matched) return false;
        }
        return true;
    }
};

test "generate quote" {
    const testing = std.testing;

    const nonce = "challenge_nonce_12345";
    const indices = [_]pcr.PcrIndex{ 0, 7, 8 };

    var quote = try generateQuote(testing.allocator, nonce, &indices);
    defer quote.deinit();

    try testing.expectEqual(@as(usize, 3), quote.pcr_values.items.len);
    try testing.expect(quote.signature.len > 0);
}

test "attestation challenge-response" {
    const testing = std.testing;

    // Create challenge
    var challenge = try AttestationChallenge.init();
    try challenge.withPcrs(&[_]pcr.PcrIndex{ 0, 7 });

    // Generate quote
    const indices = try challenge.pcr_selection.getSelectedIndices(testing.allocator);
    defer testing.allocator.free(indices);

    var quote = try generateQuote(testing.allocator, &challenge.nonce, indices);
    defer quote.deinit();

    // Verify attestation with real AIK public key
    const public_key = try getAikPublicKey();
    const valid = try verifyAttestation(testing.allocator, &challenge, &quote, &public_key);
    try testing.expect(valid);

    // Wrong key must fail
    const bad_key: [32]u8 = @splat(0xAA);
    try testing.expect(!try verifyAttestation(testing.allocator, &challenge, &quote, &bad_key));
}

test "expected pcrs" {
    const testing = std.testing;

    var expected = ExpectedPcrs.init(testing.allocator);
    defer expected.deinit();

    const pcr_val = try pcr.readPcr(testing.allocator, 0);
    try expected.expect(pcr_val);

    var quote = try generateQuote(testing.allocator, "nonce", &[_]pcr.PcrIndex{0});
    defer quote.deinit();

    const matches = try expected.verify(&quote);
    try testing.expect(matches);
}
