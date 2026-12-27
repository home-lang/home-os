// Home OS Kernel - USB Security
// Device authorization and BadUSB protection

const Basics = @import("basics");
const sync = @import("sync.zig");
const atomic = @import("atomic.zig");
const audit = @import("audit.zig");
const capabilities = @import("capabilities.zig");

pub const UsbDeviceClass = enum(u8) {
    HID = 0x03,        // Human Interface Device
    STORAGE = 0x08,    // Mass Storage
    HUB = 0x09,        // Hub
    VENDOR = 0xFF,     // Vendor Specific
    _,
};

pub const AuthorizationPolicy = enum(u8) {
    ALLOW_ALL = 0,
    ALLOW_KNOWN = 1,
    DENY_ALL = 2,
};

pub const UsbDevice = struct {
    /// Vendor ID
    vendor_id: u16,
    /// Product ID
    product_id: u16,
    /// Device class
    device_class: u8,
    /// Serial number
    serial: [64]u8,
    /// Serial length
    serial_len: usize,
    /// Authorized flag
    authorized: atomic.AtomicBool,
    /// Trusted flag
    trusted: bool,

    pub fn init(vendor_id: u16, product_id: u16, device_class: u8) UsbDevice {
        return .{
            .vendor_id = vendor_id,
            .product_id = product_id,
            .device_class = device_class,
            .serial = @as([64]u8, @splat(0)),
            .serial_len = 0,
            .authorized = atomic.AtomicBool.init(false),
            .trusted = false,
        };
    }

    pub fn setSerial(self: *UsbDevice, serial: []const u8) !void {
        if (serial.len > 63) {
            return error.SerialTooLong;
        }

        @memcpy(self.serial[0..serial.len], serial);
        @memset(self.serial[serial.len..], 0);
        self.serial_len = serial.len;
    }

    pub fn authorize(self: *UsbDevice) void {
        self.authorized.store(true, .Release);
        audit.logSecurityViolation("USB device authorized");
    }

    pub fn deauthorize(self: *UsbDevice) void {
        self.authorized.store(false, .Release);
        audit.logSecurityViolation("USB device deauthorized");
    }

    pub fn isAuthorized(self: *const UsbDevice) bool {
        return self.authorized.load(.Acquire);
    }
};

pub const UsbAuthority = struct {
    /// Authorization policy
    policy: atomic.AtomicU8,
    /// Allowed devices
    allowed_devices: [64]?UsbDevice,
    /// Device count
    device_count: atomic.AtomicU32,
    /// Lock
    lock: sync.RwLock,
    /// Block HID by default (BadUSB protection)
    block_hid: atomic.AtomicBool,

    pub fn init(policy: AuthorizationPolicy) UsbAuthority {
        return .{
            .policy = atomic.AtomicU8.init(@intFromEnum(policy)),
            .allowed_devices = @as([64]?UsbDevice, @splat(null)),
            .device_count = atomic.AtomicU32.init(0),
            .lock = sync.RwLock.init(),
            .block_hid = atomic.AtomicBool.init(false),
        };
    }

    pub fn setPolicy(self: *UsbAuthority, policy: AuthorizationPolicy) !void {
        if (!capabilities.hasCapability(.CAP_SYS_ADMIN)) {
            return error.PermissionDenied;
        }

        self.policy.store(@intFromEnum(policy), .Release);
    }

    pub fn authorizeDevice(self: *UsbAuthority, device: *UsbDevice) !void {
        // Resolve whitelist trust FIRST so trusted HID devices added via addTrustedDevice are not blocked
        const known = self.isKnownDevice(device);
        if (known) {
            device.trusted = true;
        }

        // BadUSB protection: check HID policy BEFORE authorizing to eliminate TOCTOU window
        if (device.device_class == @intFromEnum(UsbDeviceClass.HID)) {
            if (self.block_hid.load(.Acquire) and !device.trusted) {
                device.deauthorize();
                audit.logSecurityViolation("BadUSB: HID device blocked");
                return error.HidBlocked;
            }
        }

        const current_policy: AuthorizationPolicy = @enumFromInt(self.policy.load(.Acquire));

        switch (current_policy) {
            .ALLOW_ALL => device.authorize(),
            .ALLOW_KNOWN => {
                if (known) {
                    device.authorize();
                } else {
                    return error.UnknownDevice;
                }
            },
            .DENY_ALL => return error.DeviceDenied,
        }
    }

    pub fn addTrustedDevice(self: *UsbAuthority, device: UsbDevice) !void {
        if (!capabilities.hasCapability(.CAP_SYS_ADMIN)) {
            return error.PermissionDenied;
        }

        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        const count = self.device_count.load(.Acquire);
        if (count >= 64) {
            return error.TooManyDevices;
        }

        var trusted_dev = device;
        trusted_dev.trusted = true;
        self.allowed_devices[count] = trusted_dev;
        _ = self.device_count.fetchAdd(1, .Release);
    }

    fn isKnownDevice(self: *UsbAuthority, device: *const UsbDevice) bool {
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        for (self.allowed_devices) |maybe_dev| {
            if (maybe_dev) |known| {
                if (known.vendor_id == device.vendor_id and
                    known.product_id == device.product_id and
                    known.device_class == device.device_class and
                    known.serial_len == device.serial_len and
                    Basics.mem.eql(u8, known.serial[0..known.serial_len], device.serial[0..device.serial_len]))
                {
                    return true;
                }
            }
        }

        return false;
    }

    pub fn enableHidProtection(self: *UsbAuthority) !void {
        if (!capabilities.hasCapability(.CAP_SYS_ADMIN)) {
            return error.PermissionDenied;
        }

        self.block_hid.store(true, .Release);
        audit.logSecurityViolation("BadUSB protection enabled");
    }
};

var global_authority: UsbAuthority = undefined;
var usb_init_once = sync.Once.init();
var init_policy = atomic.AtomicU8.init(@intFromEnum(AuthorizationPolicy.ALLOW_KNOWN));

fn initGlobalAuthority() void {
    const pol: AuthorizationPolicy = @enumFromInt(init_policy.load(.Acquire));
    global_authority = UsbAuthority.init(pol);
}

pub fn init(policy: AuthorizationPolicy) void {
    init_policy.store(@intFromEnum(policy), .Release);
    usb_init_once.call(initGlobalAuthority, .{});
}

pub fn getAuthority() *UsbAuthority {
    usb_init_once.call(initGlobalAuthority, .{});
    return &global_authority;
}

test "usb device authorization" {
    var device = UsbDevice.init(0x1234, 0x5678, 0x03);

    try Basics.testing.expect(!device.isAuthorized());

    device.authorize();
    try Basics.testing.expect(device.isAuthorized());
}

test "usb authority policy" {
    var authority = UsbAuthority.init(.ALLOW_ALL);
    var device = UsbDevice.init(0x1234, 0x5678, 0x08);

    try authority.authorizeDevice(&device);
    try Basics.testing.expect(device.isAuthorized());
}

test "usb badusb protection" {
    var authority = UsbAuthority.init(.ALLOW_ALL);
    authority.enableHidProtection() catch |err| {
        if (err == error.PermissionDenied) {
            authority.block_hid.store(true, .Release);
        } else return err;
    };

    var hid_device = UsbDevice.init(0x1234, 0x5678, @intFromEnum(UsbDeviceClass.HID));

    const result = authority.authorizeDevice(&hid_device);
    try Basics.testing.expect(result == error.HidBlocked);
    try Basics.testing.expect(!hid_device.isAuthorized());
}
