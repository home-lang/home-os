// UEFI Boot Protocol Implementation
// Interfaces with UEFI firmware

const std = @import("std");

/// UEFI Handle (opaque pointer)
pub const Handle = *anyopaque;

/// UEFI error bit (MSB set per UEFI Spec Appendix D)
const err_bit: usize = @as(usize, 1) << (@bitSizeOf(usize) - 1);

/// UEFI Status codes
pub const Status = enum(usize) {
    success = 0,
    load_error = err_bit | 1,
    invalid_parameter = err_bit | 2,
    unsupported = err_bit | 3,
    bad_buffer_size = err_bit | 4,
    buffer_too_small = err_bit | 5,
    not_ready = err_bit | 6,
    device_error = err_bit | 7,
    write_protected = err_bit | 8,
    out_of_resources = err_bit | 9,
    volume_corrupted = err_bit | 10,
    volume_full = err_bit | 11,
    no_media = err_bit | 12,
    media_changed = err_bit | 13,
    not_found = err_bit | 14,
    access_denied = err_bit | 15,
    no_response = err_bit | 16,
    no_mapping = err_bit | 17,
    timeout = err_bit | 18,
    not_started = err_bit | 19,
    already_started = err_bit | 20,
    aborted = err_bit | 21,
    security_violation = err_bit | 26,
    _,
};

/// UEFI GUID
pub const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,

    pub fn eql(self: Guid, other: Guid) bool {
        return self.data1 == other.data1 and
            self.data2 == other.data2 and
            self.data3 == other.data3 and
            std.mem.eql(u8, &self.data4, &other.data4);
    }
};

/// UEFI Memory Type
pub const MemoryType = enum(u32) {
    reserved = 0,
    loader_code = 1,
    loader_data = 2,
    boot_services_code = 3,
    boot_services_data = 4,
    runtime_services_code = 5,
    runtime_services_data = 6,
    conventional = 7,
    unusable = 8,
    acpi_reclaim = 9,
    acpi_nvs = 10,
    memory_mapped_io = 11,
    memory_mapped_io_port_space = 12,
    pal_code = 13,
    persistent = 14,
};

/// UEFI Memory Descriptor
pub const MemoryDescriptor = extern struct {
    type: MemoryType,
    physical_start: u64,
    virtual_start: u64,
    number_of_pages: u64,
    attribute: u64,
};

/// UEFI Boot Services (UEFI v2.10 Section 4.4 ABI-exact table layout)
pub const BootServices = extern struct {
    hdr: TableHeader,

    // Task Priority Services (offsets 0x18, 0x20)
    raise_tpl: *const fn (usize) callconv(std.os.uefi.cc) usize,
    restore_tpl: *const fn (usize) callconv(std.os.uefi.cc) void,

    // Memory Services (offsets 0x28..0x48)
    allocate_pages: *const fn (AllocateType, MemoryType, usize, *u64) callconv(std.os.uefi.cc) Status,
    free_pages: *const fn (u64, usize) callconv(std.os.uefi.cc) Status,
    get_memory_map: *const fn (*usize, *MemoryDescriptor, *usize, *usize, *u32) callconv(std.os.uefi.cc) Status,
    allocate_pool: *const fn (MemoryType, usize, **anyopaque) callconv(std.os.uefi.cc) Status,
    free_pool: *const fn (*anyopaque) callconv(std.os.uefi.cc) Status,

    // Event & Timer Services (6 slots: offsets 0x50..0x78)
    create_event: *const anyopaque,
    set_timer: *const anyopaque,
    wait_for_event: *const anyopaque,
    signal_event: *const anyopaque,
    close_event: *const anyopaque,
    check_event: *const anyopaque,

    // Protocol Handler Services (9 slots: offsets 0x80..0xC0)
    install_protocol_interface: *const anyopaque,
    reinstall_protocol_interface: *const anyopaque,
    uninstall_protocol_interface: *const anyopaque,
    handle_protocol: *const anyopaque,
    _reserved: ?*anyopaque,
    register_protocol_notify: *const anyopaque,
    locate_handle: *const anyopaque,
    locate_device_path: *const anyopaque,
    install_configuration_table: *const anyopaque,

    // Image Services (offsets 0xC8..0xE8)
    load_image: *const fn (bool, Handle, ?*anyopaque, ?*anyopaque, usize, *Handle) callconv(std.os.uefi.cc) Status,
    start_image: *const fn (Handle, ?*usize, ?**u16) callconv(std.os.uefi.cc) Status,
    exit: *const fn (Handle, Status, usize, ?*u16) callconv(std.os.uefi.cc) Status,
    unload_image: *const fn (Handle) callconv(std.os.uefi.cc) Status,
    exit_boot_services: *const fn (Handle, usize) callconv(std.os.uefi.cc) Status,

    pub const AllocateType = enum(u32) {
        any_pages = 0,
        max_address = 1,
        address = 2,
    };
};

/// UEFI Runtime Services (UEFI v2.10 Section 4.5 ABI-exact table layout)
pub const RuntimeServices = extern struct {
    hdr: TableHeader,

    // Time Services (offsets 0x18..0x30)
    get_time: *const fn (*Time, ?*TimeCapabilities) callconv(std.os.uefi.cc) Status,
    set_time: *const fn (*Time) callconv(std.os.uefi.cc) Status,
    get_wakeup_time: *const fn (*bool, *bool, *Time) callconv(std.os.uefi.cc) Status,
    set_wakeup_time: *const fn (bool, ?*Time) callconv(std.os.uefi.cc) Status,

    // Virtual Memory Services (offsets 0x38..0x40)
    set_virtual_address_map: *const fn (usize, usize, u32, *MemoryDescriptor) callconv(std.os.uefi.cc) Status,
    convert_pointer: *const fn (usize, **anyopaque) callconv(std.os.uefi.cc) Status,

    // Variable Services (offsets 0x48..0x58)
    get_variable: *const fn (*u16, *Guid, ?*u32, *usize, ?*anyopaque) callconv(std.os.uefi.cc) Status,
    get_next_variable_name: *const fn (*usize, *u16, *Guid) callconv(std.os.uefi.cc) Status,
    set_variable: *const fn (*u16, *Guid, u32, usize, ?*const anyopaque) callconv(std.os.uefi.cc) Status,

    // Miscellaneous Services (offsets 0x60..0x68)
    get_next_high_monotonic_count: *const fn (*u32) callconv(std.os.uefi.cc) Status,
    reset_system: *const fn (ResetType, Status, usize, ?*anyopaque) callconv(std.os.uefi.cc) noreturn,

    pub const ResetType = enum(u32) {
        cold = 0,
        warm = 1,
        shutdown = 2,
    };
};

/// UEFI Table Header
pub const TableHeader = extern struct {
    signature: u64,
    revision: u32,
    header_size: u32,
    crc32: u32,
    reserved: u32,
};

/// UEFI System Table
pub const SystemTable = extern struct {
    hdr: TableHeader,
    firmware_vendor: [*:0]u16,
    firmware_revision: u32,
    console_in_handle: Handle,
    con_in: *anyopaque,
    console_out_handle: Handle,
    con_out: *SimpleTextOutput,
    standard_error_handle: Handle,
    std_err: *SimpleTextOutput,
    runtime_services: *RuntimeServices,
    boot_services: *BootServices,
    number_of_table_entries: usize,
    configuration_table: [*]ConfigurationTable,
};

/// UEFI Simple Text Output Protocol
pub const SimpleTextOutput = extern struct {
    reset: *const fn (*SimpleTextOutput, bool) callconv(std.os.uefi.cc) Status,
    output_string: *const fn (*SimpleTextOutput, [*:0]const u16) callconv(std.os.uefi.cc) Status,
    test_string: *const fn (*SimpleTextOutput, [*:0]const u16) callconv(std.os.uefi.cc) Status,
    query_mode: *const fn (*SimpleTextOutput, usize, *usize, *usize) callconv(std.os.uefi.cc) Status,
    set_mode: *const fn (*SimpleTextOutput, usize) callconv(std.os.uefi.cc) Status,
    set_attribute: *const fn (*SimpleTextOutput, usize) callconv(std.os.uefi.cc) Status,
    clear_screen: *const fn (*SimpleTextOutput) callconv(std.os.uefi.cc) Status,
    set_cursor_position: *const fn (*SimpleTextOutput, usize, usize) callconv(std.os.uefi.cc) Status,
    enable_cursor: *const fn (*SimpleTextOutput, bool) callconv(std.os.uefi.cc) Status,
    mode: *SimpleTextOutputMode,
};

/// Simple Text Output Mode
pub const SimpleTextOutputMode = extern struct {
    max_mode: i32,
    mode: i32,
    attribute: i32,
    cursor_column: i32,
    cursor_row: i32,
    cursor_visible: bool,
};

/// UEFI Time
pub const Time = extern struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    pad1: u8,
    nanosecond: u32,
    timezone: i16,
    daylight: u8,
    pad2: u8,
};

/// Time Capabilities
pub const TimeCapabilities = extern struct {
    resolution: u32,
    accuracy: u32,
    sets_to_zero: bool,
};

/// Configuration Table
pub const ConfigurationTable = extern struct {
    vendor_guid: Guid,
    vendor_table: *anyopaque,
};

/// UEFI helper functions
pub const UEFIHelper = struct {
    /// Convert UTF-8 (including ASCII and box-drawing/arrow glyphs) to NUL-terminated UTF-16LE
    pub fn asciiToUTF16(allocator: std.mem.Allocator, utf8: []const u8) ![]u16 {
        const z = try std.unicode.utf8ToUtf16LeAllocZ(allocator, utf8);
        defer allocator.free(z);

        const out = try allocator.alloc(u16, z.len + 1);
        @memcpy(out[0..z.len], z);
        out[z.len] = 0;
        return out;
    }

    /// Print UTF-8 string to UEFI console (properly encoded as UTF-16LE)
    pub fn print(con_out: *SimpleTextOutput, str: []const u8, allocator: std.mem.Allocator) !void {
        const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(allocator, str);
        defer allocator.free(utf16);

        _ = con_out.output_string(con_out, utf16.ptr);
    }

    /// Clear screen
    pub fn clearScreen(con_out: *SimpleTextOutput) void {
        _ = con_out.clear_screen(con_out);
    }
};

test "GUID equality" {
    const testing = std.testing;

    const guid1 = Guid{
        .data1 = 0x12345678,
        .data2 = 0x9ABC,
        .data3 = 0xDEF0,
        .data4 = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 },
    };

    const guid2 = Guid{
        .data1 = 0x12345678,
        .data2 = 0x9ABC,
        .data3 = 0xDEF0,
        .data4 = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 },
    };

    const guid3 = Guid{
        .data1 = 0x12345679,
        .data2 = 0x9ABC,
        .data3 = 0xDEF0,
        .data4 = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 },
    };

    try testing.expect(guid1.eql(guid2));
    try testing.expect(!guid1.eql(guid3));
}

test "ASCII to UTF-16 conversion" {
    const testing = std.testing;

    const ascii = "Hello, UEFI!";
    const utf16 = try UEFIHelper.asciiToUTF16(testing.allocator, ascii);
    defer testing.allocator.free(utf16);

    try testing.expectEqual(@as(usize, ascii.len + 1), utf16.len);
    try testing.expectEqual(@as(u16, 0), utf16[utf16.len - 1]);
    try testing.expectEqual(@as(u16, 'H'), utf16[0]);
}
