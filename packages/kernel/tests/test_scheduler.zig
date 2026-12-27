// Home OS Kernel - Scheduler Tests
// Imports real kernel sched, thread, and process modules to test run queues, priority bitmaps, and thread states.

const std = @import("std");
const Basics = @import("basics");
const kernel = @import("kernel");
const sched = kernel.sched;
const thread_mod = kernel.thread;
const process_mod = kernel.process;

test "RunQueue FIFO ordering and removal" {
    const allocator = Basics.testing.allocator;
    const proc = try process_mod.Process.create(allocator, "sched_test");
    defer proc.destroy(allocator);

    var rq = sched.RunQueue.init();
    try Basics.testing.expect(rq.isEmpty());

    const t1 = try thread_mod.Thread.create(allocator, proc, 0x1000, 0, "t1");
    defer t1.destroy();
    const t2 = try thread_mod.Thread.create(allocator, proc, 0x2000, 0, "t2");
    defer t2.destroy();
    const t3 = try thread_mod.Thread.create(allocator, proc, 0x3000, 0, "t3");
    defer t3.destroy();

    rq.enqueue(t1);
    rq.enqueue(t2);
    rq.enqueue(t3);
    try Basics.testing.expectEqual(@as(usize, 3), rq.len());
    try Basics.testing.expect(t1.in_run_queue);

    // Removing middle element preserves head->tail linkage
    rq.remove(t2);
    try Basics.testing.expectEqual(@as(usize, 2), rq.len());
    try Basics.testing.expect(!t2.in_run_queue);

    try Basics.testing.expectEqual(t1, rq.dequeue().?);
    try Basics.testing.expectEqual(t3, rq.dequeue().?);
    try Basics.testing.expect(rq.isEmpty());
    try Basics.testing.expectEqual(@as(?*thread_mod.Thread, null), rq.dequeue());
}

test "CpuScheduler priority bitmap selection and empty-bit clearing" {
    const allocator = Basics.testing.allocator;
    const proc = try process_mod.Process.create(allocator, "prio_test");
    defer proc.destroy(allocator);

    var cpu_sched = sched.CpuScheduler.init(0);

    const low = try thread_mod.Thread.create(allocator, proc, 0x1000, 0, "low");
    defer low.destroy();
    low.setPriority(.Low);

    const high = try thread_mod.Thread.create(allocator, proc, 0x2000, 0, "high");
    defer high.destroy();
    high.setPriority(.High);

    cpu_sched.addThread(low);
    cpu_sched.addThread(high);
    try Basics.testing.expectEqual(@as(usize, 2), cpu_sched.countRunnable());
    try Basics.testing.expectEqual(@as(u8, 0), low.current_cpu);
    try Basics.testing.expectEqual(@as(u8, 0), high.current_cpu);

    // Higher-priority thread must be picked first, and clearing its bit exposes the lower-priority thread
    try Basics.testing.expectEqual(high, cpu_sched.pickNext().?);
    try Basics.testing.expectEqual(low, cpu_sched.pickNext().?);
    try Basics.testing.expectEqual(@as(?*thread_mod.Thread, null), cpu_sched.pickNext());
}

test "Thread state transitions and CPU affinity bounds" {
    const allocator = Basics.testing.allocator;
    const proc = try process_mod.Process.create(allocator, "state_test");
    defer proc.destroy(allocator);

    const thr = try thread_mod.Thread.create(allocator, proc, 0x1000, 0, "worker");
    defer thr.destroy();

    thr.markReady();
    try Basics.testing.expect(thr.isRunnable());
    try Basics.testing.expect(thr.isAlive());

    thr.markBlocked();
    try Basics.testing.expect(!thr.isRunnable());

    thr.pinToCpu(3);
    try Basics.testing.expect(thr.canRunOnCpu(3));
    try Basics.testing.expect(!thr.canRunOnCpu(2));
    // Out-of-bounds CPU index (>= 64) must safely return false without panicking
    try Basics.testing.expect(!thr.canRunOnCpu(64));

    thr.markDead(42);
    try Basics.testing.expect(!thr.isAlive());
    try Basics.testing.expectEqual(@as(i32, 42), thr.exit_code);
}
