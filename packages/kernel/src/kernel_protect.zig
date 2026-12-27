// Home OS Kernel - Kernel Memory Protection
// Protects kernel code and data sections with appropriate permissions

const builtin = @import("builtin");
const Basics = @import("basics");
const paging = @import("paging.zig");

/// Registered kernel PageMapper used by `protectKernelMemory`
var kernel_page_mapper: ?*paging.PageMapper = null;

pub fn setKernelPageMapper(mapper: *paging.PageMapper) void {
    kernel_page_mapper = mapper;
}

// ============================================================================
// Kernel Section Protection Flags
// ============================================================================

pub const SectionType = enum {
    /// .text section (code) - Read + Execute, no Write
    TEXT,
    /// .rodata section (read-only data) - Read only
    RODATA,
    /// .data section (initialized data) - Read + Write, no Execute
    DATA,
    /// .bss section (uninitialized data) - Read + Write, no Execute
    BSS,
};

pub const SectionPermissions = struct {
    read: bool,
    write: bool,
    execute: bool,

    pub fn fromSectionType(section_type: SectionType) SectionPermissions {
        return switch (section_type) {
            .TEXT => .{ .read = true, .write = false, .execute = true },
            .RODATA => .{ .read = true, .write = false, .execute = false },
            .DATA, .BSS => .{ .read = true, .write = true, .execute = false },
        };
    }

    pub fn toPageFlags(self: SectionPermissions) u64 {
        var flags: u64 = 0x1; // Present bit

        // Write permission (bit 1)
        if (self.write) {
            flags |= 0x2;
        }

        // User/Supervisor (bit 2) - always supervisor (0) for kernel
        // flags |= 0x0;

        // No Execute (NX bit, bit 63)
        if (!self.execute) {
            flags |= (1 << 63);
        }

        return flags;
    }
};

// ============================================================================
// Kernel Section Definitions
// ============================================================================

/// Kernel section descriptor
pub const KernelSection = struct {
    name: []const u8,
    section_type: SectionType,
    start_addr: u64,
    end_addr: u64,

    pub fn size(self: *const KernelSection) u64 {
        return self.end_addr - self.start_addr;
    }

    pub fn pageCount(self: *const KernelSection) u64 {
        const PAGE_SIZE = 4096;
        return (self.size() + PAGE_SIZE - 1) / PAGE_SIZE;
    }
};

// External symbols from linker script
extern const __text_start: u8;
extern const __text_end: u8;
extern const __rodata_start: u8;
extern const __rodata_end: u8;
extern const __data_start: u8;
extern const __data_end: u8;
extern const __bss_start: u8;
extern const __bss_end: u8;

/// Get kernel section definitions from real linker script symbols
pub fn getKernelSections() [4]KernelSection {
    return [4]KernelSection{
        .{
            .name = ".text",
            .section_type = .TEXT,
            .start_addr = @intFromPtr(&__text_start),
            .end_addr = @intFromPtr(&__text_end),
        },
        .{
            .name = ".rodata",
            .section_type = .RODATA,
            .start_addr = @intFromPtr(&__rodata_start),
            .end_addr = @intFromPtr(&__rodata_end),
        },
        .{
            .name = ".data",
            .section_type = .DATA,
            .start_addr = @intFromPtr(&__data_start),
            .end_addr = @intFromPtr(&__data_end),
        },
        .{
            .name = ".bss",
            .section_type = .BSS,
            .start_addr = @intFromPtr(&__bss_start),
            .end_addr = @intFromPtr(&__bss_end),
        },
    };
}

// ============================================================================
// CPU Feature Detection
// ============================================================================

/// Check if CPU supports NX bit (No-Execute)
pub fn hasNxSupport() bool {
    if (builtin.cpu.arch != .x86_64) return false;

    // Verify extended CPUID leaf 0x80000001 is supported
    var max_ext: u32 = 0x80000000;
    var ebx_tmp: u32 = undefined;
    var ecx_tmp: u32 = undefined;
    var edx_tmp: u32 = undefined;
    asm volatile (
        \\cpuid
        : [eax] "={eax}" (max_ext),
          [ebx] "={ebx}" (ebx_tmp),
          [ecx] "={ecx}" (ecx_tmp),
          [edx] "={edx}" (edx_tmp),
        : [eax_in] "{eax}" (max_ext),
    );
    if (max_ext < 0x80000001) return false;

    var eax: u32 = 0x80000001;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;

    asm volatile (
        \\cpuid
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [eax_in] "{eax}" (eax),
    );

    // NX bit is bit 20 of EDX
    return (edx & (1 << 20)) != 0;
}

fn hasLeaf7() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    var max_leaf: u32 = 0;
    var ebx_tmp: u32 = undefined;
    var ecx_tmp: u32 = undefined;
    var edx_tmp: u32 = undefined;
    asm volatile (
        \\cpuid
        : [eax] "={eax}" (max_leaf),
          [ebx] "={ebx}" (ebx_tmp),
          [ecx] "={ecx}" (ecx_tmp),
          [edx] "={edx}" (edx_tmp),
        : [eax_in] "{eax}" (max_leaf),
    );
    return max_leaf >= 7;
}

/// Check if CPU supports SMEP (Supervisor Mode Execution Prevention)
pub fn hasSmepSupport() bool {
    if (!hasLeaf7()) return false;

    var eax: u32 = 0x7;
    var ebx: u32 = undefined;
    var ecx: u32 = 0;
    var edx: u32 = undefined;

    asm volatile (
        \\cpuid
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [eax_in] "{eax}" (eax),
          [ecx_in] "{ecx}" (ecx),
    );

    // SMEP is bit 7 of EBX
    return (ebx & (1 << 7)) != 0;
}

/// Check if CPU supports SMAP (Supervisor Mode Access Prevention)
pub fn hasSmapSupport() bool {
    if (!hasLeaf7()) return false;

    var eax: u32 = 0x7;
    var ebx: u32 = undefined;
    var ecx: u32 = 0;
    var edx: u32 = undefined;

    asm volatile (
        \\cpuid
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [eax_in] "{eax}" (eax),
          [ecx_in] "{ecx}" (ecx),
    );

    // SMAP is bit 20 of EBX
    return (ebx & (1 << 20)) != 0;
}

// ============================================================================
// CPU Feature Enablement
// ============================================================================

/// Enable NX bit in EFER (Extended Feature Enable Register)
pub fn enableNx() void {
    if (builtin.cpu.arch != .x86_64) return;
    const MSR_EFER: u32 = 0xC0000080;
    const EFER_NXE: u64 = 1 << 11; // NX Enable bit

    var eax: u32 = undefined;
    var edx: u32 = undefined;

    asm volatile (
        \\rdmsr
        : [eax] "={eax}" (eax),
          [edx] "={edx}" (edx),
        : [msr] "{ecx}" (MSR_EFER),
    );

    var efer: u64 = (@as(u64, edx) << 32) | @as(u64, eax);
    efer |= EFER_NXE;

    eax = @truncate(efer);
    edx = @truncate(efer >> 32);

    asm volatile (
        \\wrmsr
        :
        : [msr] "{ecx}" (MSR_EFER),
          [eax] "{eax}" (eax),
          [edx] "{edx}" (edx),
    );
}

/// Enable SMEP in CR4
pub fn enableSmep() void {
    if (builtin.cpu.arch != .x86_64) return;
    const CR4_SMEP: u64 = 1 << 20;

    var cr4: u64 = undefined;

    asm volatile (
        \\mov %%cr4, %[cr4]
        : [cr4] "=r" (cr4),
    );

    cr4 |= CR4_SMEP;

    asm volatile (
        \\mov %[cr4], %%cr4
        :
        : [cr4] "r" (cr4),
    );
}

/// Track whether CR4.SMAP has been enabled so usercopy brackets can issue stac/clac
var smap_enabled: bool = false;
var usercopy_active: @import("atomic.zig").AtomicU32 = @import("atomic.zig").AtomicU32.init(0);
var usercopy_faulted: @import("atomic.zig").AtomicBool = @import("atomic.zig").AtomicBool.init(false);

/// Enable SMAP in CR4
pub fn enableSmap() void {
    if (comptime builtin.cpu.arch != .x86_64) return;
    const CR4_SMAP: u64 = 1 << 21;

    var cr4: u64 = undefined;

    asm volatile (
        \\mov %%cr4, %[cr4]
        : [cr4] "=r" (cr4),
    );

    cr4 |= CR4_SMAP;

    asm volatile (
        \\mov %[cr4], %%cr4
        :
        : [cr4] "r" (cr4),
    );
    smap_enabled = true;
}

pub fn isSmapEnabled() bool {
    return smap_enabled;
}

/// Temporarily allow supervisor access to user pages (SMAP `stac`) and arm usercopy fault fixup
pub inline fn beginUsercopy() void {
    usercopy_faulted.store(false, .Release);
    _ = usercopy_active.fetchAdd(1, .AcqRel);
    if (comptime builtin.cpu.arch == .x86_64) {
        if (smap_enabled) {
            asm volatile ("stac" ::: .{ .cc = true, .memory = true });
        }
    }
}

/// Re-enable SMAP protection (`clac`) and disarm usercopy fault fixup
pub inline fn endUsercopy() void {
    if (comptime builtin.cpu.arch == .x86_64) {
        if (smap_enabled) {
            asm volatile ("clac" ::: .{ .cc = true, .memory = true });
        }
    }
    _ = usercopy_active.fetchSub(1, .AcqRel);
}

/// Called by the page-fault handler to check/record a fault during an active usercopy
pub fn handleUsercopyFault() bool {
    if (usercopy_active.load(.Acquire) > 0) {
        usercopy_faulted.store(true, .Release);
        return true;
    }
    return false;
}

/// Consume and clear the usercopy fault indicator
pub fn consumeUsercopyFault() bool {
    return usercopy_faulted.swap(false, .AcqRel);
}

// ============================================================================
// Kernel Memory Protection
// ============================================================================

/// Apply memory protection to all kernel sections
pub fn protectKernelMemory() !void {
    // Check and enable CPU features
    if (hasNxSupport()) {
        enableNx();
    }

    if (hasSmepSupport()) {
        enableSmep();
    }

    if (hasSmapSupport()) {
        enableSmap();
    }

    // Get kernel sections
    const sections = getKernelSections();

    // Apply protection to each section
    for (sections) |section| {
        try protectSection(&section);
    }
}

/// Protect a specific kernel section
fn protectSection(section: *const KernelSection) !void {
    if (section.end_addr < section.start_addr) {
        return error.InvalidSectionRange;
    }
    if (section.end_addr == section.start_addr) {
        return;
    }

    const perms = SectionPermissions.fromSectionType(section.section_type);
    const page_flags = perms.toPageFlags();

    // Calculate page range
    const PAGE_SIZE: u64 = 4096;
    const start_page = section.start_addr / PAGE_SIZE;
    const end_page = (section.end_addr + PAGE_SIZE - 1) / PAGE_SIZE;
    const page_count = end_page - start_page;

    const mapper = kernel_page_mapper orelse return error.NoKernelPageTable;
    const writable = (page_flags & (1 << 1)) != 0;
    const user = (page_flags & (1 << 2)) != 0;
    const no_execute = (page_flags & (1 << 63)) != 0;

    // Preserve existing PTE `.present` and `.address`; update ONLY permission bits in place
    var i: u64 = 0;
    while (i < page_count) : (i += 1) {
        const page_addr = (start_page + i) * PAGE_SIZE;
        const pte = try mapper.getEntryMut(page_addr);
        pte.writable = writable;
        pte.user = user;
        pte.no_execute = no_execute;
    }

    // Flush TLB across all CPUs so updated W^X/NX permissions take effect immediately
    paging.tlbShootdownRange(start_page * PAGE_SIZE, page_count * PAGE_SIZE);
}

// ============================================================================
// Tests
// ============================================================================

test "section permissions for TEXT" {
    const perms = SectionPermissions.fromSectionType(.TEXT);

    try Basics.testing.expect(perms.read);
    try Basics.testing.expect(!perms.write);
    try Basics.testing.expect(perms.execute);
}

test "section permissions for RODATA" {
    const perms = SectionPermissions.fromSectionType(.RODATA);

    try Basics.testing.expect(perms.read);
    try Basics.testing.expect(!perms.write);
    try Basics.testing.expect(!perms.execute);
}

test "section permissions for DATA" {
    const perms = SectionPermissions.fromSectionType(.DATA);

    try Basics.testing.expect(perms.read);
    try Basics.testing.expect(perms.write);
    try Basics.testing.expect(!perms.execute);
}

test "page flags conversion" {
    const text_perms = SectionPermissions.fromSectionType(.TEXT);
    const text_flags = text_perms.toPageFlags();

    // Should be present and not have NX bit
    try Basics.testing.expect((text_flags & 0x1) != 0); // Present
    try Basics.testing.expect((text_flags & 0x2) == 0); // Not writable
    try Basics.testing.expect((text_flags & (1 << 63)) == 0); // Execute allowed

    const data_perms = SectionPermissions.fromSectionType(.DATA);
    const data_flags = data_perms.toPageFlags();

    // Should be present, writable, and have NX bit
    try Basics.testing.expect((data_flags & 0x1) != 0); // Present
    try Basics.testing.expect((data_flags & 0x2) != 0); // Writable
    try Basics.testing.expect((data_flags & (1 << 63)) != 0); // No execute
}

test "kernel section sizes" {
    const sections = getKernelSections();

    for (sections) |section| {
        try Basics.testing.expect(section.end_addr > section.start_addr);
        try Basics.testing.expect(section.size() > 0);
        try Basics.testing.expect(section.pageCount() > 0);
    }
}

test "CPU feature detection" {
    // These tests just ensure the functions don't crash
    _ = hasNxSupport();
    _ = hasSmepSupport();
    _ = hasSmapSupport();
}
