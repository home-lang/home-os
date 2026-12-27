// Kernel Loader
// Loads and prepares kernel for execution

const std = @import("std");
const bootloader = @import("bootloader.zig");
const secure = @import("secure.zig");

/// ELF header (simplified)
pub const ElfHeader = extern struct {
    magic: [4]u8, // 0x7F, 'E', 'L', 'F'
    class: u8, // 1 = 32-bit, 2 = 64-bit
    data: u8, // 1 = little endian, 2 = big endian
    version: u8,
    os_abi: u8,
    abi_version: u8,
    padding: [7]u8,
    type: u16,
    machine: u16,
    version2: u32,
    entry: u64,
    phoff: u64, // Program header offset
    shoff: u64, // Section header offset
    flags: u32,
    ehsize: u16,
    phentsize: u16,
    phnum: u16,
    shentsize: u16,
    shnum: u16,
    shstrndx: u16,

    pub fn isValid(self: *const ElfHeader) bool {
        return self.magic[0] == 0x7F and
            self.magic[1] == 'E' and
            self.magic[2] == 'L' and
            self.magic[3] == 'F';
    }

    pub fn is64Bit(self: *const ElfHeader) bool {
        return self.class == 2;
    }

    pub fn isLittleEndian(self: *const ElfHeader) bool {
        return self.data == 1;
    }
};

/// ELF Program Header
pub const ElfProgramHeader = extern struct {
    type: u32,
    flags: u32,
    offset: u64,
    vaddr: u64,
    paddr: u64,
    filesz: u64,
    memsz: u64,
    alignment: u64,

    pub const Type = enum(u32) {
        null = 0,
        load = 1,
        dynamic = 2,
        interp = 3,
        note = 4,
    };

    pub fn isLoadable(self: *const ElfProgramHeader) bool {
        return self.type == @intFromEnum(Type.load);
    }
};

/// Loaded kernel information
pub const LoadedKernel = struct {
    entry_point: u64,
    load_address: u64,
    size: usize,
    segments: std.ArrayList(Segment),
    allocator: std.mem.Allocator,

    pub const Segment = struct {
        virtual_addr: u64,
        physical_addr: u64,
        size: usize,
        flags: u32,
    };

    pub fn init(allocator: std.mem.Allocator) LoadedKernel {
        return .{
            .entry_point = 0,
            .load_address = 0,
            .size = 0,
            .segments = std.ArrayList(Segment).empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *LoadedKernel) void {
        self.segments.deinit(self.allocator);
    }

    pub fn addSegment(self: *LoadedKernel, segment: Segment) !void {
        try self.segments.append(self.allocator, segment);
    }
};

/// Kernel loader
pub const KernelLoader = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) KernelLoader {
        return .{
            .allocator = allocator,
        };
    }

    /// Load kernel from file
    pub fn loadKernel(self: *KernelLoader, kernel_data: []const u8) !LoadedKernel {
        var loaded = LoadedKernel.init(self.allocator);
        errdefer loaded.deinit();

        // Parse ELF header safely into aligned local struct (no unaligned @alignCast)
        if (kernel_data.len < @sizeOf(ElfHeader)) {
            return error.InvalidKernel;
        }

        var elf_header: ElfHeader = undefined;
        @memcpy(std.mem.asBytes(&elf_header), kernel_data[0..@sizeOf(ElfHeader)]);

        if (!elf_header.isValid()) {
            return error.InvalidELF;
        }

        if (!elf_header.is64Bit()) {
            return error.Only64BitSupported;
        }

        if (!elf_header.isLittleEndian()) {
            return error.UnsupportedEndianness;
        }

        // Validate ELF type (ET_EXEC=2 or ET_DYN=3) and target machine (EM_X86_64=62 or EM_AARCH64=183)
        const ET_EXEC: u16 = 2;
        const ET_DYN: u16 = 3;
        const EM_X86_64: u16 = 62;
        const EM_AARCH64: u16 = 183;
        if (elf_header.type != ET_EXEC and elf_header.type != ET_DYN) {
            return error.InvalidELF;
        }
        if (elf_header.machine != EM_X86_64 and elf_header.machine != EM_AARCH64) {
            return error.InvalidELF;
        }

        loaded.entry_point = elf_header.entry;

        // Parse program headers with strict bounds and overflow checks
        const ph_offset = elf_header.phoff;
        const ph_count: usize = elf_header.phnum;
        const ph_size: usize = elf_header.phentsize;

        if (ph_count == 0 or ph_size < @sizeOf(ElfProgramHeader)) {
            return error.InvalidELF;
        }

        var min_paddr: ?u64 = null;
        var total_size: usize = 0;
        var entry_in_segment = false;

        var i: usize = 0;
        while (i < ph_count) : (i += 1) {
            const entry_off = std.math.mul(u64, @as(u64, i), @as(u64, ph_size)) catch return error.InvalidELF;
            const ph_start_u64 = std.math.add(u64, ph_offset, entry_off) catch return error.InvalidELF;
            const ph_end_u64 = std.math.add(u64, ph_start_u64, @sizeOf(ElfProgramHeader)) catch return error.InvalidELF;
            if (ph_end_u64 > kernel_data.len) {
                return error.InvalidELF;
            }
            const ph_start: usize = @intCast(ph_start_u64);
            const ph_end: usize = @intCast(ph_end_u64);

            var ph: ElfProgramHeader = undefined;
            @memcpy(std.mem.asBytes(&ph), kernel_data[ph_start..ph_end]);

            if (ph.isLoadable()) {
                if (ph.filesz > ph.memsz) {
                    return error.InvalidELF;
                }
                const file_end = std.math.add(u64, ph.offset, ph.filesz) catch return error.InvalidELF;
                if (file_end > kernel_data.len) {
                    return error.InvalidELF;
                }
                const seg_vend = std.math.add(u64, ph.vaddr, ph.memsz) catch return error.InvalidELF;
                const seg_pend = std.math.add(u64, ph.paddr, ph.memsz) catch return error.InvalidELF;
                const seg_size = std.math.cast(usize, ph.memsz) orelse return error.InvalidELF;
                total_size = std.math.add(usize, total_size, seg_size) catch return error.InvalidELF;

                // Reject overlapping PT_LOAD physical address ranges
                for (loaded.segments.items) |existing| {
                    const ex_end = existing.physical_addr +| @as(u64, existing.size);
                    if (ph.paddr < ex_end and seg_pend > existing.physical_addr) {
                        return error.OverlappingSegments;
                    }
                }

                if (elf_header.entry >= ph.vaddr and elf_header.entry < seg_vend) {
                    entry_in_segment = true;
                }

                const segment = LoadedKernel.Segment{
                    .virtual_addr = ph.vaddr,
                    .physical_addr = ph.paddr,
                    .size = seg_size,
                    .flags = ph.flags,
                };

                try loaded.addSegment(segment);

                min_paddr = if (min_paddr) |cur| @min(cur, ph.paddr) else ph.paddr;
            }
        }

        // Require at least one PT_LOAD segment and a valid entry point inside a loadable segment
        if (loaded.segments.items.len == 0) {
            return error.InvalidELF;
        }
        if (!entry_in_segment) {
            return error.InvalidEntryPoint;
        }
        loaded.load_address = min_paddr.?;
        loaded.size = total_size;

        return loaded;
    }

    /// Verify kernel signature via SecureBootVerifier (fail-closed)
    pub fn verifySignature(
        self: *KernelLoader,
        verifier: *secure.SecureBootVerifier,
        kernel_data: []const u8,
        signature: *const secure.Signature,
    ) !bool {
        _ = self;
        return verifier.verifyBinary(kernel_data, signature);
    }
};

/// Boot protocol handoff
pub const BootProtocol = struct {
    /// Linux x86 boot_params structure (offsets aligned to Linux x86 boot protocol)
    pub const LinuxBootParams = extern struct {
        // 0x000: screen_info (64 bytes)
        screen_info: [64]u8,
        // 0x040: apm_bios_info (20 bytes)
        apm_bios_info: [20]u8,
        _pad2: [4]u8,
        // 0x058: tboot_addr
        tboot_addr: u64,
        // 0x060: ist_info (16 bytes)
        ist_info: [16]u8,
        // 0x070: acpi_rsdp_addr
        acpi_rsdp_addr: u64,
        _pad3: [8]u8,
        // 0x080: hd0_info / hd1_info (32 bytes)
        drive_info: [32]u8,
        // 0x0A0: sys_desc_table (16 bytes)
        sys_desc_table: [16]u8,
        // 0x0B0..0x1E8: olpc/ext/edid/efi/alt_mem_k/scratch/padding (312 bytes)
        _reserved_mid: [0x1E8 - 0x0B0]u8,
        // 0x1E8: e820_entries
        e820_entries: u8,
        eddbuf_entries: u8,
        edd_mbr_sig_buf_entries: u8,
        kbd_status: u8,
        secure_boot: u8,
        _pad4: [2]u8,
        sentinel: u8,
        _pad5: [1]u8,
        // 0x1F1..0x2D0: setup_header + edd_mbr_sig_buffer (223 bytes)
        _setup_header_and_pad: [0x2D0 - 0x1F1]u8,
        // 0x2D0: e820_table (128 * 20 bytes = 2560 bytes)
        e820_map: [128]E820Entry,

        pub const E820Entry = extern struct {
            addr: u64 align(1),
            size: u64 align(1),
            type: u32 align(1),
        };

        comptime {
            if (@sizeOf(E820Entry) != 20) @compileError("E820Entry must be 20 bytes");
            if (@offsetOf(LinuxBootParams, "e820_entries") != 0x1E8) @compileError("e820_entries must be at 0x1E8");
            if (@offsetOf(LinuxBootParams, "e820_map") != 0x2D0) @compileError("e820_map must be at 0x2D0");
        }
    };

    /// Multiboot information structure
    pub const MultibootInfo = extern struct {
        flags: u32,
        mem_lower: u32,
        mem_upper: u32,
        boot_device: u32,
        cmdline: u32,
        mods_count: u32,
        mods_addr: u32,
        syms: [16]u8,
        mmap_length: u32,
        mmap_addr: u32,
    };

    /// Setup boot parameters
    pub fn setupBootParams(
        allocator: std.mem.Allocator,
        kernel: *const LoadedKernel,
        cmdline: []const u8,
    ) !*LinuxBootParams {
        const params = try allocator.create(LinuxBootParams);
        @memset(std.mem.asBytes(params), 0);

        // In production, would populate with actual hardware info
        _ = kernel;
        _ = cmdline;

        return params;
    }
};

test "ELF header validation" {
    const testing = std.testing;

    // Create a valid ELF header
    var header = ElfHeader{
        .magic = [_]u8{ 0x7F, 'E', 'L', 'F' },
        .class = 2, // 64-bit
        .data = 1, // Little endian
        .version = 1,
        .os_abi = 0,
        .abi_version = 0,
        .padding = @splat(0),
        .type = 2,
        .machine = 0x3E, // x86-64
        .version2 = 1,
        .entry = 0x1000,
        .phoff = 64,
        .shoff = 0,
        .flags = 0,
        .ehsize = 64,
        .phentsize = 56,
        .phnum = 1,
        .shentsize = 64,
        .shnum = 0,
        .shstrndx = 0,
    };

    try testing.expect(header.isValid());
    try testing.expect(header.is64Bit());
    try testing.expect(header.isLittleEndian());

    // Invalid magic
    header.magic[0] = 0x00;
    try testing.expect(!header.isValid());
}

test "loaded kernel" {
    const testing = std.testing;

    var kernel = LoadedKernel.init(testing.allocator);
    defer kernel.deinit();

    kernel.entry_point = 0x100000;
    kernel.load_address = 0x100000;

    const segment = LoadedKernel.Segment{
        .virtual_addr = 0x100000,
        .physical_addr = 0x100000,
        .size = 0x1000,
        .flags = 0x7,
    };

    try kernel.addSegment(segment);

    try testing.expectEqual(@as(u64, 0x100000), kernel.entry_point);
    try testing.expectEqual(@as(usize, 1), kernel.segments.items.len);
}

test "kernel loader initialization" {
    const testing = std.testing;

    var loader = KernelLoader.init(testing.allocator);

    // Create minimal valid ELF
    var kernel_data: [1024]u8 align(@alignOf(ElfHeader)) = @splat(0);

    const header: *ElfHeader = @ptrCast(&kernel_data);
    header.magic = [_]u8{ 0x7F, 'E', 'L', 'F' };
    header.class = 2;
    header.data = 1;
    header.version = 1;
    header.entry = 0x1000;
    header.phoff = 64;
    header.phnum = 0;
    header.phentsize = 56;

    var loaded = try loader.loadKernel(&kernel_data);
    defer loaded.deinit();

    try testing.expectEqual(@as(u64, 0x1000), loaded.entry_point);
}
