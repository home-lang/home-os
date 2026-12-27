// Home Programming Language - SMP (Symmetric Multiprocessing) Support
// Application Processor startup and per-CPU data structures

const Basics = @import("basics");
const apic = @import("apic.zig");
const acpi = @import("acpi.zig");
const gdt = @import("gdt.zig");
const memory = @import("memory.zig");
const atomic = @import("atomic.zig");
const sync = @import("sync.zig");
const assembly = @import("asm.zig");

// ============================================================================
// Per-CPU Data Structure
// ============================================================================

pub const PerCpuData = struct {
    /// Logical CPU ID
    cpu_id: u32,
    /// Hardware Local APIC ID
    apic_id: u32,
    /// Processor ID (ACPI)
    processor_id: u8,
    /// Is this CPU online?
    online: atomic.AtomicBool,
    /// Is this the BSP?
    is_bsp: bool,
    /// CPU-local GDT
    gdt_ptr: ?*gdt.GdtDescriptor,
    /// Kernel stack for this CPU
    kernel_stack: []u8,
    /// Current thread running on this CPU
    current_thread: ?*anyopaque,
    /// CPU-local allocator
    allocator: Basics.Allocator,

    pub fn init(cpu_id: u32, apic_id: u32, processor_id: u8, is_bsp: bool, allocator: Basics.Allocator) !PerCpuData {
        // Allocate kernel stack (16KB)
        const kernel_stack = try allocator.alloc(u8, 16384);
        errdefer allocator.free(kernel_stack);

        return PerCpuData{
            .cpu_id = cpu_id,
            .apic_id = apic_id,
            .processor_id = processor_id,
            .online = atomic.AtomicBool.init(false),
            .is_bsp = is_bsp,
            .gdt_ptr = null,
            .kernel_stack = kernel_stack,
            .current_thread = null,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *PerCpuData) void {
        self.allocator.free(self.kernel_stack);
    }

    pub fn markOnline(self: *PerCpuData) void {
        self.online.store(true, .Release);
    }

    pub fn markOffline(self: *PerCpuData) void {
        self.online.store(false, .Release);
    }

    pub fn isOnline(self: *const PerCpuData) bool {
        return self.online.load(.Acquire);
    }
};

// ============================================================================
// CPU Information
// ============================================================================

pub const CpuInfo = struct {
    cpu_id: u32,
    processor_id: u8,
    apic_id: u32,
    enabled: bool,
    is_bsp: bool,
};

// ============================================================================
// SMP Context
// ============================================================================

const MAX_CPUS = 256;

pub const SmpContext = struct {
    /// Array of per-CPU data
    per_cpu_data: [MAX_CPUS]?PerCpuData,
    /// Number of detected CPUs
    cpu_count: atomic.AtomicUsize,
    /// Number of online CPUs
    online_count: atomic.AtomicUsize,
    /// BSP (Bootstrap Processor) ID
    bsp_id: u32,
    /// Lock for SMP operations
    lock: sync.Spinlock,
    /// Allocator
    allocator: Basics.Allocator,

    pub fn init(allocator: Basics.Allocator) SmpContext {
        return .{
            .per_cpu_data = @as([MAX_CPUS]?PerCpuData, @splat(null)),
            .cpu_count = atomic.AtomicUsize.init(0),
            .online_count = atomic.AtomicUsize.init(0),
            .bsp_id = 0,
            .lock = sync.Spinlock.init(),
            .allocator = allocator,
        };
    }

    /// Discover CPUs from ACPI MADT
    pub fn discoverCpus(self: *SmpContext) ![]CpuInfo {
        const madt = acpi.getMadt() orelse return error.NoMadt;

        var cpu_list = Basics.ArrayList(CpuInfo).empty;
        errdefer cpu_list.deinit(self.allocator);

        // Get BSP APIC ID
        const local_apic = apic.getLocalApic() orelse return error.NoApic;
        const bsp_apic_id = local_apic.getCpuId();

        // Parse MADT entries with strict bounds and non-zero length checks
        var offset: usize = 0;
        const entries = madt.getEntries();
        const total_size: usize = madt.getEntriesSize();
        const hdr_size = @sizeOf(acpi.MadtEntryHeader);

        while (offset + hdr_size <= total_size) {
            const header: *align(1) const acpi.MadtEntryHeader = @ptrCast(entries + offset);
            if (header.length < hdr_size or offset + header.length > total_size) {
                break;
            }

            if (header.entry_type == @intFromEnum(acpi.MadtEntryType.LocalApic)) {
                if (header.length >= @sizeOf(acpi.MadtLocalApic)) {
                    const local_apic_entry: *align(1) const acpi.MadtLocalApic = @ptrCast(header);

                    if (local_apic_entry.isEnabled()) {
                        try cpu_list.append(self.allocator, .{
                            .cpu_id = @intCast(cpu_list.items.len),
                            .processor_id = local_apic_entry.processor_id,
                            .apic_id = local_apic_entry.apic_id,
                            .enabled = true,
                            .is_bsp = local_apic_entry.apic_id == bsp_apic_id,
                        });
                    }
                }
            } else if (header.entry_type == @intFromEnum(acpi.MadtEntryType.ProcessorLocalX2Apic)) {
                if (header.length >= @sizeOf(acpi.MadtLocalX2Apic)) {
                    const x2apic_entry: *align(1) const acpi.MadtLocalX2Apic = @ptrCast(header);

                    if (x2apic_entry.isEnabled()) {
                        try cpu_list.append(self.allocator, .{
                            .cpu_id = @intCast(cpu_list.items.len),
                            .processor_id = @truncate(x2apic_entry.processor_id),
                            .apic_id = x2apic_entry.x2apic_id,
                            .enabled = true,
                            .is_bsp = x2apic_entry.x2apic_id == bsp_apic_id,
                        });
                    }
                }
            }

            offset += header.length;
        }

        return cpu_list.toOwnedSlice(self.allocator);
    }

    /// Initialize per-CPU data structures
    pub fn initPerCpuData(self: *SmpContext, cpu_info: []const CpuInfo) !void {
        self.lock.acquire();
        defer self.lock.release();

        for (cpu_info) |info| {
            if (info.cpu_id >= MAX_CPUS) continue;

            var per_cpu = try PerCpuData.init(
                info.cpu_id,
                info.apic_id,
                info.processor_id,
                info.is_bsp,
                self.allocator,
            );

            if (info.is_bsp) {
                self.bsp_id = info.cpu_id;
                per_cpu.markOnline();
                _ = self.online_count.fetchAdd(1, .Release);
            }

            // Store AFTER markOnline so stored BSP slot reflects online == true
            self.per_cpu_data[info.cpu_id] = per_cpu;
        }

        self.cpu_count.store(cpu_info.len, .Release);
    }

    /// Get per-CPU data for specific CPU
    pub fn getPerCpuData(self: *SmpContext, cpu_id: u32) ?*PerCpuData {
        if (cpu_id >= MAX_CPUS) return null;
        if (self.per_cpu_data[cpu_id]) |*data| {
            return data;
        }
        return null;
    }

    /// Find per-CPU data by hardware APIC ID (handles non-contiguous / x2APIC IDs >= 256)
    pub fn findCpuByApicId(self: *SmpContext, apic_id: u32) ?*PerCpuData {
        const count = self.cpu_count.load(.Acquire);
        var i: usize = 0;
        while (i < count and i < MAX_CPUS) : (i += 1) {
            if (self.per_cpu_data[i]) |*data| {
                if (data.apic_id == apic_id) {
                    return data;
                }
            }
        }
        return null;
    }

    /// Get current CPU's per-CPU data (maps hardware APIC ID -> logical CPU entry)
    pub fn getCurrentCpuData(self: *SmpContext) ?*PerCpuData {
        const hw_apic_id = apic.getCpuId();
        return self.findCpuByApicId(hw_apic_id);
    }

    /// Start Application Processor
    pub fn startAp(self: *SmpContext, cpu_id: u32) !void {
        const cpu_data = self.getPerCpuData(cpu_id) orelse return error.InvalidCpuId;
        if (cpu_data.is_bsp) return error.CannotStartBsp;

        const local_apic = apic.getLocalApic() orelse return error.NoApic;
        const target_apic_id = cpu_data.apic_id;

        // Send INIT IPI to hardware APIC ID
        local_apic.sendInitIpi(target_apic_id);

        // Wait 10ms using timer ticks (1 tick = 1ms)
        const timer = @import("timer.zig");
        const start_ticks = timer.getTicks();
        while (timer.getTicks() < start_ticks + 10) {
            assembly.pause();
        }

        // Send Startup IPI with trampoline address (physical 0x8000 = page 8)
        const startup_page: u8 = 0x08;
        local_apic.sendStartupIpi(target_apic_id, startup_page);

        // Wait 200us
        for (0..200_000) |_| {
            assembly.pause();
        }

        // Send second Startup IPI (as per Intel spec)
        local_apic.sendStartupIpi(target_apic_id, startup_page);

        // Wait for AP to come online (with timeout)
        var timeout: u32 = 1000;
        while (timeout > 0) : (timeout -= 1) {
            if (cpu_data.isOnline()) {
                _ = self.online_count.fetchAdd(1, .Release);
                return;
            }

            // Wait 1ms
            for (0..1_000_000) |_| {
                assembly.pause();
            }
        }

        return error.ApStartupTimeout;
    }

    /// Start all Application Processors
    pub fn startAllAps(self: *SmpContext) !void {
        const count = self.cpu_count.load(.Acquire);

        for (0..count) |i| {
            const cpu_id: u32 = @intCast(i);
            const cpu_data = self.getPerCpuData(cpu_id) orelse continue;

            if (cpu_data.is_bsp) continue;

            self.startAp(cpu_id) catch |err| {
                // Log error but continue with other CPUs
                _ = err;
                continue;
            };
        }
    }

    /// Get number of CPUs
    pub fn getCpuCount(self: *const SmpContext) usize {
        return self.cpu_count.load(.Acquire);
    }

    /// Get number of online CPUs
    pub fn getOnlineCpuCount(self: *const SmpContext) usize {
        return self.online_count.load(.Acquire);
    }

    /// Dedicated cross-CPU function call IPI vector (distinct from 0xFC halt & 0xFD TLB shootdown)
    pub const FUNCTION_IPI_VECTOR: u8 = 0xFB;

    /// Synchronized cross-CPU function call IPI state
    var ipi_lock = sync.IrqSpinlock.init();
    var pending_ipi_func_addr = atomic.AtomicUsize.init(0);
    var pending_ipi_gen = atomic.AtomicU64.init(0);
    var pending_ipi_acks = atomic.AtomicUsize.init(0);

    /// Called by remote CPUs on FUNCTION_IPI_VECTOR to execute and acknowledge cross-CPU function IPIs
    pub fn handleFunctionIpi() void {
        const gen = pending_ipi_gen.load(.Acquire);
        const func_addr = pending_ipi_func_addr.load(.Acquire);
        if (func_addr != 0 and pending_ipi_gen.load(.Acquire) == gen) {
            const func: *const fn (cpu_id: u32) void = @ptrFromInt(func_addr);
            func(getCurrentCpuId());
        }
        _ = pending_ipi_acks.fetchAdd(1, .Release);
        apic.sendEoi();
    }

    /// Execute function on all CPUs
    pub fn executeOnAllCpus(self: *SmpContext, func: *const fn (cpu_id: u32) void) void {
        const saved_irq = ipi_lock.acquire();
        defer ipi_lock.release(saved_irq);

        // Execute on current CPU first
        const current_cpu = getCurrentCpuId();
        func(current_cpu);

        const online = self.online_count.load(.Acquire);
        if (online <= 1) return;

        // Publish function pointer with release ordering and bump generation before sending IPI
        pending_ipi_acks.store(1, .Release);
        pending_ipi_func_addr.store(@intFromPtr(func), .Release);
        _ = pending_ipi_gen.fetchAdd(1, .Release);

        // Send IPI to all other CPUs using dedicated FUNCTION_IPI_VECTOR
        if (apic.getLocalApic()) |local_apic| {
            local_apic.sendIpiBroadcast(FUNCTION_IPI_VECTOR);
        }

        // Wait for all remote CPUs to acknowledge via pending_ipi_acks
        const timer = @import("timer.zig");
        const deadline = timer.getTicks() + 100; // 100ms timeout

        while (pending_ipi_acks.load(.Acquire) < online and timer.getTicks() < deadline) {
            assembly.pause();
        }

        pending_ipi_func_addr.store(0, .Release);
        _ = pending_ipi_gen.fetchAdd(1, .Release);
    }

    /// Execute function on specific CPU
    pub fn executeOnCpu(self: *SmpContext, cpu_id: u32, func: *const fn (cpu_id: u32) void) !void {
        const current_cpu = getCurrentCpuId();

        if (cpu_id == current_cpu) {
            // Execute locally
            func(cpu_id);
            return;
        }

        // Verify target CPU exists and is online
        const cpu_data = self.getPerCpuData(cpu_id) orelse return error.InvalidCpuId;
        if (!cpu_data.isOnline()) return error.CpuOffline;

        const saved_irq = ipi_lock.acquire();
        defer ipi_lock.release(saved_irq);

        // Publish function with release ordering and send targeted IPI to hardware APIC ID
        pending_ipi_acks.store(0, .Release);
        pending_ipi_func_addr.store(@intFromPtr(func), .Release);
        _ = pending_ipi_gen.fetchAdd(1, .Release);

        if (apic.getLocalApic()) |local_apic| {
            local_apic.sendIpiToCpu(cpu_data.apic_id, FUNCTION_IPI_VECTOR);
        }

        // Wait for target CPU acknowledgment
        const timer = @import("timer.zig");
        const deadline = timer.getTicks() + 100;
        while (pending_ipi_acks.load(.Acquire) == 0 and timer.getTicks() < deadline) {
            assembly.pause();
        }

        pending_ipi_func_addr.store(0, .Release);
        _ = pending_ipi_gen.fetchAdd(1, .Release);
    }
};

// ============================================================================
// Global SMP Context
// ============================================================================

var smp_context: ?SmpContext = null;
var smp_lock = sync.Spinlock.init();

/// Initialize SMP subsystem
pub fn init(allocator: Basics.Allocator) !void {
    smp_lock.acquire();
    defer smp_lock.release();

    var ctx = SmpContext.init(allocator);

    // Discover CPUs from ACPI
    const cpu_info = try ctx.discoverCpus();
    defer allocator.free(cpu_info);

    // Initialize per-CPU data
    try ctx.initPerCpuData(cpu_info);

    smp_context = ctx;
}

/// Get SMP context
pub fn getContext() ?*SmpContext {
    if (smp_context) |*ctx| {
        return ctx;
    }
    return null;
}

/// Start all Application Processors
pub fn startAllAps() !void {
    if (getContext()) |ctx| {
        try ctx.startAllAps();
    } else {
        return error.SmpNotInitialized;
    }
}

/// Get logical CPU ID for the current CPU (maps hardware APIC ID -> logical cpu_id)
pub fn getCurrentCpuId() u32 {
    if (getContext()) |ctx| {
        if (ctx.getCurrentCpuData()) |data| {
            return data.cpu_id;
        }
    }
    return 0;
}

/// Get bitmask of online logical CPUs (bits 0..63)
pub fn getOnlineCpuMask() u64 {
    var mask: u64 = 0;
    if (getContext()) |ctx| {
        const count = @min(ctx.getCpuCount(), 64);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (ctx.per_cpu_data[i]) |*data| {
                if (data.isOnline()) {
                    mask |= @as(u64, 1) << @as(u6, @intCast(i));
                }
            }
        }
    } else {
        mask = 1; // BSP only
    }
    return mask;
}

/// Get per-CPU data for current CPU
pub fn getCurrentCpuData() ?*PerCpuData {
    if (getContext()) |ctx| {
        return ctx.getCurrentCpuData();
    }
    return null;
}

/// Get number of CPUs
pub fn getCpuCount() usize {
    if (getContext()) |ctx| {
        return ctx.getCpuCount();
    }
    return 1;
}

/// Get number of online CPUs
pub fn getOnlineCpuCount() usize {
    if (getContext()) |ctx| {
        return ctx.getOnlineCpuCount();
    }
    return 1;
}

// ============================================================================
// AP Entry Point
// ============================================================================

/// Called by AP after startup
pub export fn apEntry() callconv(.c) void {
    // Enable x2APIC MSR on this AP before accessing any x2APIC MSRs (avoids #GP(0))
    if (apic.getLocalApic()) |local_apic| {
        local_apic.enableX2ApicOnCurrentCpu();
    }

    // Map hardware APIC ID -> logical per-CPU entry
    const hw_apic_id = apic.getCpuId();

    if (getContext()) |ctx| {
        if (ctx.findCpuByApicId(hw_apic_id)) |cpu_data| {
            // Mark CPU as online
            cpu_data.markOnline();

            // Initialize Local APIC for this CPU
            if (apic.getLocalApic()) |local_apic| {
                local_apic.enable(0xFF);
            }

            // Initialize per-CPU scheduler using logical cpu_id
            const sched = @import("sched.zig");
            sched.initCpu(@intCast(cpu_data.cpu_id));

            // Load per-CPU GDT
            if (cpu_data.gdt_ptr) |gdt_ptr| {
                gdt.loadGdt(gdt_ptr);
            }

            // Setup per-CPU IDT (shared IDT, reload IDTR)
            const interrupts = @import("interrupts.zig");
            const current_idt = interrupts.storeIdt();
            interrupts.loadIdt(&current_idt);

            // Enter idle loop - CPU will be scheduled work by IPIs
            while (true) {
                assembly.hlt();
            }
        }
    }
}

// ============================================================================
// CPU Hotplug
// ============================================================================

/// Bring CPU online
pub fn bringCpuOnline(cpu_id: u32) !void {
    if (getContext()) |ctx| {
        try ctx.startAp(cpu_id);
    } else {
        return error.SmpNotInitialized;
    }
}

/// Take CPU offline
pub fn takeCpuOffline(cpu_id: u32) !void {
    if (getContext()) |ctx| {
        if (ctx.getPerCpuData(cpu_id)) |cpu_data| {
            if (cpu_data.is_bsp) {
                return error.CannotOfflineBsp;
            }

            // Migrate threads away from this CPU to other online CPUs
            const sched = @import("sched.zig");
            sched.migrateThreadsFromCpu(@intCast(cpu_id));

            // Send IPI to stop the CPU (use vector 0xFC for CPU halt)
            if (apic.getLocalApic()) |local_apic| {
                local_apic.sendIpiToCpu(cpu_data.apic_id, 0xFC);
            }

            // Wait for CPU to acknowledge halt
            const timer = @import("timer.zig");
            const deadline = timer.getTicks() + 100;
            while (cpu_data.isOnline() and timer.getTicks() < deadline) {
                assembly.pause();
            }

            cpu_data.markOffline();
            _ = ctx.online_count.fetchSub(1, .Release);
        } else {
            return error.InvalidCpuId;
        }
    } else {
        return error.SmpNotInitialized;
    }
}

// ============================================================================
// Tests
// ============================================================================

test "per-CPU data" {
    const allocator = Basics.testing.allocator;

    var cpu_data = try PerCpuData.init(0, 0, 0, true, allocator);
    defer cpu_data.deinit();

    try Basics.testing.expect(!cpu_data.isOnline());
    cpu_data.markOnline();
    try Basics.testing.expect(cpu_data.isOnline());
}

test "SMP context" {
    const allocator = Basics.testing.allocator;

    var ctx = SmpContext.init(allocator);

    try Basics.testing.expectEqual(@as(usize, 0), ctx.getCpuCount());
    try Basics.testing.expectEqual(@as(usize, 0), ctx.getOnlineCpuCount());
}
