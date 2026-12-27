// Log authentication and integrity protection

const std = @import("std");
const syslog = @import("syslog.zig");
const compat = @import("compat.zig");

/// Authentication key for HMAC
pub const AuthKey = struct {
    key_data: [32]u8,
    key_id: [16]u8,
    created_at: i64,

    pub fn generate() !AuthKey {
        var key: AuthKey = undefined;
        try compat.randomSecure(&key.key_data);
        try compat.randomSecure(&key.key_id);
        key.created_at = compat.timestamp();
        return key;
    }

    pub fn deinit(self: *AuthKey) void {
        std.crypto.secureZero(u8, &self.key_data);
    }

    pub fn fromBytes(data: []const u8) !AuthKey {
        if (data.len < 32) return error.InvalidKeyLength;

        var key: AuthKey = undefined;
        @memcpy(&key.key_data, data[0..32]);

        // Derive key_id using a domain-separated HMAC-SHA256 instead of raw unsalted SHA-256(key)
        var mac: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, "home-os:syslog:auth-key-id:v1", &key.key_data);
        @memcpy(&key.key_id, mac[0..16]);
        std.crypto.secureZero(u8, &mac);

        key.created_at = compat.timestamp();

        return key;
    }

    pub fn fromBytesWithId(data: []const u8, key_id: [16]u8) !AuthKey {
        if (data.len < 32) return error.InvalidKeyLength;

        var key: AuthKey = undefined;
        @memcpy(&key.key_data, data[0..32]);
        key.key_id = key_id;
        key.created_at = compat.timestamp();

        return key;
    }
};

/// Authenticated log message (owns a deep copy of message.message)
pub const AuthenticatedLog = struct {
    message: syslog.LogMessage,
    hmac: [32]u8,
    key_id: [16]u8,
    sequence: u64,
    previous_hash: [32]u8 = @splat(0),

    pub fn deinit(self: *AuthenticatedLog) void {
        self.message.deinit();
    }
};

fn computeLogHmac(
    message: *const syslog.LogMessage,
    key: *const AuthKey,
    sequence: u64,
    previous_hash: *const [32]u8,
) [32]u8 {
    var mac = std.crypto.auth.hmac.sha2.HmacSha256.init(&key.key_data);

    // Bind chain predecessor hash
    mac.update(previous_hash);

    // Fixed-size fields (explicit little-endian)
    mac.update(&[_]u8{@intFromEnum(message.facility)});
    mac.update(&[_]u8{@intFromEnum(message.severity)});
    var ts_buf: [8]u8 = undefined;
    std.mem.writeInt(i64, &ts_buf, message.timestamp, .little);
    mac.update(&ts_buf);

    // Length-prefixed variable-length fields prevent boundary ambiguity
    const hostname = message.getHostname();
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(hostname.len), .little);
    mac.update(&len_buf);
    mac.update(hostname);

    const app_name = message.getAppName();
    std.mem.writeInt(u32, &len_buf, @intCast(app_name.len), .little);
    mac.update(&len_buf);
    mac.update(app_name);

    var pid_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &pid_buf, message.process_id, .little);
    mac.update(&pid_buf);

    std.mem.writeInt(u32, &len_buf, @intCast(message.message.len), .little);
    mac.update(&len_buf);
    mac.update(message.message);

    var seq_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &seq_buf, sequence, .little);
    mac.update(&seq_buf);

    var out: [32]u8 = undefined;
    mac.final(&out);
    return out;
}

fn cloneLogMessage(message: *const syslog.LogMessage) !syslog.LogMessage {
    var copy = message.*;
    copy.message = try message.allocator.dupe(u8, message.message);
    return copy;
}

/// Authenticate log message with RFC 2104 HMAC-SHA256
pub fn authenticateLog(
    message: *const syslog.LogMessage,
    key: *const AuthKey,
    sequence: u64,
) !AuthenticatedLog {
    const zero_prev: [32]u8 = @splat(0);
    return authenticateLogChained(message, key, sequence, &zero_prev);
}

fn authenticateLogChained(
    message: *const syslog.LogMessage,
    key: *const AuthKey,
    sequence: u64,
    previous_hash: *const [32]u8,
) !AuthenticatedLog {
    const owned_msg = try cloneLogMessage(message);
    const hmac = computeLogHmac(&owned_msg, key, sequence, previous_hash);

    return .{
        .message = owned_msg,
        .hmac = hmac,
        .key_id = key.key_id,
        .sequence = sequence,
        .previous_hash = previous_hash.*,
    };
}

/// Verify log message authentication in constant time
pub fn verifyLog(
    auth_log: *const AuthenticatedLog,
    key: *const AuthKey,
) !bool {
    // Verify key ID matches
    if (!std.crypto.timing_safe.eql([16]u8, auth_log.key_id, key.key_id)) {
        return error.KeyMismatch;
    }

    const computed_hmac = computeLogHmac(&auth_log.message, key, auth_log.sequence, &auth_log.previous_hash);
    return std.crypto.timing_safe.eql([32]u8, auth_log.hmac, computed_hmac);
}

/// Log chain for detecting tampering and truncation
pub const LogChain = struct {
    previous_hash: [32]u8,
    sequence: u64,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) LogChain {
        return .{
            .previous_hash = @splat(0),
            .sequence = 0,
            .allocator = allocator,
        };
    }

    pub fn addLog(
        self: *LogChain,
        message: *const syslog.LogMessage,
        key: *const AuthKey,
    ) !AuthenticatedLog {
        // Bind self.previous_hash into the entry's HMAC
        const auth_log = try authenticateLogChained(message, key, self.sequence, &self.previous_hash);

        // Advance chain hash (SHA-256 of previous_hash || auth_log.hmac)
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(&self.previous_hash);
        hasher.update(&auth_log.hmac);
        hasher.final(&self.previous_hash);

        self.sequence += 1;

        return auth_log;
    }

    pub fn verifyChain(
        self: *const LogChain,
        logs: []const AuthenticatedLog,
        key: *const AuthKey,
    ) !bool {
        if (logs.len != self.sequence) {
            return false;
        }

        var expected_hash: [32]u8 = @splat(0);
        var expected_seq: u64 = 0;

        for (logs) |*log| {
            // Verify sequence and predecessor chain binding
            if (log.sequence != expected_seq) {
                return false;
            }
            if (!std.crypto.timing_safe.eql([32]u8, log.previous_hash, expected_hash)) {
                return false;
            }

            // Verify HMAC authentication
            if (!try verifyLog(log, key)) {
                return false;
            }

            // Advance expected chain hash
            var hasher = std.crypto.hash.sha2.Sha256.init(.{});
            hasher.update(&expected_hash);
            hasher.update(&log.hmac);
            hasher.final(&expected_hash);

            expected_seq += 1;
        }

        // Verify final head hash and length match the chain state (detects truncation)
        return expected_seq == self.sequence and
            std.crypto.timing_safe.eql([32]u8, expected_hash, self.previous_hash);
    }
};

test "auth key generation" {
    const testing = std.testing;

    const key = try AuthKey.generate();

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

test "log authentication" {
    const testing = std.testing;

    const key = try AuthKey.generate();

    var message = try syslog.LogMessage.init(
        testing.allocator,
        .daemon,
        .info,
        "localhost",
        "test",
        100,
        "Test log",
    );
    defer message.deinit();

    var auth_log = try authenticateLog(&message, &key, 0);
    defer auth_log.deinit();

    // Verify
    const valid = try verifyLog(&auth_log, &key);
    try testing.expect(valid);

    // Tamper with message
    auth_log.message.process_id = 999;

    // Should fail verification
    const tampered = try verifyLog(&auth_log, &key);
    try testing.expect(!tampered);
}

test "log chain" {
    const testing = std.testing;

    var chain = LogChain.init(testing.allocator);
    const key = try AuthKey.generate();

    var msg1 = try syslog.LogMessage.init(
        testing.allocator,
        .user,
        .info,
        "host1",
        "app",
        1,
        "First",
    );
    defer msg1.deinit();

    var msg2 = try syslog.LogMessage.init(
        testing.allocator,
        .user,
        .info,
        "host1",
        "app",
        2,
        "Second",
    );
    defer msg2.deinit();

    var auth1 = try chain.addLog(&msg1, &key);
    defer auth1.deinit();
    var auth2 = try chain.addLog(&msg2, &key);
    defer auth2.deinit();

    try testing.expectEqual(@as(u64, 0), auth1.sequence);
    try testing.expectEqual(@as(u64, 1), auth2.sequence);

    // Verify full chain
    const logs = [_]AuthenticatedLog{ auth1, auth2 };
    const valid = try chain.verifyChain(&logs, &key);
    try testing.expect(valid);

    // Truncated chain must fail verification
    const truncated = [_]AuthenticatedLog{auth1};
    try testing.expect(!try chain.verifyChain(&truncated, &key));
}
