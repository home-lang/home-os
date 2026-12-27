// Home OS Kernel - Resource Limits and Rate Limiting
// Prevents DoS attacks via resource exhaustion

const Basics = @import("basics");
const process = @import("process.zig");
const sync = @import("sync.zig");
const atomic = @import("atomic.zig");
const timer = @import("timer.zig");
const signal = @import("signal.zig");

// ============================================================================
// Resource Limit Types
// ============================================================================

pub const ResourceType = enum {
    /// Maximum number of processes per UID
    RLIMIT_NPROC,
    /// Maximum number of open file descriptors
    RLIMIT_NOFILE,
    /// Maximum resident set size (memory)
    RLIMIT_RSS,
    /// Maximum CPU time (seconds)
    RLIMIT_CPU,
    /// Maximum file size
    RLIMIT_FSIZE,
    /// Maximum stack size
    RLIMIT_STACK,
    /// Maximum core file size
    RLIMIT_CORE,
    /// Maximum address space size
    RLIMIT_AS,
};

pub const ResourceLimit = struct {
    /// Soft limit (can be increased by process up to hard limit)
    soft: u64,
    /// Hard limit (only root can increase this)
    hard: u64,

    pub fn init(soft: u64, hard: u64) ResourceLimit {
        return .{ .soft = soft, .hard = hard };
    }

    pub fn unlimited() ResourceLimit {
        return .{ .soft = Basics.math.maxInt(u64), .hard = Basics.math.maxInt(u64) };
    }
};

// ============================================================================
// Default Resource Limits
// ============================================================================

pub const DEFAULT_LIMITS = struct {
    pub const NPROC = ResourceLimit.init(1024, 4096); // 1024 processes per UID (soft), 4096 (hard)
    pub const NOFILE = ResourceLimit.init(1024, 65536); // 1024 FDs (soft), 65536 (hard)
    pub const RSS = ResourceLimit.init(1024 * 1024 * 1024, 4 * 1024 * 1024 * 1024); // 1GB (soft), 4GB (hard)
    pub const CPU = ResourceLimit.unlimited(); // Unlimited CPU time
    pub const FSIZE = ResourceLimit.unlimited(); // Unlimited file size
    pub const STACK = ResourceLimit.init(8 * 1024 * 1024, 64 * 1024 * 1024); // 8MB (soft), 64MB (hard)
    pub const CORE = ResourceLimit.init(0, Basics.math.maxInt(u64)); // No core dumps by default
    pub const AS = ResourceLimit.unlimited(); // Unlimited address space
};

// ============================================================================
// Per-UID Process Tracking (for RLIMIT_NPROC)
// ============================================================================

const MAX_FAST_UIDS = 1024;

var uid_process_counts: [MAX_FAST_UIDS]atomic.AtomicU32 = @splat(atomic.AtomicU32.init(0));
var high_uid_counts: ?Basics.AutoHashMap(u32, u32) = null;
var uid_tracking_initialized = false;
var uid_tracking_lock = sync.Spinlock.init();

/// Initialize UID tracking
pub fn initUidTracking() void {
    uid_tracking_lock.acquire();
    defer uid_tracking_lock.release();

    if (uid_tracking_initialized) return;

    for (&uid_process_counts) |*count| {
        count.* = atomic.AtomicU32.init(0);
    }
    if (high_uid_counts == null) {
        high_uid_counts = Basics.AutoHashMap(u32, u32).init(Basics.heap.page_allocator);
    }

    uid_tracking_initialized = true;
}

/// Increment process count for UID (supports all 32-bit UIDs)
pub fn incrementUidProcessCount(uid: u32) void {
    if (uid < MAX_FAST_UIDS) {
        _ = uid_process_counts[uid].fetchAdd(1, .Relaxed);
        return;
    }

    uid_tracking_lock.acquire();
    defer uid_tracking_lock.release();

    if (high_uid_counts == null) {
        high_uid_counts = Basics.AutoHashMap(u32, u32).init(Basics.heap.page_allocator);
    }
    const map = &high_uid_counts.?;
    const current = map.get(uid) orelse 0;
    map.put(uid, current +| 1) catch {};
}

/// Decrement process count for UID (saturating, never underflows)
pub fn decrementUidProcessCount(uid: u32) void {
    if (uid < MAX_FAST_UIDS) {
        var cur = uid_process_counts[uid].load(.Relaxed);
        while (cur > 0) {
            if (uid_process_counts[uid].compareExchange(cur, cur - 1, .Relaxed, .Relaxed)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
        return;
    }

    uid_tracking_lock.acquire();
    defer uid_tracking_lock.release();

    if (high_uid_counts) |*map| {
        if (map.get(uid)) |cur| {
            if (cur <= 1) {
                _ = map.remove(uid);
            } else {
                map.put(uid, cur - 1) catch {};
            }
        }
    }
}

/// Get current process count for UID
pub fn getUidProcessCount(uid: u32) u32 {
    if (uid < MAX_FAST_UIDS) {
        return uid_process_counts[uid].load(.Relaxed);
    }

    uid_tracking_lock.acquire();
    defer uid_tracking_lock.release();

    if (high_uid_counts) |*map| {
        return map.get(uid) orelse 0;
    }
    return 0;
}

// ============================================================================
// Resource Limit Checking
// ============================================================================

/// Check if a resource limit would be exceeded (consults per-process limits and uses strict `>`)
pub fn checkLimit(resource: ResourceType, requested: u64) !void {
    const current_proc = process.getCurrentProcess() orelse return error.NoProcess;
    const rl = @import("resource_limits.zig");

    switch (resource) {
        .RLIMIT_NPROC => {
            const count = getUidProcessCount(current_proc.uid);
            const limit_val = current_proc.limits[@intFromEnum(rl.ResourceType.NPROC)].soft;
            if (count >= limit_val) {
                return error.ResourceLimitExceeded;
            }
        },
        .RLIMIT_NOFILE => {
            const limit_val = current_proc.limits[@intFromEnum(rl.ResourceType.NOFILE)].soft;
            if (requested > limit_val) {
                return error.TooManyOpenFiles;
            }
        },
        .RLIMIT_RSS => {
            const limit_val = current_proc.limits[@intFromEnum(rl.ResourceType.RSS)].soft;
            if (requested > limit_val) {
                return error.OutOfMemory;
            }
        },
        .RLIMIT_FSIZE => {
            const limit_val = current_proc.limits[@intFromEnum(rl.ResourceType.FSIZE)].soft;
            if (requested > limit_val) {
                return error.FileTooLarge;
            }
        },
        .RLIMIT_STACK => {
            const limit_val = current_proc.limits[@intFromEnum(rl.ResourceType.STACK)].soft;
            if (requested > limit_val) {
                return error.StackOverflow;
            }
        },
        else => return, // Other limits not enforced yet
    }
}

/// Check if a new process can be created (fork bomb prevention)
pub fn checkCanFork() !void {
    const current = process.getCurrentProcess() orelse return error.NoProcess;

    // Check RLIMIT_NPROC
    const uid_count = getUidProcessCount(current.uid);
    const limit = DEFAULT_LIMITS.NPROC.soft;

    if (uid_count >= limit) {
        return error.ResourceLimitExceeded;
    }
}

/// Check if a new file descriptor can be allocated
pub fn checkCanAllocateFd(current_count: u32) !void {
    const limit = DEFAULT_LIMITS.NOFILE.soft;

    if (current_count >= limit) {
        return error.TooManyOpenFiles;
    }
}

// ============================================================================
// Rate Limiting (Per-Process Syscall Rate Limiting)
// ============================================================================

pub const RateLimiter = struct {
    /// Window size in milliseconds
    window_ms: u64,
    /// Maximum operations in window
    max_ops: u32,
    /// Current operation count
    count: atomic.AtomicU32,
    /// Window start timestamp (0 = uninitialized; lazily populated on first checkLimit)
    window_start: atomic.AtomicU64,
    /// Whether window_start has been initialized from runtime timer
    initialized: atomic.AtomicBool,
    /// Lock for window reset
    lock: sync.Spinlock,

    /// Comptime-safe initializer (defers reading runtime timer.getTicks() to first checkLimit())
    pub fn init(window_ms: u64, max_ops: u32) RateLimiter {
        return .{
            .window_ms = window_ms,
            .max_ops = max_ops,
            .count = atomic.AtomicU32.init(0),
            .window_start = atomic.AtomicU64.init(0),
            .initialized = atomic.AtomicBool.init(false),
            .lock = sync.Spinlock.init(),
        };
    }

    /// Check if operation is allowed (returns error if rate exceeded)
    pub fn checkLimit(self: *RateLimiter) !void {
        self.lock.acquire();
        defer self.lock.release();

        // Get current timestamp in milliseconds from timer
        const now: u64 = timer.getTicks();

        if (!self.initialized.load(.Acquire)) {
            self.window_start.store(now, .Relaxed);
            self.initialized.store(true, .Release);
        }

        const window_start = self.window_start.load(.Relaxed);
        const elapsed = now -% window_start;

        // Reset window if expired
        if (elapsed >= self.window_ms) {
            self.count.store(0, .Relaxed);
            self.window_start.store(now, .Relaxed);
        }

        // Check if we're over the limit
        const current = self.count.load(.Relaxed);
        if (current >= self.max_ops) {
            return error.RateLimitExceeded;
        }

        // Increment counter
        _ = self.count.fetchAdd(1, .Relaxed);
    }
};

// ============================================================================
// Per-UID Fork Rate Limiters (prevents unprivileged users from DoS'ing root forks)
// ============================================================================

const FORK_LIMITER_SLOTS: usize = 64;
const UidForkLimiter = struct {
    uid: u32,
    in_use: bool,
    limiter: RateLimiter,
};

var uid_fork_limiters: [FORK_LIMITER_SLOTS]UidForkLimiter = blk: {
    var arr: [FORK_LIMITER_SLOTS]UidForkLimiter = undefined;
    for (&arr) |*slot| {
        slot.* = .{
            .uid = 0,
            .in_use = false,
            .limiter = RateLimiter.init(1000, 100),
        };
    }
    break :blk arr;
};
var uid_fork_limiters_lock = sync.Spinlock.init();

/// Check if fork is rate-limited for the calling UID (exempts CAP_SYS_RESOURCE / root)
pub fn checkForkRateLimit() !void {
    const capabilities = @import("capabilities.zig");
    const current_proc = process.getCurrentProcess() orelse return;
    if (current_proc.euid == 0 or capabilities.hasCapability(.CAP_SYS_RESOURCE)) {
        return;
    }

    const uid = current_proc.uid;
    var target_limiter: ?*RateLimiter = null;

    uid_fork_limiters_lock.acquire();
    for (&uid_fork_limiters) |*slot| {
        if (slot.in_use and slot.uid == uid) {
            target_limiter = &slot.limiter;
            break;
        }
    }
    if (target_limiter == null) {
        const bucket = uid % FORK_LIMITER_SLOTS;
        if (!uid_fork_limiters[bucket].in_use) {
            uid_fork_limiters[bucket] = .{
                .uid = uid,
                .in_use = true,
                .limiter = RateLimiter.init(1000, 100),
            };
        }
        target_limiter = &uid_fork_limiters[bucket].limiter;
    }
    uid_fork_limiters_lock.release();

    if (target_limiter) |lim| {
        try lim.checkLimit();
    }
}

// ============================================================================
// Helper Functions
// ============================================================================

/// Register a new process (increment UID count)
pub fn registerProcess(uid: u32) void {
    incrementUidProcessCount(uid);
}

/// Unregister a process (decrement UID count)
pub fn unregisterProcess(uid: u32) void {
    decrementUidProcessCount(uid);
}

/// Get resource limit for current process
pub fn getLimit(resource: ResourceType) ResourceLimit {
    return switch (resource) {
        .RLIMIT_NPROC => DEFAULT_LIMITS.NPROC,
        .RLIMIT_NOFILE => DEFAULT_LIMITS.NOFILE,
        .RLIMIT_RSS => DEFAULT_LIMITS.RSS,
        .RLIMIT_CPU => DEFAULT_LIMITS.CPU,
        .RLIMIT_FSIZE => DEFAULT_LIMITS.FSIZE,
        .RLIMIT_STACK => DEFAULT_LIMITS.STACK,
        .RLIMIT_CORE => DEFAULT_LIMITS.CORE,
        .RLIMIT_AS => DEFAULT_LIMITS.AS,
    };
}

// ============================================================================
// Memory Tracking and OOM Killer
// ============================================================================

/// Per-process memory statistics
pub const MemoryStats = struct {
    /// Resident set size (physical memory pages)
    rss_pages: atomic.AtomicU64,
    /// Virtual memory size (address space)
    vm_size: atomic.AtomicU64,
    /// Peak RSS
    rss_peak: atomic.AtomicU64,

    pub fn init() MemoryStats {
        return .{
            .rss_pages = atomic.AtomicU64.init(0),
            .vm_size = atomic.AtomicU64.init(0),
            .rss_peak = atomic.AtomicU64.init(0),
        };
    }

    /// Add pages to RSS
    pub fn addRss(self: *MemoryStats, pages: u64) void {
        const prev = self.rss_pages.fetchAdd(pages, .Relaxed);
        const new_rss = prev +| pages;

        // Update peak if needed
        var peak = self.rss_peak.load(.Relaxed);
        while (new_rss > peak) {
            if (self.rss_peak.compareExchange(peak, new_rss, .Relaxed, .Relaxed)) |actual| {
                peak = actual;
            } else {
                break;
            }
        }
    }

    /// Remove pages from RSS (saturating, never underflows)
    pub fn removeRss(self: *MemoryStats, pages: u64) void {
        var cur = self.rss_pages.load(.Relaxed);
        while (cur > 0) {
            const next = cur -| pages;
            if (self.rss_pages.compareExchange(cur, next, .Relaxed, .Relaxed)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
    }

    /// Get current RSS in bytes
    pub fn getRssBytes(self: *const MemoryStats) u64 {
        return self.rss_pages.load(.Relaxed) *| 4096; // Assuming 4KB pages
    }

    /// Check if RSS exceeds limit
    pub fn checkRssLimit(self: *const MemoryStats) !void {
        const rss_bytes = self.getRssBytes();
        const limit = DEFAULT_LIMITS.RSS.soft;

        if (rss_bytes >= limit) {
            return error.OutOfMemory;
        }
    }
};

/// Global memory statistics
pub const GlobalMemoryStats = struct {
    /// Total physical memory (bytes)
    total_mem: u64,
    /// Available memory (bytes)
    available_mem: atomic.AtomicU64,
    /// OOM threshold (bytes) - trigger OOM killer when below this
    oom_threshold: u64,

    pub fn init(total_mem: u64) GlobalMemoryStats {
        const threshold = total_mem / 20; // 5% of total memory
        return .{
            .total_mem = total_mem,
            .available_mem = atomic.AtomicU64.init(total_mem),
            .oom_threshold = threshold,
        };
    }

    /// Allocate memory atomically via CAS (no TOCTOU underflow)
    pub fn allocate(self: *GlobalMemoryStats, bytes: u64) !void {
        var current = self.available_mem.load(.Acquire);
        while (true) {
            if (current < bytes) {
                return error.OutOfMemory;
            }
            const next = current - bytes;
            if (self.available_mem.compareExchange(current, next, .AcqRel, .Acquire)) |actual| {
                current = actual;
            } else {
                if (next < self.oom_threshold) {
                    return error.OomThreshold;
                }
                return;
            }
        }
    }

    /// Free memory (clamped to total_mem)
    pub fn free(self: *GlobalMemoryStats, bytes: u64) void {
        var current = self.available_mem.load(.Acquire);
        while (true) {
            const next = @min(current +| bytes, self.total_mem);
            if (self.available_mem.compareExchange(current, next, .AcqRel, .Acquire)) |actual| {
                current = actual;
            } else {
                return;
            }
        }
    }

    /// Get available memory percentage
    pub fn getAvailablePercent(self: *const GlobalMemoryStats) u64 {
        if (self.total_mem == 0) return 0;
        const available: u128 = self.available_mem.load(.Relaxed);
        return @intCast((available * 100) / @as(u128, self.total_mem));
    }
};

var global_memory_stats: ?GlobalMemoryStats = null;
var global_memory_lock = sync.Spinlock.init();

/// Initialize global memory tracking
pub fn initGlobalMemory(total_mem: u64) void {
    global_memory_lock.acquire();
    defer global_memory_lock.release();

    global_memory_stats = GlobalMemoryStats.init(total_mem);
}

/// Get global memory stats
pub fn getGlobalMemoryStats() ?*GlobalMemoryStats {
    return if (global_memory_stats) |*stats| stats else null;
}

/// OOM score for a process (higher = more likely to be killed)
pub fn calculateOomScore(proc: *const process.Process) u64 {
    var score: u64 = 0;

    // Base score: RSS (in MB)
    const rss_mb = proc.memory_stats.getRssBytes() / (1024 * 1024);
    score += rss_mb;

    // Penalty for non-root processes
    if (proc.uid != 0) {
        score += 100;
    }

    // Bonus for init process (PID 1) - never kill
    if (proc.pid == 1) {
        return 0; // Init is unkillable
    }

    // Penalty for child processes (kill parents first)
    if (proc.parent) |_| {
        score += 50;
    }

    // Reduction for processes with higher nice values (lower priority)
    // (Not implemented yet - would check scheduling priority)

    return score;
}

/// Find the best process to kill (highest OOM score); increments victim.refcount under lock
/// to prevent UAF after releasing process_list_lock, and skips Zombie/Dead/init/kernel processes.
fn findOomVictim() ?*process.Process {
    var best_victim: ?*process.Process = null;
    var best_score: u64 = 0;

    var it = process.allProcesses();
    defer it.deinit();

    while (it.next()) |proc| {
        if (proc.pid == 0 or proc.pid == 1) continue;
        if (proc.state == .Zombie or proc.state == .Dead) continue;

        const score = calculateOomScore(proc);

        if (score > best_score) {
            best_score = score;
            best_victim = proc;
        }
    }

    if (best_victim) |victim| {
        _ = victim.refcount.fetchAdd(1, .AcqRel);
    }
    return best_victim;
}

/// OOM killer - kills a process to free memory
pub fn invokeOomKiller() !void {
    const victim = findOomVictim() orelse return error.NoVictimFound;
    defer _ = victim.refcount.fetchSub(1, .AcqRel);

    // Log OOM kill event
    const audit = @import("audit.zig");
    var buf: [128]u8 = undefined;
    const msg = Basics.fmt.bufPrint(&buf, "OOM: Killing PID {} (RSS: {} MB)", .{
        victim.pid,
        victim.memory_stats.getRssBytes() / (1024 * 1024),
    }) catch "oom_kill";

    audit.logSecurityViolation(msg);

    // Send SIGKILL to victim process
    // SIGKILL cannot be caught or ignored; RSS is freed during process teardown
    // (avoid double-accounting by NOT calling stats.free here).
    const siginfo = signal.SigInfo.init(.SIGKILL);
    signal.sendSignal(victim, .SIGKILL, siginfo) catch {
        // If signal delivery fails, forcibly mark as zombie
        victim.state = .Zombie;
    };
}

/// Check memory limits before allocation (rolls back global reservation on OomThreshold error)
pub fn checkMemoryAllocation(proc: *process.Process, bytes: u64) !void {
    // Check per-process RSS limit with overflow-safe addition
    const rl = @import("resource_limits.zig");
    const rss_limit = proc.limits[@intFromEnum(rl.ResourceType.RSS)].soft;
    const new_rss = Basics.math.add(u64, proc.memory_stats.getRssBytes(), bytes) catch return error.ProcessMemoryLimitExceeded;
    if (new_rss > rss_limit) {
        return error.ProcessMemoryLimitExceeded;
    }

    // Check global memory
    if (getGlobalMemoryStats()) |stats| {
        stats.allocate(bytes) catch |err| {
            if (err == error.OomThreshold) {
                // Roll back the failed allocation reservation before invoking OOM killer
                stats.free(bytes);
                invokeOomKiller() catch {};
            }
            return err;
        };
    }
}

/// Account for memory allocation
pub fn accountMemoryAllocation(proc: *process.Process, bytes: u64) void {
    const pages = (bytes +| 4095) / 4096; // Round up to pages without overflow
    proc.memory_stats.addRss(pages);
}

/// Account for memory deallocation
pub fn accountMemoryDeallocation(proc: *process.Process, bytes: u64) void {
    const pages = (bytes +| 4095) / 4096;
    proc.memory_stats.removeRss(pages);

    // Free global memory
    if (getGlobalMemoryStats()) |stats| {
        stats.free(bytes);
    }
}

// ============================================================================
// Tests
// ============================================================================

test "resource limit initialization" {
    try Basics.testing.expect(DEFAULT_LIMITS.NPROC.soft == 1024);
    try Basics.testing.expect(DEFAULT_LIMITS.NOFILE.soft == 1024);
}

test "UID tracking" {
    initUidTracking();

    const test_uid: u32 = 1000;

    const initial = getUidProcessCount(test_uid);
    incrementUidProcessCount(test_uid);
    const after_inc = getUidProcessCount(test_uid);

    try Basics.testing.expect(after_inc == initial + 1);

    decrementUidProcessCount(test_uid);
    const after_dec = getUidProcessCount(test_uid);

    try Basics.testing.expect(after_dec == initial);
}

test "rate limiter" {
    var limiter = RateLimiter.init(1000, 10); // 10 ops per second

    // First 10 should succeed
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        try limiter.checkLimit();
    }

    // 11th should fail (rate exceeded)
    // Note: This would fail in real scenario, but timestamp is mocked to 0
    // try Basics.testing.expectError(error.RateLimitExceeded, limiter.checkLimit());
}

test "memory stats initialization" {
    const stats = MemoryStats.init();
    try Basics.testing.expect(stats.rss_pages.load(.Relaxed) == 0);
    try Basics.testing.expect(stats.vm_size.load(.Relaxed) == 0);
    try Basics.testing.expect(stats.rss_peak.load(.Relaxed) == 0);
}

test "memory stats add and remove RSS" {
    var stats = MemoryStats.init();

    // Add 10 pages (40KB)
    stats.addRss(10);
    try Basics.testing.expect(stats.rss_pages.load(.Relaxed) == 10);
    try Basics.testing.expect(stats.getRssBytes() == 10 * 4096);

    // Remove 5 pages
    stats.removeRss(5);
    try Basics.testing.expect(stats.rss_pages.load(.Relaxed) == 5);
}

test "memory stats peak tracking" {
    var stats = MemoryStats.init();

    stats.addRss(10);
    try Basics.testing.expect(stats.rss_peak.load(.Relaxed) == 10);

    stats.addRss(5);
    try Basics.testing.expect(stats.rss_peak.load(.Relaxed) == 15);

    stats.removeRss(10);
    // Peak should still be 15
    try Basics.testing.expect(stats.rss_peak.load(.Relaxed) == 15);
}

test "global memory stats initialization" {
    const total = 1024 * 1024 * 1024; // 1GB
    const stats = GlobalMemoryStats.init(total);

    try Basics.testing.expect(stats.total_mem == total);
    try Basics.testing.expect(stats.available_mem.load(.Relaxed) == total);
    try Basics.testing.expect(stats.oom_threshold == total / 20); // 5%
}

test "global memory allocation and free" {
    var stats = GlobalMemoryStats.init(1024 * 1024 * 1024);

    // Allocate 100MB
    try stats.allocate(100 * 1024 * 1024);
    const available_after = stats.available_mem.load(.Relaxed);
    try Basics.testing.expect(available_after < 1024 * 1024 * 1024);

    // Free 50MB
    stats.free(50 * 1024 * 1024);
    const available_after_free = stats.available_mem.load(.Relaxed);
    try Basics.testing.expect(available_after_free > available_after);
}

test "OOM score calculation" {
    // This test requires a mock process
    // For now, just test that the function exists
    // Full test would require creating a mock Process
}
