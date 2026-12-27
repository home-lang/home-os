// Home Programming Language - Kernel Synchronization Primitives
// Type-safe locks and synchronization for OS development

const Basics = @import("basics");
const assembly = @import("asm.zig");
const atomic = @import("atomic.zig");

// ============================================================================
// Spinlock
// ============================================================================

pub const Spinlock = struct {
    locked: atomic.AtomicFlag,

    pub fn init() Spinlock {
        return .{ .locked = atomic.AtomicFlag.init(false) };
    }

    /// Acquire the lock
    pub fn acquire(self: *Spinlock) void {
        while (self.locked.testAndSet(.Acquire)) {
            // Spin with pause to reduce power and improve SMT performance
            while (self.locked.isSet(.Relaxed)) {
                assembly.pause();
            }
        }
    }

    /// Try to acquire the lock without blocking
    pub fn tryAcquire(self: *Spinlock) bool {
        return !self.locked.testAndSet(.Acquire);
    }

    /// Release the lock
    pub fn release(self: *Spinlock) void {
        self.locked.clear(.Release);
    }

    /// Execute a function while holding the lock
    pub fn withLock(self: *Spinlock, comptime func: anytype, args: anytype) @TypeOf(@call(.auto, func, args)) {
        self.acquire();
        defer self.release();
        return @call(.auto, func, args);
    }
};

// ============================================================================
// IRQ Spinlock (disables interrupts)
// ============================================================================

pub const IrqSpinlock = struct {
    locked: atomic.AtomicFlag,

    pub fn init() IrqSpinlock {
        return .{
            .locked = atomic.AtomicFlag.init(false),
        };
    }

    /// Acquire the lock and disable interrupts; caller must pass returned IRQ state to release().
    pub fn acquire(self: *IrqSpinlock) bool {
        const saved_irq = assembly.interruptsEnabled();
        assembly.cli();

        while (self.locked.testAndSet(.Acquire)) {
            if (saved_irq) {
                assembly.sti(); // Only re-enable interrupts while spinning if they were previously enabled
            }
            while (self.locked.isSet(.Relaxed)) {
                assembly.pause();
            }
            assembly.cli();
        }
        return saved_irq;
    }

    /// Try to acquire the lock; returns saved IRQ state on success, null on failure.
    pub fn tryAcquire(self: *IrqSpinlock) ?bool {
        const saved_irq = assembly.interruptsEnabled();
        assembly.cli();

        if (!self.locked.testAndSet(.Acquire)) {
            return saved_irq;
        }

        // Failed to acquire, restore interrupt state
        if (saved_irq) {
            assembly.sti();
        }
        return null;
    }

    /// Release the lock and restore the caller's saved interrupt state.
    pub fn release(self: *IrqSpinlock, saved_irq: bool) void {
        self.locked.clear(.Release);
        if (saved_irq) {
            assembly.sti();
        }
    }

    /// Execute a function while holding the lock
    pub fn withLock(self: *IrqSpinlock, comptime func: anytype, args: anytype) @TypeOf(@call(.auto, func, args)) {
        const saved_irq = self.acquire();
        defer self.release(saved_irq);
        return @call(.auto, func, args);
    }
};

// ============================================================================
// Reader-Writer Spinlock
// ============================================================================

pub const RwSpinlock = struct {
    // High bit indicates writer, lower bits count readers
    state: atomic.AtomicU32,

    const WRITER_BIT: u32 = 1 << 31;
    const READER_MASK: u32 = WRITER_BIT - 1;

    pub fn init() RwSpinlock {
        return .{ .state = atomic.AtomicU32.init(0) };
    }

    /// Acquire read lock
    pub fn acquireRead(self: *RwSpinlock) void {
        while (true) {
            const current = self.state.load(.Acquire);

            // Wait if there's a writer or reader count is saturated
            if ((current & WRITER_BIT) != 0 or (current & READER_MASK) == READER_MASK) {
                assembly.pause();
                continue;
            }

            // Try to increment reader count
            const new_state = current + 1;
            if (self.state.compareExchange(current, new_state, .Acquire, .Acquire) == null) {
                break;
            }
        }
    }

    /// Try to acquire read lock
    pub fn tryAcquireRead(self: *RwSpinlock) bool {
        const current = self.state.load(.Acquire);

        if ((current & WRITER_BIT) != 0 or (current & READER_MASK) == READER_MASK) {
            return false;
        }

        const new_state = current + 1;
        return self.state.compareExchange(current, new_state, .Acquire, .Acquire) == null;
    }

    /// Release read lock (CAS-guarded so underflow can never flip WRITER_BIT)
    pub fn releaseRead(self: *RwSpinlock) void {
        var current = self.state.load(.Acquire);
        while (true) {
            if ((current & WRITER_BIT) != 0 or (current & READER_MASK) == 0) {
                return;
            }
            if (self.state.compareExchange(current, current - 1, .Release, .Acquire)) |actual| {
                current = actual;
            } else {
                break;
            }
        }
    }

    /// Acquire write lock
    pub fn acquireWrite(self: *RwSpinlock) void {
        while (true) {
            const current = self.state.load(.Acquire);

            // Wait if there are any readers or writers
            if (current != 0) {
                assembly.pause();
                continue;
            }

            // Try to set writer bit
            if (self.state.compareExchange(current, WRITER_BIT, .Acquire, .Acquire) == null) {
                break;
            }
        }
    }

    /// Try to acquire write lock
    pub fn tryAcquireWrite(self: *RwSpinlock) bool {
        const current = self.state.load(.Acquire);

        if (current != 0) {
            return false;
        }

        return self.state.compareExchange(current, WRITER_BIT, .Acquire, .Acquire) == null;
    }

    /// Release write lock
    pub fn releaseWrite(self: *RwSpinlock) void {
        self.state.store(0, .Release);
    }

    /// Execute a function while holding read lock
    pub fn withReadLock(self: *RwSpinlock, comptime func: anytype, args: anytype) @TypeOf(@call(.auto, func, args)) {
        self.acquireRead();
        defer self.releaseRead();
        return @call(.auto, func, args);
    }

    /// Execute a function while holding write lock
    pub fn withWriteLock(self: *RwSpinlock, comptime func: anytype, args: anytype) @TypeOf(@call(.auto, func, args)) {
        self.acquireWrite();
        defer self.releaseWrite();
        return @call(.auto, func, args);
    }
};

// ============================================================================
// Mutex (ticket-based spinlock for fairness with priority inheritance)
// ============================================================================

pub const Mutex = struct {
    next_ticket: atomic.AtomicU64,
    now_serving: atomic.AtomicU64,
    /// Current owner (for priority inheritance) - pointer to Thread
    owner: atomic.AtomicUsize,
    /// IRQ-safe spinlock serializing priority-inheritance owner dereferences with release()
    pi_lock: IrqSpinlock,

    pub fn init() Mutex {
        return .{
            .next_ticket = atomic.AtomicU64.init(0),
            .now_serving = atomic.AtomicU64.init(0),
            .owner = atomic.AtomicUsize.init(0),
            .pi_lock = IrqSpinlock.init(),
        };
    }

    /// Acquire the mutex (with priority inheritance support)
    pub fn acquire(self: *Mutex) void {
        const ticket = self.next_ticket.fetchAdd(1, .Relaxed);

        // Check if we need to wait
        if (self.now_serving.load(.Acquire) != ticket) {
            // We need to wait - implement priority inheritance safely under IRQ-safe pi_lock
            const current_thread = @import("thread.zig").getCurrentThread();
            if (current_thread) |waiter| {
                const saved_irq = self.pi_lock.acquire();
                const owner_addr = self.owner.load(.Acquire);
                if (owner_addr != 0) {
                    const Thread = @import("thread.zig").Thread;
                    const owner: *Thread = @ptrFromInt(owner_addr);
                    // Boost owner's priority if ours is higher while owner cannot exit/release
                    _ = owner.boostPriority(waiter.priority);
                }
                self.pi_lock.release(saved_irq);
            }

            // Wait for our turn
            while (self.now_serving.load(.Acquire) != ticket) {
                assembly.pause();
            }
        }

        // We now own the mutex - record ownership under IRQ-safe pi_lock
        const saved_irq = self.pi_lock.acquire();
        const current_thread = @import("thread.zig").getCurrentThread();
        if (current_thread) |thread| {
            self.owner.store(@intFromPtr(thread), .Release);
        } else {
            self.owner.store(0, .Release);
        }
        self.pi_lock.release(saved_irq);
    }

    /// Try to acquire the mutex
    pub fn tryAcquire(self: *Mutex) bool {
        const ticket = self.next_ticket.load(.Relaxed);
        const serving = self.now_serving.load(.Acquire);

        if (ticket != serving) {
            return false;
        }

        if (self.next_ticket.compareExchange(ticket, ticket + 1, .Acquire, .Relaxed) == null) {
            // Successfully acquired - record ownership under IRQ-safe pi_lock
            const saved_irq = self.pi_lock.acquire();
            const current_thread = @import("thread.zig").getCurrentThread();
            if (current_thread) |thread| {
                self.owner.store(@intFromPtr(thread), .Release);
            } else {
                self.owner.store(0, .Release);
            }
            self.pi_lock.release(saved_irq);
            return true;
        }

        return false;
    }

    /// Release the mutex (restore priority if inherited)
    pub fn release(self: *Mutex) void {
        // Serialize clearing ownership and restoring priority with waiters in acquire()
        const saved_irq = self.pi_lock.acquire();
        const owner_addr = self.owner.swap(0, .AcqRel);
        if (owner_addr != 0) {
            const Thread = @import("thread.zig").Thread;
            const owner: *Thread = @ptrFromInt(owner_addr);
            owner.restorePriority();
        }
        self.pi_lock.release(saved_irq);

        // Release the mutex
        _ = self.now_serving.fetchAdd(1, .Release);
    }

    /// Execute a function while holding the mutex
    pub fn withLock(self: *Mutex, comptime func: anytype, args: anytype) @TypeOf(@call(.auto, func, args)) {
        self.acquire();
        defer self.release();
        return @call(.auto, func, args);
    }
};

// ============================================================================
// Semaphore
// ============================================================================

pub const Semaphore = struct {
    count: atomic.AtomicI64,

    pub fn init(initial: i64) Semaphore {
        return .{ .count = atomic.AtomicI64.init(initial) };
    }

    /// Wait (decrement counter, block if zero)
    pub fn wait(self: *Semaphore) void {
        while (true) {
            const current = self.count.load(.Acquire);

            if (current <= 0) {
                assembly.pause();
                continue;
            }

            if (self.count.compareExchange(current, current - 1, .Acquire, .Acquire) == null) {
                break;
            }
        }
    }

    /// Try to wait without blocking
    pub fn tryWait(self: *Semaphore) bool {
        const current = self.count.load(.Acquire);

        if (current <= 0) {
            return false;
        }

        return self.count.compareExchange(current, current - 1, .Acquire, .Acquire) == null;
    }

    /// Signal (increment counter)
    pub fn signal(self: *Semaphore) void {
        _ = self.count.fetchAdd(1, .Release);
    }

    /// Get current count
    pub fn getCount(self: *const Semaphore) i64 {
        return self.count.load(.Acquire);
    }
};

// ============================================================================
// Barrier (synchronization point for multiple threads)
// ============================================================================

pub const SyncBarrier = struct {
    count: atomic.AtomicUsize,
    total: usize,
    generation: atomic.AtomicUsize,

    pub fn init(total: usize) SyncBarrier {
        return .{
            .count = atomic.AtomicUsize.init(total),
            .total = total,
            .generation = atomic.AtomicUsize.init(0),
        };
    }

    /// Wait at the barrier
    pub fn wait(self: *SyncBarrier) void {
        if (self.total == 0) return;
        const gen = self.generation.load(.Acquire);
        const remaining = self.count.fetchSub(1, .AcqRel);

        if (remaining == 1) {
            // Last thread to arrive
            self.count.store(self.total, .Release);
            _ = self.generation.fetchAdd(1, .Release);
        } else {
            // Wait for all threads
            while (self.generation.load(.Acquire) == gen) {
                assembly.pause();
            }
        }
    }
};

/// Alias for callers expecting `sync.RwLock`
pub const RwLock = RwSpinlock;

// ============================================================================
// Once (execute code exactly once)
// ============================================================================

pub const Once = struct {
    state: atomic.AtomicU8,

    const NOT_CALLED: u8 = 0;
    const IN_PROGRESS: u8 = 1;
    const COMPLETE: u8 = 2;

    pub fn init() Once {
        return .{ .state = atomic.AtomicU8.init(NOT_CALLED) };
    }

    /// Call the function exactly once
    pub fn call(self: *Once, comptime func: anytype, args: anytype) void {
        // Fast path: already complete
        if (self.state.load(.Acquire) == COMPLETE) {
            return;
        }

        // Try to claim execution
        if (self.state.compareExchange(NOT_CALLED, IN_PROGRESS, .Acquire, .Acquire) == null) {
            // We get to execute
            @call(.auto, func, args);
            self.state.store(COMPLETE, .Release);
        } else {
            // Wait for completion
            while (self.state.load(.Acquire) != COMPLETE) {
                assembly.pause();
            }
        }
    }

    /// Convenience wrapper for zero-argument callbacks
    pub fn callOnce(self: *Once, comptime func: fn () void) void {
        self.call(func, .{});
    }

    /// Check if already called
    pub fn isCalled(self: *const Once) bool {
        return self.state.load(.Acquire) == COMPLETE;
    }
};

// ============================================================================
// Lazy Initialization
// ============================================================================

pub fn Lazy(comptime T: type) type {
    return struct {
        const Self = @This();

        once: Once,
        value: ?T,

        pub fn init() Self {
            return .{
                .once = Once.init(),
                .value = null,
            };
        }

        pub fn get(self: *Self, comptime init_fn: fn () T) *T {
            self.once.call(struct {
                fn initialize(lazy: *Self) void {
                    lazy.value = init_fn();
                }
            }.initialize, .{self});

            return &self.value.?;
        }
    };
}

// ============================================================================
// Futex-like Wait/Wake
// ============================================================================

pub const WaitQueue = struct {
    const MAX_WAITERS: usize = 64;

    state: atomic.AtomicU32,
    waiters_lock: IrqSpinlock,
    waiters: [MAX_WAITERS]?*anyopaque,
    waiter_count: usize,

    pub fn init() WaitQueue {
        return .{
            .state = atomic.AtomicU32.init(0),
            .waiters_lock = IrqSpinlock.init(),
            .waiters = @splat(null),
            .waiter_count = 0,
        };
    }

    /// Wait until state changes from expected value
    pub fn wait(self: *WaitQueue, expected: u32) void {
        while (self.state.load(.Acquire) == expected) {
            assembly.pause();
        }
    }

    /// Enqueue a waiting thread (marks it Blocked so wakeOne/wakeAll can make it Ready)
    pub fn waitThread(self: *WaitQueue, thr_ptr: *anyopaque) void {
        const saved_irq = self.waiters_lock.acquire();
        defer self.waiters_lock.release(saved_irq);

        // Avoid duplicate registration
        for (self.waiters[0..self.waiter_count]) |w| {
            if (w == thr_ptr) return;
        }
        if (self.waiter_count < MAX_WAITERS) {
            self.waiters[self.waiter_count] = thr_ptr;
            self.waiter_count += 1;
        }
    }

    /// Wake all waiters by advancing generation state and marking queued threads ready
    pub fn wake(self: *WaitQueue) void {
        self.wakeAll();
    }

    /// Wake a single waiting thread (FIFO) and advance generation state
    pub fn wakeOne(self: *WaitQueue) void {
        _ = self.state.fetchAdd(1, .Release);

        const saved_irq = self.waiters_lock.acquire();
        var woken: ?*anyopaque = null;
        if (self.waiter_count > 0) {
            woken = self.waiters[0];
            var i: usize = 1;
            while (i < self.waiter_count) : (i += 1) {
                self.waiters[i - 1] = self.waiters[i];
            }
            self.waiter_count -= 1;
            self.waiters[self.waiter_count] = null;
        }
        self.waiters_lock.release(saved_irq);

        if (woken) |ptr| {
            const Thread = @import("thread.zig").Thread;
            const thr: *Thread = @ptrCast(@alignCast(ptr));
            thr.markReady();
        }
    }

    /// Wake all waiting threads and advance generation state
    pub fn wakeAll(self: *WaitQueue) void {
        _ = self.state.fetchAdd(1, .Release);

        var local_waiters: [MAX_WAITERS]?*anyopaque = @splat(null);
        var count: usize = 0;

        const saved_irq = self.waiters_lock.acquire();
        count = self.waiter_count;
        for (0..count) |i| {
            local_waiters[i] = self.waiters[i];
            self.waiters[i] = null;
        }
        self.waiter_count = 0;
        self.waiters_lock.release(saved_irq);

        const Thread = @import("thread.zig").Thread;
        for (0..count) |i| {
            if (local_waiters[i]) |ptr| {
                const thr: *Thread = @ptrCast(@alignCast(ptr));
                thr.markReady();
            }
        }
    }

    /// Set specific state value
    pub fn setState(self: *WaitQueue, value: u32) void {
        self.state.store(value, .Release);
    }

    /// Get current state
    pub fn getState(self: *const WaitQueue) u32 {
        return self.state.load(.Acquire);
    }
};

// ============================================================================
// Condition Variable
// ============================================================================

pub const ConditionVariable = struct {
    wait_queue: WaitQueue,

    pub fn init() ConditionVariable {
        return .{
            .wait_queue = WaitQueue.init(),
        };
    }

    /// Atomically release `lock`, wait until signaled, and re-acquire `lock`.
    pub fn wait(self: *ConditionVariable, lock: *Spinlock) !void {
        const gen = self.wait_queue.getState();
        lock.release();
        defer lock.acquire();

        while (self.wait_queue.getState() == gen) {
            assembly.pause();
        }
    }

    /// Atomically release `lock`, wait until signaled or `timeout_ns` elapses,
    /// and re-acquire `lock`. Returns `true` if signaled, `false` on timeout.
    pub fn waitTimeout(self: *ConditionVariable, lock: *Spinlock, timeout_ns: u64) !bool {
        const timer = @import("timer.zig");
        const gen = self.wait_queue.getState();
        const start_ns = timer.getNanoseconds();

        lock.release();
        defer lock.acquire();

        var spins: usize = 0;
        while (self.wait_queue.getState() == gen) {
            if (timeout_ns == 0) return false;
            const now_ns = timer.getNanoseconds();
            if (now_ns >= start_ns and (now_ns - start_ns) >= timeout_ns) {
                return false;
            }
            // Fallback bound in case timer has not been initialized in host tests
            spins += 1;
            if (now_ns == start_ns and spins > 1_000_000) {
                return false;
            }
            assembly.pause();
        }
        return true;
    }

    /// Wake one waiting thread.
    pub fn signal(self: *ConditionVariable) void {
        self.wait_queue.wakeOne();
    }

    /// Wake all waiting threads.
    pub fn broadcast(self: *ConditionVariable) void {
        self.wait_queue.wakeAll();
    }
};

// ============================================================================
// Lock Statistics (for debugging)
// ============================================================================

pub const LockStats = struct {
    acquisitions: atomic.AtomicU64,
    contentions: atomic.AtomicU64,
    total_wait_time: atomic.AtomicU64,

    pub fn init() LockStats {
        return .{
            .acquisitions = atomic.AtomicU64.init(0),
            .contentions = atomic.AtomicU64.init(0),
            .total_wait_time = atomic.AtomicU64.init(0),
        };
    }

    pub fn recordAcquisition(self: *LockStats, contested: bool, wait_time: u64) void {
        _ = self.acquisitions.fetchAdd(1, .Relaxed);
        if (contested) {
            _ = self.contentions.fetchAdd(1, .Relaxed);
            _ = self.total_wait_time.fetchAdd(wait_time, .Relaxed);
        }
    }

    pub fn getStats(self: *const LockStats) struct {
        acquisitions: u64,
        contentions: u64,
        avg_wait_time: u64,
    } {
        const acq = self.acquisitions.load(.Relaxed);
        const cont = self.contentions.load(.Relaxed);
        const total_wait = self.total_wait_time.load(.Relaxed);

        return .{
            .acquisitions = acq,
            .contentions = cont,
            .avg_wait_time = if (cont > 0) total_wait / cont else 0,
        };
    }

    pub fn reset(self: *LockStats) void {
        self.acquisitions.store(0, .Relaxed);
        self.contentions.store(0, .Relaxed);
        self.total_wait_time.store(0, .Relaxed);
    }
};

// Tests
test "spinlock basic" {
    var lock = Spinlock.init();

    lock.acquire();
    try Basics.testing.expect(lock.locked.isSet(.Relaxed));

    lock.release();
    try Basics.testing.expect(!lock.locked.isSet(.Relaxed));
}

test "spinlock try acquire" {
    var lock = Spinlock.init();

    try Basics.testing.expect(lock.tryAcquire());
    try Basics.testing.expect(!lock.tryAcquire());

    lock.release();
    try Basics.testing.expect(lock.tryAcquire());
    lock.release();
}

test "rwlock" {
    var lock = RwSpinlock.init();

    // Multiple readers
    lock.acquireRead();
    try Basics.testing.expect(lock.tryAcquireRead());
    lock.releaseRead();
    lock.releaseRead();

    // Single writer
    lock.acquireWrite();
    try Basics.testing.expect(!lock.tryAcquireRead());
    try Basics.testing.expect(!lock.tryAcquireWrite());
    lock.releaseWrite();
}

test "mutex" {
    var mutex = Mutex.init();

    mutex.acquire();
    try Basics.testing.expect(!mutex.tryAcquire());
    mutex.release();

    try Basics.testing.expect(mutex.tryAcquire());
    mutex.release();
}

test "semaphore" {
    var sem = Semaphore.init(2);

    try Basics.testing.expect(sem.tryWait());
    try Basics.testing.expectEqual(@as(i64, 1), sem.getCount());

    try Basics.testing.expect(sem.tryWait());
    try Basics.testing.expectEqual(@as(i64, 0), sem.getCount());

    try Basics.testing.expect(!sem.tryWait());

    sem.signal();
    try Basics.testing.expectEqual(@as(i64, 1), sem.getCount());
    try Basics.testing.expect(sem.tryWait());
}

test "once" {
    var once = Once.init();
    var counter: u32 = 0;

    const increment = struct {
        fn func(c: *u32) void {
            c.* += 1;
        }
    }.func;

    once.call(increment, .{&counter});
    once.call(increment, .{&counter});
    once.call(increment, .{&counter});

    try Basics.testing.expectEqual(@as(u32, 1), counter);
    try Basics.testing.expect(once.isCalled());
}

test "barrier" {
    var barrier = SyncBarrier.init(1);
    barrier.wait(); // Should not block with single thread
}

test "wait queue" {
    var wq = WaitQueue.init();
    try Basics.testing.expectEqual(@as(u32, 0), wq.getState());

    wq.setState(42);
    try Basics.testing.expectEqual(@as(u32, 42), wq.getState());

    wq.wake();
    try Basics.testing.expectEqual(@as(u32, 43), wq.getState());
}
