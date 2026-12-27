// Home Programming Language - ARM Generic Interrupt Controller (GIC)
// GICv2 implementation for Raspberry Pi and other ARM64 systems

const builtin = @import("builtin");
const Basics = @import("basics");
const sync = @import("../sync.zig");
const kheap = @import("../kheap.zig");

inline fn mmioBarrier() void {
    if (comptime builtin.cpu.arch == .aarch64) {
        asm volatile ("dsb sy\nisb" ::: .{ .memory = true });
    } else {
        asm volatile ("" ::: .{ .memory = true });
    }
}

// ============================================================================
// GIC Distributor Registers (GICD)
// Note: volatile qualification lives on the *volatile GicdRegs MMIO pointer.
// ============================================================================

pub const GicdRegs = extern struct {
    ctlr: u32, // Distributor Control Register
    typer: u32, // Interrupt Controller Type Register
    iidr: u32, // Distributor Implementer Identification Register
    reserved1: [29]u32,
    igroupr: [32]u32, // Interrupt Group Registers
    isenabler: [32]u32, // Interrupt Set-Enable Registers
    icenabler: [32]u32, // Interrupt Clear-Enable Registers
    ispendr: [32]u32, // Interrupt Set-Pending Registers
    icpendr: [32]u32, // Interrupt Clear-Pending Registers
    isactiver: [32]u32, // Interrupt Set-Active Registers
    icactiver: [32]u32, // Interrupt Clear-Active Registers
    ipriorityr: [255]u32, // Interrupt Priority Registers (up to 1020 IRQs)
    reserved2: u32,
    itargetsr: [255]u32, // Interrupt Processor Targets Registers
    reserved3: u32,
    icfgr: [64]u32, // Interrupt Configuration Registers
};

// ============================================================================
// GIC CPU Interface Registers (GICC)
// ============================================================================

pub const GiccRegs = extern struct {
    ctlr: u32, // CPU Interface Control Register
    pmr: u32, // Interrupt Priority Mask Register
    bpr: u32, // Binary Point Register
    iar: u32, // Interrupt Acknowledge Register
    eoir: u32, // End of Interrupt Register
    rpr: u32, // Running Priority Register
    hppir: u32, // Highest Priority Pending Interrupt Register
    abpr: u32, // Aliased Binary Point Register
    aiar: u32, // Aliased Interrupt Acknowledge Register
    aeoir: u32, // Aliased End of Interrupt Register
    ahppir: u32, // Aliased Highest Priority Pending Interrupt Register
    reserved1: [41]u32,
    apr: [4]u32, // Active Priorities Registers
    nsapr: [4]u32, // Non-secure Active Priorities Registers
    reserved2: [3]u32,
    iidr: u32, // CPU Interface Identification Register
    reserved3: [960]u32,
    dir: u32, // Deactivate Interrupt Register
};

// GIC base addresses for Raspberry Pi 3/4
pub const BCM2835_GIC_DIST_BASE = 0x3F00B000; // Raspberry Pi 3
pub const BCM2835_GIC_CPU_BASE = 0x3F00C000;

pub const BCM2711_GIC_DIST_BASE = 0xFF841000; // Raspberry Pi 4
pub const BCM2711_GIC_CPU_BASE = 0xFF842000;

// ============================================================================
// GIC Constants
// ============================================================================

pub const MAX_INTERRUPTS = 1024;
pub const SPI_OFFSET = 32; // Shared Peripheral Interrupts start at 32

// Distributor Control Register bits
pub const GICD_CTLR_ENABLE = 1 << 0;

// CPU Interface Control Register bits
pub const GICC_CTLR_ENABLE = 1 << 0;

// Priority values (lower = higher priority)
pub const PRIORITY_HIGHEST = 0x00;
pub const PRIORITY_HIGH = 0x40;
pub const PRIORITY_NORMAL = 0x80;
pub const PRIORITY_LOW = 0xC0;
pub const PRIORITY_LOWEST = 0xFF;

// ============================================================================
// GIC Driver
// ============================================================================

pub const GicDriver = struct {
    dist: *volatile GicdRegs,
    cpu: *volatile GiccRegs,
    num_interrupts: u32,
    lock: sync.IrqSpinlock,
    allocator: Basics.Allocator,

    pub fn init(allocator: Basics.Allocator, dist_base: u64, cpu_base: u64) !*GicDriver {
        if (dist_base == 0 or cpu_base == 0) {
            return error.InvalidAddress;
        }

        const gic = try allocator.create(GicDriver);

        gic.dist = @ptrFromInt(dist_base);
        gic.cpu = @ptrFromInt(cpu_base);
        gic.lock = sync.IrqSpinlock.init();
        gic.allocator = allocator;

        // Read number of supported interrupts, clamped to GICv2 architectural max (1020)
        // so ipriorityr/itargetsr [255]u32 accesses can never go out of bounds.
        const typer = gic.dist.typer;
        mmioBarrier();
        const raw_count = ((typer & 0x1F) + 1) * 32;
        gic.num_interrupts = @min(raw_count, 1020);

        return gic;
    }

    pub fn deinit(self: *GicDriver) void {
        self.allocator.destroy(self);
    }

    pub fn initDistributor(self: *GicDriver) void {
        const saved_irq = self.lock.acquire();
        defer self.lock.release(saved_irq);

        // Disable distributor
        self.dist.ctlr = 0;
        mmioBarrier();

        // Disable all interrupts
        var i: u32 = 0;
        const word_count = (self.num_interrupts + 31) / 32;
        while (i < word_count and i < 32) : (i += 1) {
            self.dist.icenabler[i] = 0xFFFFFFFF;
            self.dist.icpendr[i] = 0xFFFFFFFF;
            self.dist.icactiver[i] = 0xFFFFFFFF;
        }

        // Set all interrupts to lowest priority
        const prio_words = self.num_interrupts / 4;
        i = 0;
        while (i < prio_words and i < 255) : (i += 1) {
            self.dist.ipriorityr[i] = 0xA0A0A0A0;
        }

        // Set all SPIs to target the boot CPU's actual GIC interface mask
        const cpu_mask: u32 = self.dist.itargetsr[0] & 0xFF;
        const effective_mask: u32 = if (cpu_mask != 0) cpu_mask else 0x01;
        const target_word: u32 = effective_mask * 0x01010101;
        i = 8; // Start at SPI offset / 4
        while (i < prio_words and i < 255) : (i += 1) {
            self.dist.itargetsr[i] = target_word;
        }

        // Configure all interrupts as level-sensitive
        const cfg_words = (self.num_interrupts + 15) / 16;
        i = 0;
        while (i < cfg_words and i < 64) : (i += 1) {
            self.dist.icfgr[i] = 0;
        }

        // Enable distributor
        self.dist.ctlr = GICD_CTLR_ENABLE;
        mmioBarrier();
    }

    pub fn initCpuInterface(self: *GicDriver) void {
        const saved_irq = self.lock.acquire();
        defer self.lock.release(saved_irq);

        // Set priority mask to allow all priorities
        self.cpu.pmr = 0xFF;

        // Set binary point to 0 (no grouping)
        self.cpu.bpr = 0;

        // Enable CPU interface
        self.cpu.ctlr = GICC_CTLR_ENABLE;
        mmioBarrier();
    }

    pub fn enableInterrupt(self: *GicDriver, irq: u32) void {
        if (irq >= self.num_interrupts) return;

        const saved_irq = self.lock.acquire();
        defer self.lock.release(saved_irq);

        const reg_index = irq / 32;
        const bit_offset: u5 = @intCast(irq % 32);

        self.dist.isenabler[reg_index] = @as(u32, 1) << bit_offset;
        mmioBarrier();
    }

    pub fn disableInterrupt(self: *GicDriver, irq: u32) void {
        if (irq >= self.num_interrupts) return;

        const saved_irq = self.lock.acquire();
        defer self.lock.release(saved_irq);

        const reg_index = irq / 32;
        const bit_offset: u5 = @intCast(irq % 32);

        self.dist.icenabler[reg_index] = @as(u32, 1) << bit_offset;
        mmioBarrier();
    }

    pub fn setPriority(self: *GicDriver, irq: u32, priority: u8) void {
        if (irq >= self.num_interrupts) return;

        const reg_index = irq / 4;
        if (reg_index >= 255) return;
        const byte_offset: u5 = @intCast((irq % 4) * 8);

        const saved_irq = self.lock.acquire();
        defer self.lock.release(saved_irq);

        var val = self.dist.ipriorityr[reg_index];
        val &= ~(@as(u32, 0xFF) << byte_offset);
        val |= @as(u32, priority) << byte_offset;
        self.dist.ipriorityr[reg_index] = val;
        mmioBarrier();
    }

    pub fn setTarget(self: *GicDriver, irq: u32, cpu_mask: u8) void {
        if (irq < SPI_OFFSET or irq >= self.num_interrupts) return;

        const reg_index = irq / 4;
        if (reg_index >= 255) return;
        const byte_offset: u5 = @intCast((irq % 4) * 8);

        const saved_irq = self.lock.acquire();
        defer self.lock.release(saved_irq);

        var val = self.dist.itargetsr[reg_index];
        val &= ~(@as(u32, 0xFF) << byte_offset);
        val |= @as(u32, cpu_mask) << byte_offset;
        self.dist.itargetsr[reg_index] = val;
        mmioBarrier();
    }

    pub fn acknowledgeInterrupt(self: *GicDriver) u32 {
        const iar = self.cpu.iar;
        mmioBarrier();
        return iar;
    }

    pub fn endOfInterrupt(self: *GicDriver, irq: u32) void {
        mmioBarrier();
        self.cpu.eoir = irq;
        mmioBarrier();
    }

    pub fn isPending(self: *GicDriver, irq: u32) bool {
        if (irq >= self.num_interrupts) return false;

        const reg_index = irq / 32;
        const bit_offset: u5 = @intCast(irq % 32);

        return (self.dist.ispendr[reg_index] & (@as(u32, 1) << bit_offset)) != 0;
    }

    pub fn clearPending(self: *GicDriver, irq: u32) void {
        if (irq >= self.num_interrupts) return;

        const saved_irq = self.lock.acquire();
        defer self.lock.release(saved_irq);

        const reg_index = irq / 32;
        const bit_offset: u5 = @intCast(irq % 32);

        self.dist.icpendr[reg_index] = @as(u32, 1) << bit_offset;
        mmioBarrier();
    }

    pub fn configureEdgeTriggered(self: *GicDriver, irq: u32) void {
        if (irq >= self.num_interrupts) return;

        const reg_index = irq / 16;
        if (reg_index >= 64) return;
        const bit_offset: u5 = @intCast((irq % 16) * 2 + 1);

        const saved_irq = self.lock.acquire();
        defer self.lock.release(saved_irq);

        self.dist.icfgr[reg_index] |= @as(u32, 1) << bit_offset;
        mmioBarrier();
    }

    pub fn configureLevelSensitive(self: *GicDriver, irq: u32) void {
        if (irq >= self.num_interrupts) return;

        const reg_index = irq / 16;
        if (reg_index >= 64) return;
        const bit_offset: u5 = @intCast((irq % 16) * 2 + 1);

        const saved_irq = self.lock.acquire();
        defer self.lock.release(saved_irq);

        self.dist.icfgr[reg_index] &= ~(@as(u32, 1) << bit_offset);
        mmioBarrier();
    }
};

// ============================================================================
// Common Raspberry Pi Interrupts
// ============================================================================

pub const RaspberryPiIRQ = struct {
    // GICv2 INTIDs (32 + SPI) for BCM2711 (Raspberry Pi 4)
    // System Timer interrupts (SPI 64..67)
    pub const TIMER0 = 96;
    pub const TIMER1 = 97;
    pub const TIMER2 = 98;
    pub const TIMER3 = 99;

    // UART interrupts (PL011 UART0 = SPI 121 -> 153; AUX/Mini-UART1 = SPI 93 -> 125)
    pub const UART0 = 153;
    pub const UART1 = 125;

    // I2C interrupts (SPI 117 -> 149)
    pub const I2C0 = 149;
    pub const I2C1 = 149;
    pub const I2C2 = 149;

    // SPI interrupts (SPI 118 -> 150)
    pub const SPI0 = 150;
    pub const SPI1 = 125; // Shared AUX interrupt
    pub const SPI2 = 125; // Shared AUX interrupt

    // GPIO interrupts (SPI 113..116 -> 145..148)
    pub const GPIO0 = 145;
    pub const GPIO1 = 146;
    pub const GPIO2 = 147;
    pub const GPIO3 = 148;

    // USB interrupt (SPI 73 -> 105)
    pub const USB = 105;

    // DMA interrupts (SPI 80..83 -> 112..115)
    pub const DMA0 = 112;
    pub const DMA1 = 113;
    pub const DMA2 = 114;
    pub const DMA3 = 115;
};

// ============================================================================
// Helper Functions
// ============================================================================

/// Initialize GIC for Raspberry Pi 3
pub fn initRaspberryPi3() !*GicDriver {
    const gic = try GicDriver.init(kheap.allocator(), BCM2835_GIC_DIST_BASE, BCM2835_GIC_CPU_BASE);
    gic.initDistributor();
    gic.initCpuInterface();
    return gic;
}

/// Initialize GIC for Raspberry Pi 4
pub fn initRaspberryPi4() !*GicDriver {
    const gic = try GicDriver.init(kheap.allocator(), BCM2711_GIC_DIST_BASE, BCM2711_GIC_CPU_BASE);
    gic.initDistributor();
    gic.initCpuInterface();
    return gic;
}

// ============================================================================
// Tests
// ============================================================================

test "GIC register offsets" {
    try Basics.testing.expectEqual(@as(usize, 0x000), @offsetOf(GicdRegs, "ctlr"));
    try Basics.testing.expectEqual(@as(usize, 0x100), @offsetOf(GicdRegs, "isenabler"));
    try Basics.testing.expectEqual(@as(usize, 0x400), @offsetOf(GicdRegs, "ipriorityr"));
}

test "GIC constants" {
    try Basics.testing.expectEqual(@as(u32, 32), SPI_OFFSET);
    try Basics.testing.expectEqual(@as(u8, 0x00), PRIORITY_HIGHEST);
}
