// Home OS Kernel - Secure Syslog
// Authenticated and integrity-protected logging

const Basics = @import("basics");
const std = @import("std");
const sync = @import("sync.zig");
const atomic = @import("atomic.zig");
const audit = @import("audit.zig");
const random = @import("random.zig");

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const LogEntry = struct {
    /// Log level
    level: u8,
    /// Message
    message: [256]u8,
    /// Message length
    msg_len: usize,
    /// Timestamp
    timestamp: u64,
    /// Sequence number (detect missing logs)
    sequence: u64,
    /// Previous entry HMAC (hash chain for truncation/reorder detection)
    prev_hmac: [32]u8,
    /// Keyed HMAC-SHA256 for integrity
    hmac: [32]u8,

    pub fn init(level: u8, message: []const u8, sequence: u64, key: *const [32]u8, prev_hmac: [32]u8) !LogEntry {
        if (message.len > 255) {
            return error.MessageTooLong;
        }

        var entry: LogEntry = undefined;
        entry.level = level;
        entry.message = @as([256]u8, @splat(0));
        entry.msg_len = message.len;
        entry.timestamp = @import("timer.zig").getNanoseconds();
        entry.sequence = sequence;
        entry.prev_hmac = prev_hmac;
        entry.hmac = @as([32]u8, @splat(0));

        @memcpy(entry.message[0..message.len], message);

        entry.hmac = entry.computeHmac(key);

        return entry;
    }

    fn computeHmac(self: *const LogEntry, key: *const [32]u8) [32]u8 {
        var mac = HmacSha256.init(key);
        mac.update(&self.prev_hmac);
        mac.update(&[_]u8{self.level});

        var u64_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &u64_buf, self.timestamp, .little);
        mac.update(&u64_buf);
        std.mem.writeInt(u64, &u64_buf, self.sequence, .little);
        mac.update(&u64_buf);
        std.mem.writeInt(u64, &u64_buf, @intCast(self.msg_len), .little);
        mac.update(&u64_buf);

        const safe_len = @min(self.msg_len, self.message.len);
        mac.update(self.message[0..safe_len]);

        var out: [32]u8 = undefined;
        mac.final(&out);
        return out;
    }

    pub fn verify(self: *const LogEntry, key: *const [32]u8) bool {
        if (self.msg_len > self.message.len) return false;
        const computed = self.computeHmac(key);
        return std.crypto.timing_safe.eql([32]u8, self.hmac, computed);
    }
};

pub const SecureLog = struct {
    /// Log entries (ring buffer)
    entries: [1024]?LogEntry,
    /// Total entries written (head position before wrap)
    count: u64,
    /// Sequence number
    sequence: atomic.AtomicU64,
    /// Per-log CSPRNG HMAC key
    hmac_key: [32]u8,
    /// Last entry HMAC for hash chaining
    last_hmac: [32]u8,
    /// Lock
    lock: sync.Spinlock,

    pub fn init() SecureLog {
        var key: [32]u8 = @splat(0);
        random.getRandomBytes(&key);
        return .{
            .entries = @as([1024]?LogEntry, @splat(null)),
            .count = 0,
            .sequence = atomic.AtomicU64.init(0),
            .hmac_key = key,
            .last_hmac = @splat(0),
            .lock = sync.Spinlock.init(),
        };
    }

    pub fn log(self: *SecureLog, level: u8, message: []const u8) !void {
        self.lock.acquire();
        defer self.lock.release();

        // Construct and validate LogEntry BEFORE advancing sequence so validation errors
        // (e.g. MessageTooLong) never leave a permanent sequence gap breaking verifyIntegrity().
        const seq = self.sequence.load(.Acquire);
        const entry = try LogEntry.init(level, message, seq, &self.hmac_key, self.last_hmac);

        self.sequence.store(seq + 1, .Release);
        const idx: usize = @intCast(self.count % 1024);
        self.entries[idx] = entry;
        self.last_hmac = entry.hmac;
        self.count += 1;
    }

    pub fn verifyIntegrity(self: *SecureLog) bool {
        self.lock.acquire();
        defer self.lock.release();

        if (self.count == 0) return true;

        const stored: usize = @intCast(@min(self.count, 1024));
        const oldest_idx: usize = if (self.count > 1024) @intCast(self.count % 1024) else 0;
        const expected_first_seq: u64 = self.count - stored;

        var prev_mac: [32]u8 = @splat(0);
        var i: usize = 0;
        while (i < stored) : (i += 1) {
            const idx = (oldest_idx + i) % 1024;
            const entry = self.entries[idx] orelse return false;

            // Verify strictly monotonic sequence number
            if (entry.sequence != expected_first_seq + i) {
                return false;
            }

            // Verify keyed HMAC-SHA256 in constant time
            if (!entry.verify(&self.hmac_key)) {
                return false;
            }

            // Verify unbroken hash chain (for first entry of non-wrapped log, prev_hmac must be all-zero)
            if (i > 0 or self.count <= 1024) {
                if (!std.crypto.timing_safe.eql([32]u8, entry.prev_hmac, prev_mac)) {
                    return false;
                }
            }
            prev_mac = entry.hmac;
        }

        // Tip must match last_hmac
        return std.crypto.timing_safe.eql([32]u8, prev_mac, self.last_hmac);
    }
};

var global_log: SecureLog = undefined;
var log_init_once = sync.Once.init();

fn initGlobalLog() void {
    global_log = SecureLog.init();
}

pub fn init() void {
    log_init_once.call(initGlobalLog, .{});
}

pub fn secureLog(level: u8, message: []const u8) void {
    init();
    global_log.log(level, message) catch {};
}

test "secure log entry" {
    const key: [32]u8 = @splat(0x42);
    const zero_mac: [32]u8 = @splat(0);
    const entry = try LogEntry.init(1, "test message", 0, &key, zero_mac);
    try Basics.testing.expect(entry.verify(&key));
}

test "secure log" {
    var log = SecureLog.init();
    try log.log(1, "message 1");
    try log.log(2, "message 2");

    try Basics.testing.expect(log.verifyIntegrity());
}
