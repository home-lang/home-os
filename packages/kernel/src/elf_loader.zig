// Home Programming Language - Complete ELF Loader
// Full ELF64 loading with memory mapping and segment loading

const Basics = @import("basics");
const process = @import("process.zig");
const memory = @import("memory.zig");
const paging = @import("paging.zig");
const exec = @import("exec.zig");

// ============================================================================
// Physical Page Allocator
// ============================================================================

/// Global physical page allocator (initialized by kernel)
var global_page_allocator: ?*memory.PageAllocator = null;

pub fn initPageAllocator(allocator: *memory.PageAllocator) void {
    global_page_allocator = allocator;
}

fn allocPhysicalPage() !memory.PhysicalAddress {
    if (global_page_allocator) |alloc| {
        return try alloc.allocPage();
    }
    return try memory.allocateFrame();
}

fn freePhysicalPage(addr: memory.PhysicalAddress) void {
    if (global_page_allocator) |alloc| {
        alloc.freePage(addr);
        return;
    }
    memory.freeFrame(addr);
}

// ============================================================================
// Page Mapping Operations
// ============================================================================

/// Map a physical page to a virtual address
pub fn mapPage(
    page_mapper: *paging.PageMapper,
    virt_addr: memory.VirtualAddress,
    phys_addr: memory.PhysicalAddress,
    flags: struct {
        writable: bool = false,
        user: bool = false,
        no_execute: bool = false,
    },
) !void {
    const aligned_virt = memory.alignDown(virt_addr);
    const aligned_phys = memory.alignDown(phys_addr);

    const page_flags = paging.PageFlags.new(aligned_phys, .{
        .writable = flags.writable,
        .user = flags.user,
        .no_execute = flags.no_execute,
    });

    try page_mapper.mapPage(aligned_virt, aligned_phys, page_flags);
}

/// Unmap a page and optionally free it
pub fn unmapPage(
    page_mapper: *paging.PageMapper,
    virt_addr: memory.VirtualAddress,
    free_physical: bool,
) !void {
    const aligned_virt = memory.alignDown(virt_addr);

    if (free_physical) {
        const flags = try page_mapper.getPageFlags(aligned_virt);
        if (flags.present) {
            const phys_addr = flags.getAddress();
            freePhysicalPage(phys_addr);
        }
    }

    try page_mapper.unmapPage(aligned_virt);
}

/// Copy data to mapped physical page
fn copyToPage(phys_addr: memory.PhysicalAddress, offset: usize, data: []const u8) void {
    const page_ptr: [*]u8 = @ptrFromInt(phys_addr);
    const dest = page_ptr[offset..offset + data.len];
    @memcpy(dest, data);
}

/// Zero-fill a range in physical memory
fn zeroPage(phys_addr: memory.PhysicalAddress, offset: usize, size: usize) void {
    const page_ptr: [*]u8 = @ptrFromInt(phys_addr);
    const dest = page_ptr[offset..offset + size];
    @memset(dest, 0);
}

// ============================================================================
// Complete ELF Segment Loader
// ============================================================================

/// User-space virtual address limit (canonical low half on x86-64)
const USER_SPACE_END: u64 = 0x0000_7FFF_FFFF_FFFF;

pub const SegmentLoader = struct {
    /// Load an ELF segment with full memory allocation and mapping
    pub fn loadSegment(
        page_mapper: *paging.PageMapper,
        allocator: Basics.Allocator,
        phdr: *const exec.Elf64_Phdr,
        elf_data: []const u8,
    ) !void {
        const vaddr = phdr.p_vaddr;
        const memsz = phdr.p_memsz;
        const filesz = phdr.p_filesz;
        const offset = phdr.p_offset;
        const flags = phdr.p_flags;

        // Reject invalid file/memory sizes and overflow
        if (filesz > memsz) {
            return error.InvalidElfSegment;
        }
        if (memsz == 0) {
            return;
        }
        const file_end = Basics.math.add(u64, offset, filesz) catch return error.InvalidElfSegment;
        if (file_end > elf_data.len) {
            return error.InvalidElfSegment;
        }

        // Enforce strict user virtual address range (prevent mapping over kernel space)
        const end_addr = Basics.math.add(u64, vaddr, memsz) catch return error.InvalidElfSegment;
        if (vaddr == 0 or vaddr >= USER_SPACE_END or end_addr > USER_SPACE_END) {
            return error.InvalidElfSegment;
        }

        // Determine page permissions
        const writable = (flags & exec.PF_W) != 0;
        const executable = (flags & exec.PF_X) != 0;
        const user = true; // User-space segments

        // W^X enforcement
        if (writable and executable) {
            return error.WriteAndExecuteNotAllowed;
        }

        // Calculate page-aligned range safely
        const page_size: u64 = memory.PAGE_SIZE;
        const start_page = memory.alignDown(vaddr);
        const end_page = memory.alignUp(end_addr);
        if (end_page < end_addr or end_page > USER_SPACE_END + 1) {
            return error.InvalidElfSegment;
        }
        const num_pages = (end_page - start_page) / page_size;

        // Allocate and map pages (rollback already-mapped pages if any page fails mid-segment)
        var page_addr = start_page;
        var file_offset = offset;
        var bytes_remaining = filesz;
        var mem_remaining = memsz;
        var page_idx: usize = 0;

        errdefer {
            var rb_idx: usize = 0;
            while (rb_idx < page_idx) : (rb_idx += 1) {
                const rb_addr = start_page + (rb_idx * page_size);
                if (page_mapper.translate(rb_addr)) |rb_phys| {
                    page_mapper.unmap(rb_addr) catch {};
                    freePhysicalPage(rb_phys & ~(page_size - 1));
                } else |_| {
                    page_mapper.unmap(rb_addr) catch {};
                }
            }
        }

        while (page_idx < num_pages) : (page_idx += 1) {
            // Reject overlapping PT_LOAD segments targeting an already-mapped virtual page
            if (page_mapper.getPageFlags(page_addr)) |existing| {
                if (existing.present) {
                    return error.OverlappingSegment;
                }
            } else |_| {}

            // Allocate and immediately zero physical page so leading/trailing slack cannot leak memory
            const phys_page = try allocPhysicalPage();
            errdefer freePhysicalPage(phys_page);
            zeroPage(phys_page, 0, memory.PAGE_SIZE);

            // Map page with appropriate permissions
            try mapPage(page_mapper, page_addr, phys_page, .{
                .writable = writable,
                .user = user,
                .no_execute = !executable,
            });

            // Calculate how much to copy to this page
            const page_start_offset = if (page_addr == start_page)
                vaddr - start_page
            else
                0;

            const page_available_size = page_size - page_start_offset;
            const copy_size = @min(bytes_remaining, page_available_size);
            const zero_size = @min(mem_remaining, page_available_size) - copy_size;

            // Copy file data to page
            if (copy_size > 0) {
                const segment_data = elf_data[file_offset..file_offset + copy_size];
                copyToPage(phys_page, page_start_offset, segment_data);

                file_offset += copy_size;
                bytes_remaining -= copy_size;
            }

            // Remaining BSS portion is already zeroed above; account for mem_remaining
            mem_remaining -= (copy_size + zero_size);
            page_addr += page_size;
        }

        _ = allocator; // For future use with VMA tracking
    }

    /// Load all PT_LOAD segments from ELF
    pub fn loadAllSegments(
        page_mapper: *paging.PageMapper,
        allocator: Basics.Allocator,
        elf_data: []const u8,
    ) !u64 {
        // Parse ELF header safely into an aligned local struct
        if (elf_data.len < @sizeOf(exec.Elf64_Ehdr)) {
            return error.InvalidElf;
        }

        var ehdr: exec.Elf64_Ehdr = undefined;
        @memcpy(Basics.mem.asBytes(&ehdr), elf_data[0..@sizeOf(exec.Elf64_Ehdr)]);

        // Verify ELF magic
        if (!Basics.mem.eql(u8, ehdr.e_ident[0..4], &exec.ELF_MAGIC)) {
            return error.InvalidElfMagic;
        }

        // Verify 64-bit
        if (ehdr.e_ident[4] != 2) {
            return error.Not64BitElf;
        }

        // Validate entry point stays inside user space
        if (ehdr.e_entry == 0 or ehdr.e_entry >= USER_SPACE_END) {
            return error.InvalidElf;
        }

        // Get program headers with overflow-safe bounds checks
        const ph_offset = ehdr.e_phoff;
        const ph_num: usize = ehdr.e_phnum;
        const ph_size: usize = ehdr.e_phentsize;

        if (ph_num > 0 and ph_size < @sizeOf(exec.Elf64_Phdr)) {
            return error.InvalidProgramHeader;
        }
        const ph_table_bytes = Basics.math.mul(u64, @as(u64, ph_num), @as(u64, ph_size)) catch {
            return error.InvalidProgramHeader;
        };
        const ph_table_end = Basics.math.add(u64, ph_offset, ph_table_bytes) catch {
            return error.InvalidProgramHeader;
        };
        if (ph_table_end > elf_data.len) {
            return error.InvalidProgramHeader;
        }

        // Load each PT_LOAD segment
        var i: usize = 0;
        while (i < ph_num) : (i += 1) {
            const ph_start: usize = @intCast(ph_offset + (@as(u64, i) * @as(u64, ph_size)));
            var phdr: exec.Elf64_Phdr = undefined;
            @memcpy(Basics.mem.asBytes(&phdr), elf_data[ph_start..][0..@sizeOf(exec.Elf64_Phdr)]);

            if (phdr.p_type == exec.PT_LOAD) {
                try loadSegment(page_mapper, allocator, &phdr, elf_data);
            }
        }

        return ehdr.e_entry;
    }
};

// ============================================================================
// Stack Setup with Actual Memory Allocation
// ============================================================================

pub const StackSetup = struct {
    /// Setup program stack with arguments and environment
    pub fn setupStack(
        page_mapper: *paging.PageMapper,
        allocator: Basics.Allocator,
        stack_base: u64,
        args: []const []const u8,
        envp: []const []const u8,
    ) !u64 {
        // Enforce array and total stack size limits before touching stack memory
        if (args.len > 256 or envp.len > 256) {
            return error.TooManyArguments;
        }
        const stack_size: usize = 2 * 1024 * 1024; // 2MB default stack
        if (stack_base < stack_size or stack_base > USER_SPACE_END + 1) {
            return error.InvalidStackAddress;
        }
        const required_size = (try calculateArgSize(args, envp)) + @sizeOf(u64) + 32;
        if (required_size > stack_size - memory.PAGE_SIZE) {
            return error.ArgumentsTooLarge;
        }

        const total_pages = (stack_size + memory.PAGE_SIZE - 1) / memory.PAGE_SIZE;

        // Allocate stack pages (from high to low address), rolling back on partial OOM
        var page_addr = stack_base - memory.PAGE_SIZE;
        var i: usize = 0;
        errdefer {
            var rb: usize = 0;
            while (rb < i) : (rb += 1) {
                const rb_virt = stack_base - ((rb + 1) * memory.PAGE_SIZE);
                if (page_mapper.translate(rb_virt)) |rb_phys| {
                    page_mapper.unmap(rb_virt) catch {};
                    freePhysicalPage(rb_phys & ~@as(u64, memory.PAGE_SIZE - 1));
                } else |_| {}
            }
        }
        while (i < total_pages) : (i += 1) {
            const phys_page = try allocPhysicalPage();
            errdefer freePhysicalPage(phys_page);

            try mapPage(page_mapper, page_addr, phys_page, .{
                .writable = true,
                .user = true,
                .no_execute = true, // Stack is not executable (NX)
            });

            // Zero the page
            zeroPage(phys_page, 0, memory.PAGE_SIZE);

            page_addr -= memory.PAGE_SIZE;
        }

        _ = allocator;

        // Write strings and pointer tables via target page_mapper physical direct map
        // (never dereferencing target virtual addresses under caller's CR3)
        var string_ptr = stack_base;
        var arg_positions: [256]u64 = undefined;
        var env_positions: [256]u64 = undefined;

        var env_write_idx: usize = envp.len;
        while (env_write_idx > 0) {
            env_write_idx -= 1;
            string_ptr -= envp[env_write_idx].len + 1;
            try writeToMapped(page_mapper, string_ptr, envp[env_write_idx]);
            try writeToMapped(page_mapper, string_ptr + envp[env_write_idx].len, &[_]u8{0});
            env_positions[env_write_idx] = string_ptr;
        }

        var arg_write_idx: usize = args.len;
        while (arg_write_idx > 0) {
            arg_write_idx -= 1;
            string_ptr -= args[arg_write_idx].len + 1;
            try writeToMapped(page_mapper, string_ptr, args[arg_write_idx]);
            try writeToMapped(page_mapper, string_ptr + args[arg_write_idx].len, &[_]u8{0});
            arg_positions[arg_write_idx] = string_ptr;
        }

        // Align to 16 bytes for pointers
        string_ptr = string_ptr & ~@as(u64, 0xF);

        const total_ptrs = 1 + args.len + 1 + envp.len + 1; // argc + argv + NULL + envp + NULL
        var ptr_pos = string_ptr - (total_ptrs * @sizeOf(u64));
        ptr_pos = ptr_pos & ~@as(u64, 0xF);

        const stack_ptr = ptr_pos;

        // Write argc
        try writeU64ToMapped(page_mapper, ptr_pos, args.len);
        ptr_pos += @sizeOf(u64);

        // Write argv pointers + NULL terminator
        for (0..args.len) |arg_idx| {
            try writeU64ToMapped(page_mapper, ptr_pos, arg_positions[arg_idx]);
            ptr_pos += @sizeOf(u64);
        }
        try writeU64ToMapped(page_mapper, ptr_pos, 0);
        ptr_pos += @sizeOf(u64);

        // Write envp pointers + NULL terminator
        for (0..envp.len) |env_idx| {
            try writeU64ToMapped(page_mapper, ptr_pos, env_positions[env_idx]);
            ptr_pos += @sizeOf(u64);
        }
        try writeU64ToMapped(page_mapper, ptr_pos, 0);

        return stack_ptr;
    }

    fn writeToMapped(page_mapper: *paging.PageMapper, virt_addr: u64, data: []const u8) !void {
        var written: usize = 0;
        while (written < data.len) {
            const cur_virt = virt_addr + written;
            const page_off: usize = @intCast(cur_virt & (memory.PAGE_SIZE - 1));
            const chunk = @min(memory.PAGE_SIZE - page_off, data.len - written);
            const phys_addr = try page_mapper.translate(cur_virt & ~@as(u64, memory.PAGE_SIZE - 1));
            copyToPage(phys_addr & ~@as(u64, memory.PAGE_SIZE - 1), page_off, data[written .. written + chunk]);
            written += chunk;
        }
    }

    fn writeU64ToMapped(page_mapper: *paging.PageMapper, virt_addr: u64, value: u64) !void {
        var bytes: [8]u8 = undefined;
        Basics.mem.writeInt(u64, &bytes, value, .little);
        try writeToMapped(page_mapper, virt_addr, &bytes);
    }

    fn calculateArgSize(args: []const []const u8, envp: []const []const u8) !usize {
        var size: usize = 0;

        // Checked arithmetic to prevent integer overflow bypassing stack size limit
        const argv_bytes = try Basics.math.mul(usize, try Basics.math.add(usize, args.len, 1), @sizeOf(usize));
        size = try Basics.math.add(usize, size, argv_bytes);

        const envp_bytes = try Basics.math.mul(usize, try Basics.math.add(usize, envp.len, 1), @sizeOf(usize));
        size = try Basics.math.add(usize, size, envp_bytes);

        for (args) |arg| {
            const entry = try Basics.math.add(usize, arg.len, 1);
            size = try Basics.math.add(usize, size, entry);
        }

        for (envp) |env| {
            const entry = try Basics.math.add(usize, env.len, 1);
            size = try Basics.math.add(usize, size, entry);
        }

        const padded = try Basics.math.add(usize, size, 15);
        return padded & ~@as(usize, 15);
    }
};

// ============================================================================
// Complete Process Loading
// ============================================================================

pub const ProcessLoader = struct {
    /// Load ELF executable into process with full memory setup
    pub fn loadProcess(
        proc: *process.Process,
        allocator: Basics.Allocator,
        elf_data: []const u8,
        args: []const []const u8,
        envp: []const []const u8,
    ) !u64 {
        // Load all ELF segments
        const entry_point = try SegmentLoader.loadAllSegments(
            &proc.address_space.page_mapper,
            allocator,
            elf_data,
        );

        // Setup stack with args/env
        const stack_ptr = try StackSetup.setupStack(
            &proc.address_space.page_mapper,
            allocator,
            proc.address_space.stack_base,
            args,
            envp,
        );

        _ = stack_ptr;

        return entry_point;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "map and unmap page" {
    const testing = Basics.testing;

    // Create a mock page mapper
    var page_mapper = paging.PageMapper.init(testing.allocator) catch return;
    defer page_mapper.deinit();

    const virt_addr: u64 = 0x400000;
    const phys_addr: u64 = 0x10000;

    try mapPage(&page_mapper, virt_addr, phys_addr, .{
        .writable = false,
        .user = true,
        .no_execute = false,
    });

    // Verify mapping exists
    const flags = try page_mapper.getPageFlags(virt_addr);
    try testing.expect(flags.present);
    try testing.expectEqual(phys_addr, flags.getAddress());
}

test "calculate arg size" {
    const args = [_][]const u8{ "program", "arg1" };
    const envp = [_][]const u8{ "PATH=/bin" };

    const size = try StackSetup.calculateArgSize(&args, &envp);
    try Basics.testing.expect(size > 0);
    try Basics.testing.expect(size % 16 == 0);
}

test "W^X enforcement in segment loading" {
    const testing = Basics.testing;

    // Create ELF program header with both write and execute
    const bad_phdr = exec.Elf64_Phdr{
        .p_type = exec.PT_LOAD,
        .p_flags = exec.PF_R | exec.PF_W | exec.PF_X, // W+X violation
        .p_offset = 0,
        .p_vaddr = 0x400000,
        .p_paddr = 0,
        .p_filesz = 0x1000,
        .p_memsz = 0x1000,
        .p_align = 0x1000,
    };

    var page_mapper = paging.PageMapper.init(testing.allocator) catch return;
    defer page_mapper.deinit();

    const dummy_data = @as([0x1000]u8, @splat(0));

    const result = SegmentLoader.loadSegment(
        &page_mapper,
        testing.allocator,
        &bad_phdr,
        &dummy_data,
    );

    try testing.expectError(error.WriteAndExecuteNotAllowed, result);
}
