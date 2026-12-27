// Home OS Kernel - Cryptographically Secure Random Number Generator
// Uses hardware RNG (RDRAND/RDSEED) when available, falls back to entropy pool

const std = @import("std");
const builtin = @import("builtin");
const Basics = @import("basics");
const atomic = @import("atomic.zig");
const sync = @import("sync.zig");

// ============================================================================
// Hardware Random Number Generation (arch-gated x86-64 / AArch64 / generic)
// ============================================================================

/// Check if RDRAND instruction is available
pub fn hasRdrand() bool {
    if (comptime builtin.cpu.arch != .x86_64) return false;
    // CPUID.01H:ECX.RDRAND[bit 30]
    const cpuid_result = asm volatile (
        \\mov $1, %%eax
        \\cpuid
        : [ecx] "={ecx}" (-> u32),
        :
        : .{ .eax = true, .ebx = true, .edx = true }
    );
    return (cpuid_result & (1 << 30)) != 0;
}

/// Check if RDSEED instruction is available (verify max CPUID leaf >= 7 first)
pub fn hasRdseed() bool {
    if (comptime builtin.cpu.arch != .x86_64) return false;
    const max_leaf = asm volatile (
        \\xor %%eax, %%eax
        \\cpuid
        : [eax] "={eax}" (-> u32),
        :
        : .{ .ebx = true, .ecx = true, .edx = true }
    );
    if (max_leaf < 7) return false;

    // CPUID.07H:EBX.RDSEED[bit 18]
    const cpuid_result = asm volatile (
        \\mov $7, %%eax
        \\xor %%ecx, %%ecx
        \\cpuid
        : [ebx] "={ebx}" (-> u32),
        :
        : .{ .eax = true, .ecx = true, .edx = true }
    );
    return (cpuid_result & (1 << 18)) != 0;
}

/// Get random 64-bit value using RDRAND
pub fn rdrand() !u64 {
    if (comptime builtin.cpu.arch != .x86_64) return error.RdrandFailed;
    var value: u64 = undefined;
    var success: u8 = undefined;

    // Try up to 10 times (RDRAND can fail rarely)
    var attempts: usize = 0;
    while (attempts < 10) : (attempts += 1) {
        asm volatile (
            \\rdrand %[value]
            \\setc %[success]
            : [value] "=r" (value),
              [success] "=r" (success),
            :
            : .{ .cc = true }
        );

        if (success != 0) return value;
    }

    return error.RdrandFailed;
}

/// Get random 64-bit value using RDSEED (better quality)
pub fn rdseed() !u64 {
    if (comptime builtin.cpu.arch != .x86_64) return error.RdseedFailed;
    var value: u64 = undefined;
    var success: u8 = undefined;

    // Try up to 10 times
    var attempts: usize = 0;
    while (attempts < 10) : (attempts += 1) {
        asm volatile (
            \\rdseed %[value]
            \\setc %[success]
            : [value] "=r" (value),
              [success] "=r" (success),
            :
            : .{ .cc = true }
        );

        if (success != 0) return value;
    }

    return error.RdseedFailed;
}

// ============================================================================
// ChaCha20 CSPRNG / Entropy Pool (Software Fallback)
// ============================================================================

const POOL_SIZE = 256; // 256 bytes = 2048 bits

var entropy_pool: [POOL_SIZE]u8 align(8) = @splat(0);
var drbg_key: [8]u32 = @splat(0);
var drbg_counter: u64 = 1;
var pool_position: usize = 0;
var pool_lock = sync.Spinlock.init();
var pool_initialized = false;

inline fn rotl32(x: u32, comptime n: u5) u32 {
    return (x << n) | (x >> (@as(u5, @intCast(32 - @as(u6, n)))));
}

fn chachaQuarterRound(s: *[16]u32, a: usize, b: usize, c: usize, d: usize) void {
    s[a] +%= s[b];
    s[d] ^= s[a];
    s[d] = rotl32(s[d], 16);
    s[c] +%= s[d];
    s[b] ^= s[c];
    s[b] = rotl32(s[b], 12);
    s[a] +%= s[b];
    s[d] ^= s[a];
    s[d] = rotl32(s[d], 8);
    s[c] +%= s[d];
    s[b] ^= s[c];
    s[b] = rotl32(s[b], 7);
}

fn chacha20Block(key: [8]u32, counter: u64, nonce: u64) [64]u8 {
    const init_state = [16]u32{
        0x61707865, 0x3320646e, 0x79622d32, 0x6b206574,
        key[0],     key[1],     key[2],     key[3],
        key[4],     key[5],     key[6],     key[7],
        @truncate(counter),
        @truncate(counter >> 32),
        @truncate(nonce),
        @truncate(nonce >> 32),
    };
    var working = init_state;
    var r: usize = 0;
    while (r < 10) : (r += 1) {
        chachaQuarterRound(&working, 0, 4, 8, 12);
        chachaQuarterRound(&working, 1, 5, 9, 13);
        chachaQuarterRound(&working, 2, 6, 10, 14);
        chachaQuarterRound(&working, 3, 7, 11, 15);
        chachaQuarterRound(&working, 0, 5, 10, 15);
        chachaQuarterRound(&working, 1, 6, 11, 12);
        chachaQuarterRound(&working, 2, 7, 8, 13);
        chachaQuarterRound(&working, 3, 4, 9, 14);
    }
    var out: [64]u8 = undefined;
    for (0..16) |i| {
        const word = working[i] +% init_state[i];
        out[i * 4 + 0] = @truncate(word);
        out[i * 4 + 1] = @truncate(word >> 8);
        out[i * 4 + 2] = @truncate(word >> 16);
        out[i * 4 + 3] = @truncate(word >> 24);
    }
    return out;
}

/// Mix `entropy_pool` and TSC into `drbg_key` via ChaCha20 compression (non-invertible)
fn mixPoolIntoDrbgLocked() void {
    const tsc = readTSC();
    var block_idx: usize = 0;
    while (block_idx < POOL_SIZE) : (block_idx += 32) {
        var chunk_key: [8]u32 = drbg_key;
        for (0..8) |w| {
            const off = block_idx + w * 4;
            const v: u32 = @as(u32, entropy_pool[off]) |
                (@as(u32, entropy_pool[off + 1]) << 8) |
                (@as(u32, entropy_pool[off + 2]) << 16) |
                (@as(u32, entropy_pool[off + 3]) << 24);
            chunk_key[w] ^= v;
        }
        const mixed = chacha20Block(chunk_key, drbg_counter, tsc ^ @as(u64, block_idx));
        drbg_counter +%= 1;
        for (0..8) |w| {
            const m: u32 = @as(u32, mixed[w * 4]) |
                (@as(u32, mixed[w * 4 + 1]) << 8) |
                (@as(u32, mixed[w * 4 + 2]) << 16) |
                (@as(u32, mixed[w * 4 + 3]) << 24);
            drbg_key[w] ^= m;
        }
    }
}

fn splitmix64(x: u64) u64 {
    var z = x +% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

fn initEntropyPoolLocked() void {
    if (pool_initialized) return;

    const pool_words: *[POOL_SIZE / 8]u64 = @ptrCast(&entropy_pool);
    var stack_anchor: u8 = 0;
    var state: u64 = readTSC() ^ @as(u64, @intFromPtr(&entropy_pool)) ^ @as(u64, @intFromPtr(&stack_anchor));

    if (comptime builtin.os.tag != .freestanding) {
        // Host/userspace builds: seed from OS CSPRNG
        std.Io.randomSecure(std.Io.Threaded.global_single_threaded.io(), &entropy_pool) catch {
            for (pool_words) |*word| {
                state = splitmix64(state ^ readTSC());
                word.* = state;
            }
        };
    } else if (hasRdseed()) {
        for (pool_words) |*word| {
            state = splitmix64(state ^ readTSC());
            word.* = rdseed() catch (rdrand() catch state);
        }
    } else if (hasRdrand()) {
        for (pool_words) |*word| {
            state = splitmix64(state ^ readTSC());
            word.* = rdrand() catch state;
        }
    } else {
        // Diffuse multi-round jitter + stack/code address entropy instead of raw tight-loop TSC
        for (pool_words, 0..) |*word, i| {
            var jitter: u64 = 0;
            var round: usize = 0;
            while (round < 8) : (round += 1) {
                const t0 = readTSC();
                var spin: usize = 0;
                while (spin < 16 + ((i + round) & 7)) : (spin += 1) {
                    std.atomic.spinLoopHint();
                }
                const t1 = readTSC();
                jitter = splitmix64(jitter ^ (t1 -% t0) ^ t1);
            }
            state = splitmix64(state ^ jitter ^ (@as(u64, i) *% 0x9e3779b97f4a7c15));
            word.* = state;
        }
    }

    drbg_counter = 1;
    mixPoolIntoDrbgLocked();
    pool_initialized = true;
}

/// Initialize entropy pool with boot-time entropy
pub fn initEntropyPool() void {
    pool_lock.acquire();
    defer pool_lock.release();
    initEntropyPoolLocked();
}

var fallback_counter = atomic.AtomicU64.init(1);

/// Read CPU timestamp counter for entropy (arch-gated)
fn readTSC() u64 {
    if (comptime builtin.cpu.arch == .x86_64) {
        var low: u32 = undefined;
        var high: u32 = undefined;

        asm volatile (
            \\rdtsc
            : [low] "={eax}" (low),
              [high] "={edx}" (high),
        );

        return (@as(u64, high) << 32) | low;
    } else if (comptime builtin.cpu.arch == .aarch64) {
        return asm volatile ("mrs %[cnt], cntvct_el0"
            : [cnt] "=r" (-> u64),
        );
    } else {
        return fallback_counter.fetchAdd(0x9e3779b97f4a7c15, .Relaxed);
    }
}

/// Mix new entropy into the pool via cryptographic DRBG rekeying
pub fn addEntropy(data: []const u8) void {
    pool_lock.acquire();
    defer pool_lock.release();
    if (!pool_initialized) initEntropyPoolLocked();

    for (data) |byte| {
        entropy_pool[pool_position] ^= byte;
        pool_position = (pool_position + 1) % POOL_SIZE;
    }
    mixPoolIntoDrbgLocked();
}

/// Get cryptographically strong random bytes from ChaCha20 DRBG with forward-secret rekey
fn getEntropyBytes(out: []u8) void {
    pool_lock.acquire();
    defer pool_lock.release();
    if (!pool_initialized) initEntropyPoolLocked();

    var written: usize = 0;
    while (written < out.len) {
        const block = chacha20Block(drbg_key, drbg_counter, readTSC());
        drbg_counter +%= 1;

        // First 32 bytes for output, second 32 bytes rekey DRBG for backtracking resistance
        const take = @min(32, out.len - written);
        @memcpy(out[written .. written + take], block[0..take]);
        written += take;

        for (0..8) |w| {
            const off = 32 + w * 4;
            drbg_key[w] = @as(u32, block[off]) |
                (@as(u32, block[off + 1]) << 8) |
                (@as(u32, block[off + 2]) << 16) |
                (@as(u32, block[off + 3]) << 24);
        }
    }
}

// ============================================================================
// Public Random Number API
// ============================================================================

/// Get cryptographically secure random u64
pub fn getRandom() u64 {
    // Prefer hardware RNG
    if (hasRdseed()) {
        if (rdseed()) |value| return value;
    }
    if (hasRdrand()) {
        if (rdrand()) |value| return value;
    }

    // Fallback to entropy pool
    var bytes: [8]u8 = undefined;
    getEntropyBytes(&bytes);
    return @bitCast(bytes);
}

/// Get random u64 in range [min, max) with rejection sampling to avoid modulo bias.
pub fn getRandomRange(min: u64, max: u64) u64 {
    if (min >= max) return min;
    const range = max - min;
    // Rejection sampling: discard values that would cause bias.
    const max_u64: u64 = 0xFFFFFFFFFFFFFFFF;
    const threshold = max_u64 - (max_u64 % range);
    var rand = getRandom();
    while (rand >= threshold) {
        rand = getRandom();
    }
    return min + (rand % range);
}

/// Little-endian u64 write without requiring std in this freestanding module.
inline fn writeU64Le(buf: *[8]u8, value: u64) void {
    var v = value;
    for (buf) |*b| {
        b.* = @truncate(v);
        v >>= 8;
    }
}

/// Get random bytes
pub fn getRandomBytes(out: []u8) void {
    // Try hardware RNG first for better quality. Write bytes via writeU64Le
    // to avoid requiring u64 alignment on the output buffer (which is a []u8
    // and typically only 1-byte aligned).
    if (hasRdrand()) {
        var i: usize = 0;
        while (i + 8 <= out.len) : (i += 8) {
            if (rdrand()) |value| {
                writeU64Le(out[i..][0..8], value);
            } else {
                getEntropyBytes(out[i..i + 8]);
            }
        }

        // Handle remaining bytes
        if (i < out.len) {
            var temp: [8]u8 = undefined;
            if (rdrand()) |value| {
                writeU64Le(&temp, value);
            } else {
                getEntropyBytes(&temp);
            }
            @memcpy(out[i..], temp[0 .. out.len - i]);
        }
    } else {
        // Fallback to entropy pool
        getEntropyBytes(out);
    }
}

// ============================================================================
// ASLR Support
// ============================================================================

/// Generate random offset for ASLR (unbiased rejection sampling, page-aligned)
pub fn getAslrOffset(max_offset: u64) u64 {
    const PAGE_SIZE: u64 = 4096;
    const num_pages = max_offset / PAGE_SIZE;
    if (num_pages == 0) return 0;
    return getRandomRange(0, num_pages) * PAGE_SIZE;
}

/// Generate random base address for ASLR with specific alignment (unbiased rejection sampling)
pub fn getAslrBase(base: u64, max_offset: u64, alignment: u64) u64 {
    if (max_offset == 0 or alignment == 0) return base;
    const num_slots = max_offset / alignment;
    if (num_slots == 0) return base;
    const offset = getRandomRange(0, num_slots) * alignment;
    return base +% offset;
}

// ============================================================================
// Entropy Addition (for /dev/random writes)
// ============================================================================

/// Mix user-provided entropy through cryptographic DRBG compression so untrusted
/// input cannot cancel or poison existing entropy state.
pub fn addUserEntropy(data: []const u8) void {
    addEntropy(data);
}

// ============================================================================
// Tests
// ============================================================================

test "hardware RNG availability check" {
    // This test just checks the functions don't crash
    _ = hasRdrand();
    _ = hasRdseed();
}

test "entropy pool initialization" {
    initEntropyPool();
    try Basics.testing.expect(pool_initialized);
}

test "random number generation" {
    initEntropyPool();

    const r1 = getRandom();
    const r2 = getRandom();

    // Extremely unlikely to get the same value twice
    try Basics.testing.expect(r1 != r2);
}

test "random range" {
    initEntropyPool();

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        const val = getRandomRange(10, 20);
        try Basics.testing.expect(val >= 10 and val < 20);
    }
}

test "ASLR offset generation" {
    initEntropyPool();

    const offset = getAslrOffset(0x10000000); // 256MB max offset

    // Should be page-aligned
    try Basics.testing.expect(offset % 4096 == 0);

    // Should be within bounds
    try Basics.testing.expect(offset < 0x10000000);
}

test "add entropy to pool" {
    initEntropyPool();

    const test_data = "test entropy data";
    addEntropy(test_data);

    // Verify that reading random data doesn't crash
    var buffer: [16]u8 = undefined;
    getRandomBytes(&buffer);
}
