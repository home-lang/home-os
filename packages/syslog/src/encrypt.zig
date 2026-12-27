// Log encryption for sensitive data

const std = @import("std");
const syslog = @import("syslog.zig");
const compat = @import("compat.zig");

/// Encryption key
pub const EncryptionKey = struct {
    key_data: [32]u8,
    nonce_counter: std.atomic.Value(u64),

    pub fn generate() !EncryptionKey {
        var key: EncryptionKey = undefined;
        try compat.randomSecure(&key.key_data);
        key.nonce_counter = std.atomic.Value(u64).init(0);
        return key;
    }

    pub fn deinit(self: *EncryptionKey) void {
        std.crypto.secureZero(u8, &self.key_data);
    }

    fn nextNonce(self: *EncryptionKey) ![12]u8 {
        const counter = self.nonce_counter.fetchAdd(1, .monotonic);
        var nonce: [12]u8 = undefined;
        try compat.randomSecure(nonce[0..4]); // Random prefix
        std.mem.writeInt(u64, nonce[4..12], counter, .little);
        return nonce;
    }
};

/// Encrypted log message
pub const EncryptedLog = struct {
    facility: syslog.Facility,
    severity: syslog.Severity,
    timestamp: i64,
    hostname: [256]u8,
    hostname_len: usize,
    app_name: [48]u8,
    app_name_len: usize,
    process_id: u32,
    encrypted_message: []u8,
    nonce: [12]u8,
    tag: [16]u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *EncryptedLog) void {
        self.allocator.free(self.encrypted_message);
    }

    pub fn getHostname(self: *const EncryptedLog) []const u8 {
        return self.hostname[0..@min(self.hostname_len, self.hostname.len)];
    }

    pub fn getAppName(self: *const EncryptedLog) []const u8 {
        return self.app_name[0..@min(self.app_name_len, self.app_name.len)];
    }
};

fn buildLogAad(
    buf: *[512]u8,
    facility: syslog.Facility,
    severity: syslog.Severity,
    timestamp: i64,
    hostname: []const u8,
    app_name: []const u8,
    process_id: u32,
) ![]const u8 {
    var ad_writer = std.Io.Writer.fixed(buf);
    try ad_writer.writeByte(@intFromEnum(facility));
    try ad_writer.writeByte(@intFromEnum(severity));
    try ad_writer.writeInt(i64, timestamp, .little);
    try ad_writer.writeInt(u16, @intCast(hostname.len), .little);
    try ad_writer.writeAll(hostname);
    try ad_writer.writeInt(u16, @intCast(app_name.len), .little);
    try ad_writer.writeAll(app_name);
    try ad_writer.writeInt(u32, process_id, .little);
    return ad_writer.buffered();
}

/// Encrypt log message
pub fn encryptLog(
    allocator: std.mem.Allocator,
    message: *const syslog.LogMessage,
    key: *EncryptionKey,
) !EncryptedLog {
    const nonce = try key.nextNonce();

    // Encrypt message content
    const encrypted = try allocator.alloc(u8, message.message.len);
    errdefer allocator.free(encrypted);

    var tag: [16]u8 = undefined;

    // Build length-prefixed associated data to prevent hostname/app_name boundary ambiguity
    var ad_buf: [512]u8 = undefined;
    const ad = try buildLogAad(
        &ad_buf,
        message.facility,
        message.severity,
        message.timestamp,
        message.getHostname(),
        message.getAppName(),
        message.process_id,
    );

    // Encrypt with ChaCha20-Poly1305
    std.crypto.aead.chacha_poly.ChaCha20Poly1305.encrypt(
        encrypted,
        &tag,
        message.message,
        ad,
        nonce,
        key.key_data,
    );

    var encrypted_log: EncryptedLog = undefined;
    encrypted_log.facility = message.facility;
    encrypted_log.severity = message.severity;
    encrypted_log.timestamp = message.timestamp;
    encrypted_log.hostname = message.hostname;
    encrypted_log.hostname_len = message.hostname_len;
    encrypted_log.app_name = message.app_name;
    encrypted_log.app_name_len = message.app_name_len;
    encrypted_log.process_id = message.process_id;
    encrypted_log.encrypted_message = encrypted;
    encrypted_log.nonce = nonce;
    encrypted_log.tag = tag;
    encrypted_log.allocator = allocator;

    return encrypted_log;
}

/// Decrypt log message
pub fn decryptLog(
    allocator: std.mem.Allocator,
    encrypted: *const EncryptedLog,
    key: *const EncryptionKey,
) !syslog.LogMessage {
    // Reject out-of-bounds metadata lengths BEFORE AEAD verification so raw lengths match AAD
    if (encrypted.hostname_len > encrypted.hostname.len or
        encrypted.app_name_len > encrypted.app_name.len)
    {
        return error.InvalidMetadata;
    }

    // Rebuild length-prefixed associated data over validated raw lengths
    var ad_buf: [512]u8 = undefined;
    const ad = try buildLogAad(
        &ad_buf,
        encrypted.facility,
        encrypted.severity,
        encrypted.timestamp,
        encrypted.hostname[0..encrypted.hostname_len],
        encrypted.app_name[0..encrypted.app_name_len],
        encrypted.process_id,
    );

    // Decrypt message (zeroize buffer on error so partial plaintext never leaks to heap)
    const decrypted = try allocator.alloc(u8, encrypted.encrypted_message.len);
    errdefer {
        std.crypto.secureZero(u8, decrypted);
        allocator.free(decrypted);
    }

    try std.crypto.aead.chacha_poly.ChaCha20Poly1305.decrypt(
        decrypted,
        encrypted.encrypted_message,
        encrypted.tag,
        ad,
        encrypted.nonce,
        key.key_data,
    );

    var message: syslog.LogMessage = undefined;
    message.facility = encrypted.facility;
    message.severity = encrypted.severity;
    message.timestamp = encrypted.timestamp;
    message.hostname = encrypted.hostname;
    message.hostname_len = encrypted.hostname_len;
    message.app_name = encrypted.app_name;
    message.app_name_len = encrypted.app_name_len;
    message.process_id = encrypted.process_id;
    message.message = decrypted;
    message.allocator = allocator;

    return message;
}

fn isSecretDelimiter(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or
        ch == '&' or ch == ';' or ch == ',' or ch == '"' or ch == '\'' or ch == 0;
}

/// Redact sensitive data from log message (case-insensitive, full value up to delimiter)
pub fn redactSensitive(allocator: std.mem.Allocator, message: []const u8) ![]u8 {
    const redacted = try allocator.dupe(u8, message);

    const prefixes = [_][]const u8{
        "password=",
        "passwd=",
        "token=",
        "api_key=",
        "apikey=",
        "secret=",
        "bearer ",
        "key=",
    };

    // Redact common sensitive patterns
    var i: usize = 0;
    while (i < redacted.len) : (i += 1) {
        var matched_len: usize = 0;
        for (prefixes) |prefix| {
            if (i + prefix.len <= redacted.len and std.ascii.eqlIgnoreCase(redacted[i..][0..prefix.len], prefix)) {
                matched_len = prefix.len;
                break;
            }
        }
        if (matched_len > 0) {
            var val_end = i + matched_len;
            while (val_end < redacted.len and !isSecretDelimiter(redacted[val_end])) : (val_end += 1) {}
            @memset(redacted[i + matched_len .. val_end], '*');
            i = if (val_end > 0) val_end - 1 else i;
            continue;
        }

        // Redact credit card patterns (16 consecutive digits)
        if (i + 16 <= redacted.len) {
            var is_cc = true;
            for (redacted[i..][0..16]) |byte| {
                if (byte < '0' or byte > '9') {
                    is_cc = false;
                    break;
                }
            }
            if (is_cc) {
                @memset(redacted[i..][0..16], '*');
            }
        }
    }

    return redacted;
}

fn containsIgnoreCaseAscii(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) {
            return true;
        }
    }
    return false;
}

/// Check if log should be encrypted based on content (zero-allocation, never fails open on OOM)
pub fn shouldEncrypt(message: *const syslog.LogMessage) bool {
    // Encrypt auth and authpriv facilities
    if (message.facility == .auth or message.facility == .authpriv) {
        return true;
    }

    // Encrypt critical and higher severity
    if (@intFromEnum(message.severity) <= @intFromEnum(syslog.Severity.critical)) {
        return true;
    }

    // Check for sensitive keywords without heap allocation
    const sensitive_keywords = [_][]const u8{
        "password",
        "token",
        "secret",
        "key",
        "credential",
        "auth",
    };

    for (sensitive_keywords) |keyword| {
        if (containsIgnoreCaseAscii(message.message, keyword)) {
            return true;
        }
    }

    return false;
}

test "encrypt and decrypt log" {
    const testing = std.testing;

    var key = try EncryptionKey.generate();

    var message = try syslog.LogMessage.init(
        testing.allocator,
        .authpriv,
        .info,
        "localhost",
        "sshd",
        1234,
        "User login: password=secret123",
    );
    defer message.deinit();

    // Encrypt
    var encrypted = try encryptLog(testing.allocator, &message, &key);
    defer encrypted.deinit();

    // Verify encrypted message differs
    try testing.expect(!std.mem.eql(u8, encrypted.encrypted_message, message.message));

    // Decrypt
    var decrypted = try decryptLog(testing.allocator, &encrypted, &key);
    defer decrypted.deinit();

    // Verify decrypted matches original
    try testing.expectEqualStrings(message.message, decrypted.message);
}

test "redact sensitive data" {
    const testing = std.testing;

    const message = "Login user=admin password=secret123 token=abc123";
    const redacted = try redactSensitive(testing.allocator, message);
    defer testing.allocator.free(redacted);

    // Should not contain original sensitive values
    try testing.expect(std.mem.indexOf(u8, redacted, "secret123") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "abc123") == null);
}

test "should encrypt detection" {
    const testing = std.testing;

    // Auth facility should encrypt
    var auth_msg = try syslog.LogMessage.init(
        testing.allocator,
        .auth,
        .info,
        "host",
        "app",
        1,
        "Normal message",
    );
    defer auth_msg.deinit();

    try testing.expect(shouldEncrypt(&auth_msg));

    // Message with password keyword should encrypt
    var pwd_msg = try syslog.LogMessage.init(
        testing.allocator,
        .user,
        .info,
        "host",
        "app",
        1,
        "Changed password for user",
    );
    defer pwd_msg.deinit();

    try testing.expect(shouldEncrypt(&pwd_msg));
}
