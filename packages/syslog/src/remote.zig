// Secure remote logging (TLS)

const std = @import("std");
const syslog = @import("syslog.zig");
const auth = @import("auth.zig");
const compat = @import("compat.zig");

/// Remote syslog server configuration
pub const RemoteConfig = struct {
    host: []const u8,
    port: u16 = 6514, // RFC 5425 (syslog over TLS)
    use_tls: bool = true,
    verify_cert: bool = true,
    timeout_ms: u32 = 5000,
};

/// Remote connection status
pub const ConnectionStatus = enum(u8) {
    disconnected,
    connecting,
    connected,
    error_state,
};

/// Remote syslog client
pub const RemoteClient = struct {
    config: RemoteConfig,
    status: std.atomic.Value(ConnectionStatus),
    auth_key: ?auth.AuthKey,
    auth_mutex: std.Io.Mutex,
    sequence: std.atomic.Value(u64),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, config: RemoteConfig) RemoteClient {
        return .{
            .config = config,
            .status = std.atomic.Value(ConnectionStatus).init(.disconnected),
            .auth_key = null,
            .auth_mutex = .init,
            .sequence = std.atomic.Value(u64).init(0),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *RemoteClient) void {
        const io = compat.io();
        self.auth_mutex.lockUncancelable(io);
        defer self.auth_mutex.unlock(io);

        if (self.auth_key) |*k| {
            std.crypto.secureZero(u8, std.mem.asBytes(k));
            self.auth_key = null;
        }
    }

    pub fn setAuthKey(self: *RemoteClient, key: auth.AuthKey) void {
        const io = compat.io();
        self.auth_mutex.lockUncancelable(io);
        defer self.auth_mutex.unlock(io);

        if (self.auth_key) |*old| {
            std.crypto.secureZero(u8, std.mem.asBytes(old));
        }
        self.auth_key = key;
    }

    pub fn connect(self: *RemoteClient) !void {
        self.status.store(.connecting, .release);

        // In production, would establish TLS connection
        // For now, simulate connection
        try compat.sleepMilliseconds(100);

        self.status.store(.connected, .release);
    }

    pub fn disconnect(self: *RemoteClient) void {
        self.status.store(.disconnected, .release);
    }

    pub fn getStatus(self: *const RemoteClient) ConnectionStatus {
        return self.status.load(.acquire);
    }

    pub fn sendLog(self: *RemoteClient, message: *const syslog.LogMessage) !void {
        if (self.getStatus() != .connected) {
            return error.NotConnected;
        }

        // Format message
        const formatted = try message.formatRFC5424(self.allocator);
        defer self.allocator.free(formatted);

        // Snapshot auth_key under mutex and securely zero stack copy afterwards
        const io = compat.io();
        self.auth_mutex.lockUncancelable(io);
        var key_copy = self.auth_key;
        self.auth_mutex.unlock(io);

        if (key_copy) |*key| {
            defer std.crypto.secureZero(u8, std.mem.asBytes(key));
            const seq = self.sequence.fetchAdd(1, .monotonic);
            var auth_log = try auth.authenticateLog(message, key, seq);
            defer auth_log.deinit();

            // In production, would send authenticated log over TLS
        }
        // In production, would send formatted message over TLS
    }

    pub fn sendBatch(self: *RemoteClient, messages: []const syslog.LogMessage) !void {
        for (messages) |*msg| {
            try self.sendLog(msg);
        }
    }
};

/// Remote server (receiver)
pub const RemoteServer = struct {
    config: RemoteConfig,
    auth_key: ?auth.AuthKey,
    auth_mutex: std.Io.Mutex,
    received_count: std.atomic.Value(u64),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, config: RemoteConfig) RemoteServer {
        return .{
            .config = config,
            .auth_key = null,
            .auth_mutex = .init,
            .received_count = std.atomic.Value(u64).init(0),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *RemoteServer) void {
        const io = compat.io();
        self.auth_mutex.lockUncancelable(io);
        defer self.auth_mutex.unlock(io);

        if (self.auth_key) |*k| {
            std.crypto.secureZero(u8, std.mem.asBytes(k));
            self.auth_key = null;
        }
    }

    pub fn setAuthKey(self: *RemoteServer, key: auth.AuthKey) void {
        const io = compat.io();
        self.auth_mutex.lockUncancelable(io);
        defer self.auth_mutex.unlock(io);

        if (self.auth_key) |*old| {
            std.crypto.secureZero(u8, std.mem.asBytes(old));
        }
        self.auth_key = key;
    }

    pub fn start(self: *RemoteServer) !void {
        // In production, would start TLS server
        _ = self;
    }

    pub fn stop(self: *RemoteServer) void {
        // In production, would stop server
        _ = self;
    }

    pub fn getReceivedCount(self: *const RemoteServer) u64 {
        return self.received_count.load(.acquire);
    }
};

/// Log forwarding with retry
pub const LogForwarder = struct {
    client: RemoteClient,
    retry_queue: std.ArrayList(syslog.LogMessage),
    max_queue_size: usize,
    retry_attempts: u32,
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex,

    pub fn init(allocator: std.mem.Allocator, config: RemoteConfig, max_queue: usize) LogForwarder {
        return .{
            .client = RemoteClient.init(allocator, config),
            .retry_queue = std.ArrayList(syslog.LogMessage).empty,
            .max_queue_size = max_queue,
            .retry_attempts = 3,
            .allocator = allocator,
            .mutex = .init,
        };
    }

    pub fn deinit(self: *LogForwarder) void {
        const io = compat.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        for (self.retry_queue.items) |*msg| {
            msg.deinit();
        }
        self.retry_queue.deinit(self.allocator);
        self.client.deinit();
    }

    pub fn forwardLog(self: *LogForwarder, message: *const syslog.LogMessage) !void {
        // Always attempt at least once so retry_attempts == 0 never silently drops logs
        const max_attempts: u32 = @max(@as(u32, 1), self.retry_attempts);
        var attempts: u32 = 0;
        while (attempts < max_attempts) : (attempts += 1) {
            self.client.sendLog(message) catch |err| {
                if (attempts + 1 >= max_attempts) {
                    // Queue for later retry
                    try self.queueMessage(message);
                    return err;
                }
                // Overflow-safe u64 backoff delay
                const delay_ms: u64 = @as(u64, 100) * @as(u64, attempts + 1);
                try compat.sleepMilliseconds(@intCast(@min(delay_ms, 30_000)));
                continue;
            };
            return;
        }
    }

    fn queueMessage(self: *LogForwarder, message: *const syslog.LogMessage) !void {
        const io = compat.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.max_queue_size == 0) {
            return error.QueueFull;
        }

        if (self.retry_queue.items.len >= self.max_queue_size) {
            // Drop oldest message
            var oldest = self.retry_queue.orderedRemove(0);
            oldest.deinit();
        }

        // Duplicate message for queue with errdefer cleanup on append OOM
        var msg_copy = try syslog.LogMessage.init(
            self.allocator,
            message.facility,
            message.severity,
            message.getHostname(),
            message.getAppName(),
            message.process_id,
            message.message,
        );
        errdefer msg_copy.deinit();

        try self.retry_queue.append(self.allocator, msg_copy);
    }

    pub fn retryQueued(self: *LogForwarder) !usize {
        const io = compat.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        var sent: usize = 0;
        var i: usize = 0;

        while (i < self.retry_queue.items.len) {
            const msg = &self.retry_queue.items[i];

            self.client.sendLog(msg) catch {
                // Keep in queue
                i += 1;
                continue;
            };

            // Successfully sent
            var removed = self.retry_queue.orderedRemove(i);
            removed.deinit();
            sent += 1;
        }

        return sent;
    }

    pub fn getQueueSize(self: *LogForwarder) usize {
        const io = compat.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        return self.retry_queue.items.len;
    }
};

test "remote client connection" {
    const testing = std.testing;

    var client = RemoteClient.init(testing.allocator, .{
        .host = "log.example.com",
        .port = 6514,
    });

    try testing.expectEqual(ConnectionStatus.disconnected, client.getStatus());

    try client.connect();
    try testing.expectEqual(ConnectionStatus.connected, client.getStatus());

    client.disconnect();
    try testing.expectEqual(ConnectionStatus.disconnected, client.getStatus());
}

test "log forwarding" {
    const testing = std.testing;

    var forwarder = LogForwarder.init(testing.allocator, .{
        .host = "log.example.com",
    }, 100);
    defer forwarder.deinit();

    try forwarder.client.connect();

    var msg = try syslog.LogMessage.init(
        testing.allocator,
        .user,
        .info,
        "localhost",
        "test",
        1,
        "Test message",
    );
    defer msg.deinit();

    // Should succeed when connected
    try forwarder.forwardLog(&msg);
}
