// USB Activity Monitoring
// Tracks device connections, data transfers, and suspicious activity

const std = @import("std");
const compat = @import("compat.zig");
const usb = @import("usb.zig");
const Io = std.Io;

/// USB event type
pub const EventType = enum {
    device_connected,
    device_disconnected,
    device_authorized,
    device_denied,
    data_transfer_started,
    data_transfer_completed,
    suspicious_activity,
    policy_violation,
};

/// USB event
pub const Event = struct {
    event_type: EventType,
    device_id: usb.DeviceID,
    timestamp: i64,
    port_number: u8,
    details: [512]u8,
    details_len: usize,
    bytes_transferred: u64,

    pub fn init(
        event_type: EventType,
        device_id: usb.DeviceID,
        port_number: u8,
        details: []const u8,
    ) Event {
        return initWithIo(compat.io(), event_type, device_id, port_number, details);
    }

    pub fn initWithIo(
        io: Io,
        event_type: EventType,
        device_id: usb.DeviceID,
        port_number: u8,
        details: []const u8,
    ) Event {
        return initAt(compat.nowSeconds(io), event_type, device_id, port_number, details);
    }

    pub fn initAt(
        timestamp: i64,
        event_type: EventType,
        device_id: usb.DeviceID,
        port_number: u8,
        details: []const u8,
    ) Event {
        var event: Event = undefined;
        event.event_type = event_type;
        event.device_id = device_id;
        event.timestamp = timestamp;
        event.port_number = port_number;
        event.bytes_transferred = 0;

        @memset(&event.details, 0);
        const copy_len = @min(details.len, event.details.len);
        @memcpy(event.details[0..copy_len], details[0..copy_len]);
        event.details_len = copy_len;

        return event;
    }

    pub fn getDetails(self: *const Event) []const u8 {
        return self.details[0..self.details_len];
    }
};

/// Transfer statistics
pub const TransferStats = struct {
    io: Io,
    bytes_read: std.atomic.Value(u64),
    bytes_written: std.atomic.Value(u64),
    read_operations: std.atomic.Value(u64),
    write_operations: std.atomic.Value(u64),
    last_activity: std.atomic.Value(i64),

    pub fn init() TransferStats {
        return initWithIo(compat.io());
    }

    pub fn initWithIo(io: Io) TransferStats {
        return .{
            .io = io,
            .bytes_read = std.atomic.Value(u64).init(0),
            .bytes_written = std.atomic.Value(u64).init(0),
            .read_operations = std.atomic.Value(u64).init(0),
            .write_operations = std.atomic.Value(u64).init(0),
            .last_activity = std.atomic.Value(i64).init(0),
        };
    }

    fn saturatingFetchAdd(counter: *std.atomic.Value(u64), delta: u64) void {
        var cur = counter.load(.monotonic);
        while (true) {
            const next = cur +| delta;
            if (counter.cmpxchgWeak(cur, next, .monotonic, .monotonic)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
    }

    pub fn recordRead(self: *TransferStats, bytes: u64) void {
        saturatingFetchAdd(&self.bytes_read, bytes);
        saturatingFetchAdd(&self.read_operations, 1);
        self.last_activity.store(compat.nowSeconds(self.io), .release);
    }

    pub fn recordWrite(self: *TransferStats, bytes: u64) void {
        saturatingFetchAdd(&self.bytes_written, bytes);
        saturatingFetchAdd(&self.write_operations, 1);
        self.last_activity.store(compat.nowSeconds(self.io), .release);
    }

    pub fn getTotalBytes(self: *const TransferStats) u64 {
        return self.bytes_read.load(.monotonic) +| self.bytes_written.load(.monotonic);
    }

    pub fn getTotalOperations(self: *const TransferStats) u64 {
        return self.read_operations.load(.monotonic) +| self.write_operations.load(.monotonic);
    }

    pub fn getReadThroughput(self: *const TransferStats) f64 {
        const ops = self.read_operations.load(.monotonic);
        if (ops == 0) return 0.0;
        const bytes = self.bytes_read.load(.monotonic);
        return @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(ops));
    }
};

/// Device monitoring session
pub const MonitorSession = struct {
    device_id: usb.DeviceID,
    start_time: i64,
    stats: TransferStats,
    suspicious_count: u32,

    pub fn init(device_id: usb.DeviceID) MonitorSession {
        return initWithIo(compat.io(), device_id);
    }

    pub fn initWithIo(io: Io, device_id: usb.DeviceID) MonitorSession {
        return .{
            .device_id = device_id,
            .start_time = compat.nowSeconds(io),
            .stats = TransferStats.initWithIo(io),
            .suspicious_count = 0,
        };
    }

    pub fn recordSuspiciousActivity(self: *MonitorSession) void {
        self.suspicious_count += 1;
    }

    pub fn getDuration(self: *const MonitorSession) i64 {
        return self.getDurationWithIo(self.stats.io);
    }

    pub fn getDurationWithIo(self: *const MonitorSession, io: Io) i64 {
        return self.getDurationAt(compat.nowSeconds(io));
    }

    pub fn getDurationAt(self: *const MonitorSession, current_time: i64) i64 {
        return current_time - self.start_time;
    }

    pub fn isSuspicious(self: *const MonitorSession) bool {
        return self.suspicious_count > 0;
    }
};

/// USB monitor
pub const Monitor = struct {
    pub const DEFAULT_MAX_SESSIONS: usize = 4096;

    events: std.ArrayList(Event),
    sessions: std.AutoHashMap(usb.DeviceID, MonitorSession),
    max_events: usize,
    max_sessions: usize,
    allocator: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex,

    // Thresholds for suspicious activity detection
    max_transfer_rate: u64, // bytes/sec
    max_operations_per_sec: u64,

    pub fn init(allocator: std.mem.Allocator, max_events: usize) Monitor {
        return initWithIo(allocator, compat.io(), max_events);
    }

    pub fn initWithIo(allocator: std.mem.Allocator, io: Io, max_events: usize) Monitor {
        return .{
            .events = std.ArrayList(Event).empty,
            .sessions = std.AutoHashMap(usb.DeviceID, MonitorSession).init(allocator),
            .max_events = max_events,
            .max_sessions = DEFAULT_MAX_SESSIONS,
            .allocator = allocator,
            .io = io,
            .mutex = .init,
            .max_transfer_rate = 100 * 1024 * 1024, // 100 MB/s
            .max_operations_per_sec = 10000,
        };
    }

    pub fn deinit(self: *Monitor) void {
        self.events.deinit(self.allocator);
        self.sessions.deinit();
    }

    fn appendEventLocked(self: *Monitor, event: Event) !void {
        if (self.max_events == 0) return;

        // Rotate oldest event when at capacity so new security alerts are never dropped
        if (self.events.items.len >= self.max_events) {
            _ = self.events.orderedRemove(0);
        }

        try self.events.append(self.allocator, event);
    }

    pub fn logEvent(self: *Monitor, event: Event) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        try self.appendEventLocked(event);
    }

    pub fn startSession(self: *Monitor, device_id: usb.DeviceID) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (!self.sessions.contains(device_id) and self.sessions.count() >= self.max_sessions) {
            return error.TooManySessions;
        }

        const session = MonitorSession.initWithIo(self.io, device_id);
        const gop = try self.sessions.getOrPut(device_id);
        const previous = if (gop.found_existing) gop.value_ptr.* else null;
        gop.value_ptr.* = session;
        errdefer if (previous) |old| {
            gop.value_ptr.* = old;
        } else {
            _ = self.sessions.remove(device_id);
        };

        // Log connection event (rotating history if full)
        const event = Event.initWithIo(
            self.io,
            .device_connected,
            device_id,
            0,
            "Device monitoring session started",
        );

        try self.appendEventLocked(event);
    }

    pub fn endSession(self: *Monitor, device_id: *const usb.DeviceID) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.sessions.remove(device_id.*)) {
            // Session already removed so OOM during event logging cannot leak the session
            const event = Event.initWithIo(
                self.io,
                .device_disconnected,
                device_id.*,
                0,
                "Device monitoring session ended",
            );

            try self.appendEventLocked(event);
        }
    }

    pub fn recordTransfer(
        self: *Monitor,
        device_id: *const usb.DeviceID,
        is_read: bool,
        bytes: u64,
    ) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.sessions.getPtr(device_id.*)) |session| {
            if (is_read) {
                session.stats.recordRead(bytes);
            } else {
                session.stats.recordWrite(bytes);
            }

            // Check for suspicious activity (both operation rate and transfer rate)
            const ops = session.stats.getTotalOperations();
            const total_bytes = session.stats.getTotalBytes();
            const raw_duration = session.getDuration();
            const duration: u64 = if (raw_duration > 0) @intCast(raw_duration) else 1;

            const ops_per_sec = ops / duration;
            if (ops_per_sec > self.max_operations_per_sec) {
                session.recordSuspiciousActivity();

                const event = Event.initWithIo(
                    self.io,
                    .suspicious_activity,
                    device_id.*,
                    0,
                    "High operation rate detected",
                );
                try self.appendEventLocked(event);
            }

            const bytes_per_sec = total_bytes / duration;
            if (bytes_per_sec > self.max_transfer_rate) {
                session.recordSuspiciousActivity();

                const event = Event.initWithIo(
                    self.io,
                    .suspicious_activity,
                    device_id.*,
                    0,
                    "High data transfer rate detected",
                );
                try self.appendEventLocked(event);
            }
        }
    }

    pub fn getEventCount(self: *Monitor) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.events.items.len;
    }

    pub fn getActiveSessionCount(self: *Monitor) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.sessions.count();
    }

    pub fn getSuspiciousDeviceCount(self: *Monitor) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var count: usize = 0;
        var iter = self.sessions.valueIterator();
        while (iter.next()) |session| {
            if (session.isSuspicious()) {
                count += 1;
            }
        }
        return count;
    }
};

test "monitor events" {
    const testing = std.testing;

    var monitor = Monitor.init(testing.allocator, 100);
    defer monitor.deinit();

    const dev = usb.DeviceID.init(0x046D, 0xC52B, "12345", .hid, "Logitech", "Mouse");

    const event = Event.init(.device_connected, dev, 1, "Device plugged in");
    try monitor.logEvent(event);

    try testing.expectEqual(@as(usize, 1), monitor.getEventCount());
}

test "transfer stats" {
    const testing = std.testing;

    var stats = TransferStats.init();

    stats.recordRead(1024);
    stats.recordRead(2048);
    stats.recordWrite(4096);

    try testing.expectEqual(@as(u64, 3072), stats.bytes_read.load(.monotonic));
    try testing.expectEqual(@as(u64, 4096), stats.bytes_written.load(.monotonic));
    try testing.expectEqual(@as(u64, 7168), stats.getTotalBytes());
    try testing.expectEqual(@as(u64, 3), stats.getTotalOperations());
}

test "monitor session" {
    const testing = std.testing;

    var monitor = Monitor.init(testing.allocator, 100);
    defer monitor.deinit();

    const dev = usb.DeviceID.init(0x046D, 0xC52B, "12345", .hid, "Logitech", "Mouse");

    // Start session
    try monitor.startSession(dev);
    try testing.expectEqual(@as(usize, 1), monitor.getActiveSessionCount());

    // Record transfers
    try monitor.recordTransfer(&dev, true, 1024);
    try monitor.recordTransfer(&dev, false, 2048);

    // End session
    try monitor.endSession(&dev);
    try testing.expectEqual(@as(usize, 0), monitor.getActiveSessionCount());
}

fn populateMonitorForAllocationFailure(allocator: std.mem.Allocator) !void {
    var monitor = Monitor.initWithIo(allocator, std.testing.io, 2);
    defer monitor.deinit();

    const first = usb.DeviceID.init(0x046D, 0xC52B, "first", .hid, "Vendor", "Mouse");
    const second = usb.DeviceID.init(0x05AC, 0x8242, "second", .hid, "Vendor", "Keyboard");
    try monitor.startSession(first);
    try monitor.startSession(second);
    try std.testing.expectEqual(@as(usize, 2), monitor.getActiveSessionCount());
    try std.testing.expectEqual(@as(usize, 2), monitor.getEventCount());
}

test "monitor session updates release every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        populateMonitorForAllocationFailure,
        .{},
    );
}

test "monitor supports explicit timestamps and a zero-sized event history" {
    const testing = std.testing;
    const device = usb.DeviceID.init(0x046D, 0xC52B, "serial", .hid, "Vendor", "Mouse");
    const event = Event.initAt(1234, .device_connected, device, 1, "connected");
    try testing.expectEqual(@as(i64, 1234), event.timestamp);

    var session = MonitorSession.initWithIo(testing.io, device);
    session.start_time = 1000;
    try testing.expectEqual(@as(i64, 250), session.getDurationAt(1250));

    var monitor = Monitor.initWithIo(testing.allocator, testing.io, 0);
    defer monitor.deinit();
    try monitor.logEvent(event);
    try testing.expectEqual(@as(usize, 0), monitor.getEventCount());
}
