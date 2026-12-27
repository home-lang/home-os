// Home OS Kernel - Information Leakage Prevention
// Prevents kernel addresses and sensitive data from leaking to userspace

const std = @import("std");
const Basics = @import("basics");
const random = @import("random.zig");
const capabilities = @import("capabilities.zig");
const sync = @import("sync.zig");

// ============================================================================
// Pointer Obfuscation (One-way keyed SipHash-2-4, matching Linux %p)
// ============================================================================

var pointer_key: [16]u8 = @as([16]u8, @splat(0));
var cookie_once = sync.Once.init();

fn initPointerCookieOnce() void {
    random.getRandomBytes(&pointer_key);
}

/// Initialize pointer obfuscation 128-bit SipHash key (SMP-safe via Once)
pub fn initPointerCookie() void {
    cookie_once.call(initPointerCookieOnce, .{});
}

/// Obfuscate a kernel pointer using keyed SipHash-2-4 so ptr=0 never leaks the key
pub fn obfuscatePointer(ptr: usize) usize {
    initPointerCookie();

    var input: [8]u8 = undefined;
    std.mem.writeInt(u64, &input, @as(u64, ptr), .little);
    const hash = std.crypto.auth.siphash.SipHash64(2, 4).create(&input, &pointer_key);
    return @truncate(hash);
}

// ============================================================================
// Address Sanitization for Error Messages
// ============================================================================

/// Sanitize kernel address in error message
pub fn sanitizeAddress(addr: usize) []const u8 {
    _ = addr;
    // Replace actual address with placeholder
    return "<kernel>";
}

/// Format error message without exposing kernel addresses
pub fn formatSafeError(comptime fmt: []const u8, args: anytype) []const u8 {
    // In production, this would parse fmt and replace %p with obfuscated pointers
    _ = fmt;
    _ = args;
    return "Error occurred (details hidden for security)";
}

// ============================================================================
// /proc Information Filtering
// ============================================================================

pub const ProcFilter = struct {
    /// Hide kernel addresses in /proc/kallsyms
    hide_kallsyms: bool = true,
    /// Hide kernel modules in /proc/modules
    hide_modules: bool = false,
    /// Restrict /proc/[pid]/maps to process owner
    restrict_maps: bool = true,
    /// Hide command line args
    hide_cmdline: bool = false,
    /// Hide environment variables
    hide_environ: bool = true,

    pub fn init() ProcFilter {
        return .{};
    }

    /// Check if current user can see kallsyms
    pub fn canSeeKallsyms(self: *const ProcFilter) bool {
        if (!self.hide_kallsyms) return true;

        // Only root can see kernel symbols
        return capabilities.hasCapability(.CAP_SYSLOG);
    }

    /// Check if current user can see process maps (checks euid == 0 or CAP_SYS_PTRACE)
    pub fn canSeeMaps(self: *const ProcFilter, target_uid: u32) bool {
        if (!self.restrict_maps) return true;

        const process = @import("process.zig");
        const current = process.getCurrentProcess() orelse return false;

        // Owner can always see their own maps
        if (current.euid == target_uid) return true;

        // Effective root or CAP_SYS_PTRACE can see all maps
        if (current.euid == 0 or capabilities.hasCapability(.CAP_SYS_PTRACE)) return true;

        return false;
    }
};

var global_proc_filter = ProcFilter.init();
var proc_filter_lock = sync.RwLock.init();

pub fn setProcFilter(filter: ProcFilter) !void {
    if (!capabilities.hasCapability(.CAP_SYS_ADMIN)) {
        return error.PermissionDenied;
    }
    proc_filter_lock.acquireWrite();
    defer proc_filter_lock.releaseWrite();
    global_proc_filter = filter;
}

pub fn getProcFilter() ProcFilter {
    proc_filter_lock.acquireRead();
    defer proc_filter_lock.releaseRead();
    return global_proc_filter;
}

// ============================================================================
// Kernel Log Filtering
// ============================================================================

pub const LogLevel = enum(u8) {
    EMERG = 0,   // System is unusable
    ALERT = 1,   // Action must be taken immediately
    CRIT = 2,    // Critical conditions
    ERR = 3,     // Error conditions
    WARNING = 4, // Warning conditions
    NOTICE = 5,  // Normal but significant
    INFO = 6,    // Informational
    DEBUG = 7,   // Debug-level messages
};

fn isHexDigit(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn isKernelHexPtrAt(msg: []const u8, pos: usize) ?usize {
    if (pos + 6 > msg.len) return null;
    if (msg[pos] != '0' or (msg[pos + 1] != 'x' and msg[pos + 1] != 'X')) return null;
    // Match canonical high-half kernel pointers starting with 0xffff (case-insensitive)
    var j: usize = pos + 2;
    while (j < pos + 6) : (j += 1) {
        if (msg[j] != 'f' and msg[j] != 'F') return null;
    }
    while (j < msg.len and isHexDigit(msg[j])) : (j += 1) {}
    return j;
}

/// Sanitize kernel log message into caller-provided buffer, replacing `0xffff...` pointers with `<kernel>`
pub fn filterLogMessageInto(msg: []const u8, level: LogLevel, out: []u8) []const u8 {
    _ = level;
    if (canReadKernelLog()) {
        const n = @min(msg.len, out.len);
        @memcpy(out[0..n], msg[0..n]);
        return out[0..n];
    }

    const placeholder = "<kernel>";
    var i: usize = 0;
    var o: usize = 0;
    while (i < msg.len and o < out.len) {
        if (isKernelHexPtrAt(msg, i)) |end_idx| {
            const copy_len = @min(placeholder.len, out.len - o);
            @memcpy(out[o .. o + copy_len], placeholder[0..copy_len]);
            o += copy_len;
            i = end_idx;
        } else {
            out[o] = msg[i];
            o += 1;
            i += 1;
        }
    }
    return out[0..o];
}

/// Filter kernel log message to prevent leaking kernel addresses when kptr restriction is active
pub fn filterLogMessage(msg: []const u8, level: LogLevel) []const u8 {
    _ = level;
    if (canReadKernelLog()) return msg;

    var i: usize = 0;
    while (i < msg.len) : (i += 1) {
        if (isKernelHexPtrAt(msg, i) != null) {
            return "<kernel log sanitized>";
        }
    }
    return msg;
}

/// Check if user can read kernel logs
pub fn canReadKernelLog() bool {
    return capabilities.hasCapability(.CAP_SYSLOG);
}

// ============================================================================
// Stack Trace Sanitization
// ============================================================================

pub const StackFrame = struct {
    ip: usize,              // Instruction pointer
    function_name: [64]u8,  // Function name
    function_len: usize,

    pub fn init(ip: usize, name: []const u8) StackFrame {
        var frame = StackFrame{
            .ip = ip,
            .function_name = @splat(0),
            .function_len = 0,
        };

        const len = @min(name.len, 63);
        @memcpy(frame.function_name[0..len], name[0..len]);
        frame.function_len = len;

        return frame;
    }

    /// Get sanitized instruction pointer formatted into caller-owned buffer
    pub fn getSanitizedIp(self: *const StackFrame, out: []u8) []const u8 {
        if (canReadKernelLog()) {
            // Privileged user can see actual addresses
            return Basics.fmt.bufPrint(out, "0x{x}", .{self.ip}) catch "<kernel>";
        } else {
            // Unprivileged user sees obfuscated address
            return Basics.fmt.bufPrint(out, "<kernel>", .{}) catch "<kernel>";
        }
    }

    /// Get function name (if allowed)
    pub fn getFunctionName(self: *const StackFrame) []const u8 {
        if (canReadKernelLog()) {
            return self.function_name[0..self.function_len];
        } else {
            return "<hidden>";
        }
    }
};

// ============================================================================
// Memory Zeroing for Freed Objects
// ============================================================================

/// Securely zero memory before freeing
pub fn secureZero(ptr: [*]u8, len: usize) void {
    // Use volatile write to prevent compiler optimization
    var i: usize = 0;
    while (i < len) : (i += 1) {
        @as(*volatile u8, @ptrCast(&ptr[i])).* = 0;
    }
}

/// Zero sensitive structure before freeing
pub fn zeroSensitiveData(comptime T: type, ptr: *T) void {
    const bytes: [*]u8 = @ptrCast(ptr);
    secureZero(bytes, @sizeOf(T));
}

// ============================================================================
// Timing Attack Mitigation
// ============================================================================

/// Constant-time comparison to prevent timing attacks
pub fn constantTimeEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;

    var diff: u8 = 0;
    for (a, b) |byte_a, byte_b| {
        diff |= byte_a ^ byte_b;
    }

    return diff == 0;
}

/// Constant-time string comparison
pub fn constantTimeStringEqual(a: []const u8, b: []const u8) bool {
    return constantTimeEqual(a, b);
}

// ============================================================================
// KASLR Cookie Management
// ============================================================================

const atomic = @import("atomic.zig");
var kaslr_offset = atomic.AtomicUsize.init(0);
var kaslr_initialized = atomic.AtomicBool.init(false);

/// Initialize KASLR offset (called once at boot, SMP-safe)
pub fn initKaslrOffset(offset: usize) void {
    if (kaslr_initialized.compareExchange(false, true, .AcqRel, .Acquire) != null) {
        return;
    }
    kaslr_offset.store(offset, .Release);
}

/// Get KASLR offset (privileged only)
pub fn getKaslrOffset() !usize {
    if (!canReadKernelLog()) {
        return error.PermissionDenied;
    }

    return kaslr_offset.load(.Acquire);
}

/// Convert kernel address to obfuscated form for export
pub fn exportKernelAddress(addr: usize) usize {
    if (canReadKernelLog()) {
        return addr; // Privileged user gets real address
    } else {
        return obfuscatePointer(addr);
    }
}

// ============================================================================
// Uninitialized Memory Detection
// ============================================================================

const POISON_BYTE: u8 = 0xAA;

/// Poison freed memory to detect use-after-free
pub fn poisonMemory(ptr: [*]u8, len: usize) void {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        ptr[i] = POISON_BYTE;
    }
}

/// Check if memory contains poison pattern
pub fn isMemoryPoisoned(ptr: [*]const u8, len: usize) bool {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (ptr[i] != POISON_BYTE) return false;
    }
    return true;
}

// ============================================================================
// Tests
// ============================================================================

test "pointer obfuscation" {
    initPointerCookie();

    const orig_ptr: usize = 0x12345678;
    const obfuscated = obfuscatePointer(orig_ptr);

    // Obfuscated should be deterministic for the same input and different from raw address
    try Basics.testing.expect(obfuscated != orig_ptr);
    try Basics.testing.expect(obfuscated == obfuscatePointer(orig_ptr));
    try Basics.testing.expect(obfuscatePointer(0) != obfuscated);
}

test "secure zero" {
    var data = [_]u8{1, 2, 3, 4, 5};

    secureZero(&data, 5);

    for (data) |byte| {
        try Basics.testing.expect(byte == 0);
    }
}

test "constant time comparison" {
    const a = "password123";
    const b = "password123";
    const c = "password456";

    try Basics.testing.expect(constantTimeEqual(a, b));
    try Basics.testing.expect(!constantTimeEqual(a, c));
}

test "memory poisoning" {
    var data = @as([10]u8, @splat(0));

    poisonMemory(&data, 10);

    try Basics.testing.expect(isMemoryPoisoned(&data, 10));

    data[5] = 0xFF;
    try Basics.testing.expect(!isMemoryPoisoned(&data, 10));
}

test "proc filter" {
    const filter = ProcFilter.init();

    try Basics.testing.expect(filter.hide_kallsyms);
    try Basics.testing.expect(filter.restrict_maps);
}
