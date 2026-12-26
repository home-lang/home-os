// Home OS Kernel - Timing Attack Mitigations
// Prevents side-channel attacks via timing analysis

const Basics = @import("basics");
const builtin = @import("builtin");
const sync = @import("sync.zig");
const atomic = @import("atomic.zig");
const random = @import("random.zig");

// ============================================================================
// Constant-Time Operations
// ============================================================================

/// Constant-time byte comparison
pub fn constantTimeByteEq(a: u8, b: u8) bool {
    const diff = a ^ b;
    return diff == 0;
}

/// Constant-time buffer comparison
pub fn constantTimeEq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;

    var diff: u8 = 0;
    for (a, b) |byte_a, byte_b| {
        diff |= byte_a ^ byte_b;
    }

    return diff == 0;
}

/// Constant-time select (branchless arithmetic mask)
pub fn constantTimeSelect(condition: bool, if_true: u64, if_false: u64) u64 {
    const bit: u64 = @intFromBool(condition);
    const mask: u64 = @as(u64, 0) -% bit;
    return (mask & if_true) | (~mask & if_false);
}

/// Constant-time conditional copy (branchless arithmetic mask)
pub fn constantTimeCopy(condition: bool, dest: []u8, src: []const u8) void {
    const len = @min(dest.len, src.len);
    const bit: u8 = @intFromBool(condition);
    const mask: u8 = @as(u8, 0) -% bit;

    for (dest[0..len], src[0..len]) |*d, s| {
        d.* = (d.* & ~mask) | (s & mask);
    }
}

// ============================================================================
// Cache Timing Mitigations
// ============================================================================

pub const CacheLineSize = 64;

/// Prefetch data to prevent cache timing
pub fn prefetch(addr: usize) void {
    if (builtin.cpu.arch == .x86_64) {
        asm volatile ("prefetcht0 (%[addr])"
            :
            : [addr] "r" (addr),
            : .{ .memory = true }
        );
    } else if (builtin.cpu.arch == .aarch64) {
        asm volatile ("prfm pldl1keep, [%[addr]]"
            :
            : [addr] "r" (addr),
            : .{ .memory = true }
        );
    }
}

/// Flush cache line to prevent timing leaks
pub fn clflush(addr: usize) void {
    if (builtin.cpu.arch == .x86_64) {
        asm volatile ("clflush (%[addr])"
            :
            : [addr] "r" (addr),
            : .{ .memory = true }
        );
    } else if (builtin.cpu.arch == .aarch64) {
        asm volatile ("dc civac, %[addr]\n dsb sy"
            :
            : [addr] "r" (addr),
            : .{ .memory = true }
        );
    }
}

/// Execute memory fence (prevent speculation)
pub fn mfence() void {
    if (builtin.cpu.arch == .x86_64) {
        asm volatile ("mfence" ::: .{ .memory = true });
    } else {
        atomic.Barrier.full();
    }
}

/// Serialize execution (prevent speculative loads past bounds checks)
pub fn lfence() void {
    if (builtin.cpu.arch == .x86_64) {
        asm volatile ("lfence" ::: .{ .memory = true });
    } else if (builtin.cpu.arch == .aarch64) {
        asm volatile ("dsb sy\n isb" ::: .{ .memory = true });
    } else {
        atomic.Barrier.acquire();
    }
}

// ============================================================================
// Timing Noise Injection
// ============================================================================

pub const TimingNoise = struct {
    /// Enable noise injection
    enabled: atomic.AtomicBool,
    /// Noise level (microseconds)
    noise_level_us: atomic.AtomicU32,

    pub fn init() TimingNoise {
        return .{
            .enabled = atomic.AtomicBool.init(false),
            .noise_level_us = atomic.AtomicU32.init(100), // 100us default
        };
    }

    /// Add random timing delay
    pub fn addNoise(self: *TimingNoise) void {
        if (!self.enabled.load(.Acquire)) {
            return;
        }

        const max_delay = self.noise_level_us.load(.Acquire);
        if (max_delay == 0) return;

        const delay = random.getRandom() % max_delay;

        var i: u64 = 0;
        while (i < delay * 100) : (i += 1) {
            lfence();
        }
    }

    pub fn enable(self: *TimingNoise) void {
        self.enabled.store(true, .Release);
    }

    pub fn disable(self: *TimingNoise) void {
        self.enabled.store(false, .Release);
    }
};

// ============================================================================
// Execution Time Normalization
// ============================================================================

pub const ExecutionTimer = struct {
    /// Target execution time (nanoseconds)
    target_time_ns: u64,
    /// Start time
    start_time_ns: u64,

    pub fn init(target_ns: u64) ExecutionTimer {
        return .{
            .target_time_ns = target_ns,
            .start_time_ns = @as(u64, @intCast(@as(u128, @bitCast(Basics.time.nanoTimestamp())))),
        };
    }

    /// Wait until target time is reached (guards backward clock jumps)
    pub fn normalize(self: *const ExecutionTimer) void {
        const now = @as(u64, @intCast(@as(u128, @bitCast(Basics.time.nanoTimestamp()))));
        if (now < self.start_time_ns) return;
        const elapsed = now - self.start_time_ns;

        if (elapsed < self.target_time_ns) {
            const remaining = self.target_time_ns - elapsed;

            var i: u64 = 0;
            while (i < remaining / 10) : (i += 1) {
                lfence();
            }
        }
    }
};

// ============================================================================
// Spectre/Meltdown Mitigations
// ============================================================================

pub const SpectreClass = enum {
    V1_BOUNDS_CHECK,  // Spectre v1
    V2_BRANCH_TARGET, // Spectre v2
    V4_STORE_BYPASS,  // Spectre v4
};

/// Array index masking (branchless Spectre v1 mitigation with speculation barrier)
pub fn arrayIndexMask(index: usize, array_len: usize) usize {
    // Sub-with-overflow borrow is 1 iff index < array_len (no branch)
    const sub_res = @subWithOverflow(index, array_len);
    const borrow: usize = sub_res[1];
    const mask: usize = @as(usize, 0) -% borrow;
    lfence();
    return index & mask;
}

/// Speculation barrier for indirect branches (Spectre v2 mitigation)
pub fn retpoline() void {
    lfence();
}

/// Store buffer / MDS microarchitectural buffer flush (Spectre v4 / MDS mitigation)
pub fn storeBufferFlush() void {
    if (builtin.cpu.arch == .x86_64) {
        var ds_sel: u16 = 0;
        asm volatile (
            \\mov %%ds, %[sel]
            \\verw %[sel]
            : [sel] "+m" (ds_sel),
            :
            : .{ .cc = true, .memory = true }
        );
        lfence();
    } else {
        atomic.Barrier.full();
    }
}

// ============================================================================
// Branch Prediction Hardening
// ============================================================================

pub fn unlikelyBranch(condition: bool) bool {
    return condition;
}

pub fn likelyBranch(condition: bool) bool {
    return condition;
}

// ============================================================================
// Transient Execution Attack Mitigation
// ============================================================================

pub const TransientProtection = struct {
    /// LFENCE after bounds checks
    lfence_enabled: atomic.AtomicBool,
    /// Retpoline for indirect branches
    retpoline_enabled: atomic.AtomicBool,

    pub fn init() TransientProtection {
        return .{
            .lfence_enabled = atomic.AtomicBool.init(true),
            .retpoline_enabled = atomic.AtomicBool.init(true),
        };
    }

    pub fn protectBoundsCheck(self: *TransientProtection) void {
        if (self.lfence_enabled.load(.Acquire)) {
            lfence();
        }
    }

    pub fn protectIndirectBranch(self: *TransientProtection) void {
        if (self.retpoline_enabled.load(.Acquire)) {
            retpoline();
        }
    }
};

// ============================================================================
// Global Timing Protection
// ============================================================================

var global_noise: TimingNoise = undefined;
var global_transient: TransientProtection = undefined;
var timing_init_once = sync.Once.init();

fn initGlobalTiming() void {
    global_noise = TimingNoise.init();
    global_transient = TransientProtection.init();
}

pub fn init() void {
    timing_init_once.call(initGlobalTiming, .{});
}

pub fn getNoise() *TimingNoise {
    init();
    return &global_noise;
}

pub fn getTransient() *TransientProtection {
    init();
    return &global_transient;
}

// ============================================================================
// Tests
// ============================================================================

test "constant time comparison" {
    const a = "password123";
    const b = "password123";
    const c = "password456";

    try Basics.testing.expect(constantTimeEq(a, b));
    try Basics.testing.expect(!constantTimeEq(a, c));
}

test "constant time select" {
    const result1 = constantTimeSelect(true, 42, 0);
    const result2 = constantTimeSelect(false, 42, 0);

    try Basics.testing.expect(result1 == 42);
    try Basics.testing.expect(result2 == 0);
}

test "array index masking" {
    const masked = arrayIndexMask(100, 50);
    try Basics.testing.expect(masked == 0); // Out of bounds masked to 0

    const valid = arrayIndexMask(10, 50);
    try Basics.testing.expect(valid == 10); // In bounds, unchanged
}

test "execution timer" {
    const timer = ExecutionTimer.init(1000); // 1 microsecond

    // Do some work
    var sum: u64 = 0;
    var i: u64 = 0;
    while (i < 10) : (i += 1) {
        sum += i;
    }

    timer.normalize();
    // Execution time normalized
}

test "timing noise" {
    var noise = TimingNoise.init();
    noise.enable();

    noise.addNoise(); // Should add random delay
}

test "transient protection" {
    var prot = TransientProtection.init();

    prot.protectBoundsCheck();
    prot.protectIndirectBranch();
}
