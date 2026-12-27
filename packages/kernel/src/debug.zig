// Home Programming Language - Kernel Debugger
// Stack unwinding, symbol resolution, breakpoints, GDB stub

const builtin = @import("builtin");
const Basics = @import("basics");
const sync = @import("sync.zig");
const serial = @import("serial.zig");

// ============================================================================
// Stack Frame
// ============================================================================

pub const StackFrame = struct {
    rip: u64,
    rsp: u64,
    rbp: u64,
    function_name: ?[]const u8,
    file_name: ?[]const u8,
    line_number: ?u32,

    pub fn format(
        self: StackFrame,
        writer: *@import("std").Io.Writer,
    ) @import("std").Io.Writer.Error!void {
        try writer.print("0x{x:0>16} in ", .{self.rip});

        if (self.function_name) |name| {
            try writer.print("{s}", .{name});
        } else {
            try writer.print("???", .{});
        }

        if (self.file_name) |file| {
            try writer.print(" at {s}", .{file});
            if (self.line_number) |line| {
                try writer.print(":{d}", .{line});
            }
        }
    }
};

// ============================================================================
// Stack Unwinding
// ============================================================================

pub const MAX_STACK_DEPTH = 64;

pub fn captureStackTrace(frames: []StackFrame) usize {
    var count: usize = 0;
    var rbp: u64 = 0;
    var rip: u64 = 0;

    // Get current frame pointer (arch-gated for cross-target/host builds)
    if (comptime builtin.cpu.arch == .x86_64) {
        asm volatile ("movq %%rbp, %[rbp]"
            : [rbp] "=r" (rbp),
        );
    } else if (comptime builtin.cpu.arch == .aarch64) {
        asm volatile ("mov %[rbp], x29"
            : [rbp] "=r" (rbp),
        );
    } else {
        rbp = @frameAddress();
    }

    while (count < frames.len) {
        // Validate frame pointer alignment, overflow, and kernel range before dereferencing [rbp..rbp+16)
        if (rbp == 0 or rbp < 0x1000 or (rbp & 0x7) != 0 or !isKernelAddress(rbp)) {
            break;
        }
        const frame_end = Basics.math.add(u64, rbp, 16) catch break;
        if (!isKernelAddress(frame_end - 1)) {
            break;
        }

        // Read return address
        rip = @as(*const u64, @ptrFromInt(rbp + 8)).*;
        if (rip == 0 or !isKernelAddress(rip)) {
            break;
        }

        // Resolve symbol
        const symbol = resolveSymbol(rip);

        frames[count] = .{
            .rip = rip,
            .rsp = frame_end,
            .rbp = rbp,
            .function_name = symbol.name,
            .file_name = symbol.file,
            .line_number = symbol.line,
        };

        count += 1;

        // Move to previous frame
        const next_rbp = @as(*const u64, @ptrFromInt(rbp)).*;
        if (next_rbp <= rbp) {
            break;
        }
        rbp = next_rbp;
    }

    return count;
}

pub fn printStackTrace() void {
    var frames: [MAX_STACK_DEPTH]StackFrame = undefined;
    const count = captureStackTrace(&frames);

    Basics.debug.print("Stack trace:\n", .{});
    for (frames[0..count], 0..) |frame, i| {
        Basics.debug.print("  #{d}: {f}\n", .{ i, frame });
    }
}

fn isKernelAddress(addr: u64) bool {
    // Check if address is in kernel space (high half)
    return addr >= 0xFFFF800000000000;
}

// ============================================================================
// Symbol Resolution
// ============================================================================

pub const Symbol = struct {
    address: u64,
    name: ?[]const u8,
    file: ?[]const u8,
    line: ?u32,

    pub fn init(address: u64) Symbol {
        return .{
            .address = address,
            .name = null,
            .file = null,
            .line = null,
        };
    }
};

pub const SymbolTable = struct {
    symbols: Basics.ArrayList(Symbol),
    lock: sync.RwLock,
    allocator: Basics.Allocator,

    pub fn init(allocator: Basics.Allocator) SymbolTable {
        return .{
            .symbols = Basics.ArrayList(Symbol).empty,
            .lock = sync.RwLock.init(),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *SymbolTable) void {
        for (self.symbols.items) |symbol| {
            if (symbol.name) |name| {
                self.allocator.free(name);
            }
            if (symbol.file) |file| {
                self.allocator.free(file);
            }
        }
        self.symbols.deinit(self.allocator);
    }

    pub fn addSymbol(self: *SymbolTable, address: u64, name: []const u8) !void {
        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        var symbol = Symbol.init(address);
        const duped_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(duped_name);
        symbol.name = duped_name;

        try self.symbols.append(self.allocator, symbol);
    }

    pub fn lookup(self: *SymbolTable, address: u64) ?Symbol {
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        var best_match: ?Symbol = null;
        var best_distance: u64 = Basics.math.maxInt(u64);

        for (self.symbols.items) |symbol| {
            if (symbol.address <= address) {
                const distance = address - symbol.address;
                if (distance < best_distance) {
                    best_distance = distance;
                    best_match = symbol;
                }
            }
        }

        return best_match;
    }
};

var global_symbol_table: ?SymbolTable = null;
var symbol_lock = sync.Spinlock.init();

fn getSymbolTable() *SymbolTable {
    symbol_lock.acquire();
    defer symbol_lock.release();

    if (global_symbol_table == null) {
        global_symbol_table = SymbolTable.init(Basics.heap.page_allocator);
    }

    return &global_symbol_table.?;
}

pub fn resolveSymbol(address: u64) Symbol {
    const table = getSymbolTable();
    return table.lookup(address) orelse Symbol.init(address);
}

pub fn registerSymbol(address: u64, name: []const u8) !void {
    const table = getSymbolTable();
    try table.addSymbol(address, name);
}

// ============================================================================
// Breakpoints
// ============================================================================

pub const Breakpoint = struct {
    address: u64,
    original_byte: u8,
    enabled: bool,

    pub fn init(address: u64) Breakpoint {
        return .{
            .address = address,
            .original_byte = 0,
            .enabled = false,
        };
    }
};

pub const BreakpointManager = struct {
    breakpoints: Basics.ArrayList(Breakpoint),
    lock: sync.Spinlock,
    allocator: Basics.Allocator,

    pub fn init(allocator: Basics.Allocator) BreakpointManager {
        return .{
            .breakpoints = Basics.ArrayList(Breakpoint).empty,
            .lock = sync.Spinlock.init(),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *BreakpointManager) void {
        // Disable all breakpoints before cleanup
        for (self.breakpoints.items) |*bp| {
            if (bp.enabled) {
                self.disableBreakpoint(bp);
            }
        }
        self.breakpoints.deinit(self.allocator);
    }

    pub fn setBreakpoint(self: *BreakpointManager, address: u64) !void {
        self.lock.acquire();
        defer self.lock.release();

        // Check if breakpoint already exists
        for (self.breakpoints.items) |bp| {
            if (bp.address == address) {
                return error.BreakpointExists;
            }
        }

        // Reserve list capacity BEFORE patching memory so OOM never leaves an orphaned INT3
        try self.breakpoints.ensureUnusedCapacity(self.allocator, 1);

        var bp = Breakpoint.init(address);

        // Save original byte
        const ptr = @as(*u8, @ptrFromInt(address));
        bp.original_byte = ptr.*;

        // Write INT3 instruction (0xCC)
        ptr.* = 0xCC;
        bp.enabled = true;

        self.breakpoints.appendAssumeCapacity(bp);
    }

    pub fn removeBreakpoint(self: *BreakpointManager, address: u64) !void {
        self.lock.acquire();
        defer self.lock.release();

        for (self.breakpoints.items, 0..) |*bp, i| {
            if (bp.address == address) {
                if (bp.enabled) {
                    self.disableBreakpoint(bp);
                }
                _ = self.breakpoints.orderedRemove(i);
                return;
            }
        }

        return error.BreakpointNotFound;
    }

    fn disableBreakpoint(self: *BreakpointManager, bp: *Breakpoint) void {
        _ = self;
        if (bp.enabled) {
            const ptr = @as(*u8, @ptrFromInt(bp.address));
            ptr.* = bp.original_byte;
            bp.enabled = false;
        }
    }

    pub fn handleBreakpoint(self: *BreakpointManager, address: u64) bool {
        self.lock.acquire();
        defer self.lock.release();

        for (self.breakpoints.items) |bp| {
            if (bp.address == address and bp.enabled) {
                return true;
            }
        }

        return false;
    }
};

var global_breakpoints: ?BreakpointManager = null;
var breakpoint_lock = sync.Spinlock.init();

fn getBreakpointManager() *BreakpointManager {
    breakpoint_lock.acquire();
    defer breakpoint_lock.release();

    if (global_breakpoints == null) {
        global_breakpoints = BreakpointManager.init(Basics.heap.page_allocator);
    }

    return &global_breakpoints.?;
}

pub fn setBreakpoint(address: u64) !void {
    const manager = getBreakpointManager();
    try manager.setBreakpoint(address);
}

pub fn removeBreakpoint(address: u64) !void {
    const manager = getBreakpointManager();
    try manager.removeBreakpoint(address);
}

// ============================================================================
// Memory Inspection
// ============================================================================

pub fn dumpMemory(address: u64, length: usize) void {
    Basics.debug.print("Memory dump at 0x{x:0>16}:\n", .{address});

    var offset: usize = 0;
    while (offset < length) {
        const addr = address + offset;
        const ptr = @as([*]const u8, @ptrFromInt(addr));

        // Print address
        Basics.debug.print("{x:0>16}: ", .{addr});

        // Print hex bytes
        var i: usize = 0;
        while (i < 16 and offset + i < length) : (i += 1) {
            Basics.debug.print("{x:0>2} ", .{ptr[i]});
        }

        // Pad if necessary
        while (i < 16) : (i += 1) {
            Basics.debug.print("   ", .{});
        }

        // Print ASCII representation
        Basics.debug.print(" |", .{});
        i = 0;
        while (i < 16 and offset + i < length) : (i += 1) {
            const byte = ptr[i];
            if (byte >= 32 and byte <= 126) {
                Basics.debug.print("{c}", .{byte});
            } else {
                Basics.debug.print(".", .{});
            }
        }
        Basics.debug.print("|\n", .{});

        offset += 16;
    }
}

// ============================================================================
// GDB Remote Serial Protocol Stub
// ============================================================================

pub const GdbStub = struct {
    port: *serial.SerialPort,
    enabled: bool,

    pub fn init(port: *serial.SerialPort) GdbStub {
        return .{
            .port = port,
            .enabled = false,
        };
    }

    pub fn enable(self: *GdbStub) void {
        self.enabled = true;
        self.sendPacket("S05"); // Send SIGTRAP signal
    }

    pub fn disable(self: *GdbStub) void {
        self.enabled = false;
    }

    fn sendPacket(self: *GdbStub, data: []const u8) void {
        // Calculate checksum
        var checksum: u8 = 0;
        for (data) |byte| {
            checksum +%= byte;
        }

        // Send packet: $<data>#<checksum>
        self.port.writeString("$");
        self.port.writeString(data);
        var buf: [3]u8 = undefined;
        _ = Basics.fmt.bufPrint(&buf, "#{x:0>2}", .{checksum}) catch unreachable;
        self.port.writeString(&buf);
    }

    fn receivePacket(self: *GdbStub, buffer: []u8) !usize {
        while (true) {
            var index: usize = 0;
            var computed_checksum: u8 = 0;

            // Wait for start character
            while (true) {
                const byte = self.port.readByte();
                if (byte == '$') break;
            }

            // Read until '#'
            var overflowed = false;
            while (true) {
                const byte = self.port.readByte();
                if (byte == '#') break;
                computed_checksum +%= byte;
                if (index < buffer.len) {
                    buffer[index] = byte;
                    index += 1;
                } else {
                    overflowed = true;
                }
            }

            // Read and verify 2-hex-digit checksum
            const hi = hexDigit(self.port.readByte());
            const lo = hexDigit(self.port.readByte());
            if (overflowed or hi == null or lo == null) {
                self.port.writeString("-");
                continue;
            }
            const received_checksum: u8 = (hi.? << 4) | lo.?;
            if (received_checksum != computed_checksum) {
                self.port.writeString("-");
                continue;
            }

            // Valid packet: send acknowledgment
            self.port.writeString("+");
            return index;
        }
    }

    pub fn handleException(self: *GdbStub, exception: u64, context: *anyopaque) void {
        _ = context;

        if (!self.enabled) return;

        // Send stop reply
        var buf: [32]u8 = undefined;
        const msg = Basics.fmt.bufPrint(&buf, "S{x:0>2}", .{exception}) catch return;
        self.sendPacket(msg);

        // Enter command loop
        var cmd_buf: [1024]u8 = undefined;
        while (true) {
            const len = self.receivePacket(&cmd_buf) catch continue;
            const cmd = cmd_buf[0..len];

            if (cmd.len == 0) continue;

            switch (cmd[0]) {
                'g' => self.sendRegisters(),
                'G' => self.setRegisters(cmd[1..]),
                'm' => self.readMemory(cmd[1..]),
                'M' => self.writeMemory(cmd[1..]),
                'c' => break, // Continue execution
                's' => break, // Single step
                'k' => break, // Kill
                else => self.sendPacket(""),
            }
        }
    }

    fn sendRegisters(self: *GdbStub) void {
        // Send all x86_64 general purpose registers in GDB order (little-endian byte order per RSP)
        var buf: [512]u8 = undefined;
        var offset: usize = 0;

        const context = if (@import("process.zig").getCurrentProcess()) |proc|
            if (proc.main_thread) |thread| &thread.context else null
        else
            null;

        if (context) |ctx| {
            const regs = [_]u64{
                ctx.rax, ctx.rbx, ctx.rcx, ctx.rdx, ctx.rsi, ctx.rdi, ctx.rbp, ctx.rsp,
                ctx.r8,  ctx.r9,  ctx.r10, ctx.r11, ctx.r12, ctx.r13, ctx.r14, ctx.r15,
                ctx.rip, ctx.rflags, ctx.cs, ctx.ss, 0, 0, 0, 0,
            };
            for (regs) |reg| {
                // Encode 64-bit register in little-endian byte order
                const bytes: [8]u8 = @bitCast(reg);
                for (bytes) |b| {
                    _ = Basics.fmt.bufPrint(buf[offset..], "{x:0>2}", .{b}) catch break;
                    offset += 2;
                }
            }
        }

        self.sendPacket(buf[0..offset]);
    }

    fn parseRegLe(hex: []const u8) ?u64 {
        if (hex.len < 16) return null;
        var bytes: [8]u8 = undefined;
        for (0..8) |i| {
            const hi = hexDigit(hex[i * 2]) orelse return null;
            const lo = hexDigit(hex[i * 2 + 1]) orelse return null;
            bytes[i] = (hi << 4) | lo;
        }
        return @bitCast(bytes);
    }

    fn setRegisters(self: *GdbStub, data: []const u8) void {
        if (@import("process.zig").getCurrentProcess()) |proc| {
            if (proc.main_thread) |thread| {
                var ctx = &thread.context;
                var offset: usize = 0;

                inline for (&[_]*u64{ &ctx.rax, &ctx.rbx, &ctx.rcx, &ctx.rdx, &ctx.rsi, &ctx.rdi, &ctx.rbp, &ctx.rsp }) |reg_ptr| {
                    if (offset + 16 <= data.len) {
                        if (parseRegLe(data[offset..][0..16])) |val| {
                            reg_ptr.* = val;
                        }
                        offset += 16;
                    }
                }
            }
        }
        self.sendPacket("OK");
    }

    fn isSafeDebugAddressRange(addr: u64, length: usize) bool {
        if (length == 0) return true;
        if (addr < 0x1000 or !isKernelAddress(addr)) return false;
        const end = Basics.math.add(u64, addr, @as(u64, @intCast(length))) catch return false;
        return isKernelAddress(end - 1);
    }

    fn readMemory(self: *GdbStub, data: []const u8) void {
        // Parse "addr,length" format with overflow checks
        var addr: u64 = 0;
        var length: usize = 0;
        var seen_comma = false;
        var seen_addr = false;
        var seen_len = false;

        for (data) |c| {
            if (c == ',') {
                if (seen_comma) {
                    self.sendPacket("E22");
                    return;
                }
                seen_comma = true;
                continue;
            }
            const digit = hexDigit(c) orelse {
                self.sendPacket("E22");
                return;
            };

            if (!seen_comma) {
                addr = (Basics.math.mul(u64, addr, 16) catch {
                    self.sendPacket("E22");
                    return;
                }) + digit;
                seen_addr = true;
            } else {
                length = (Basics.math.mul(usize, length, 16) catch {
                    self.sendPacket("E22");
                    return;
                }) + digit;
                seen_len = true;
            }
        }

        if (!seen_comma or !seen_addr or !seen_len) {
            self.sendPacket("E22");
            return;
        }
        if (length == 0) {
            self.sendPacket("");
            return;
        }

        var buf: [512]u8 = undefined;
        const max_len = @min(length, buf.len / 2);
        if (!isSafeDebugAddressRange(addr, max_len)) {
            self.sendPacket("E14");
            return;
        }

        var offset: usize = 0;
        const mem_ptr: [*]const u8 = @ptrFromInt(addr);
        for (0..max_len) |i| {
            _ = Basics.fmt.bufPrint(buf[offset..], "{x:0>2}", .{mem_ptr[i]}) catch break;
            offset += 2;
        }

        self.sendPacket(buf[0..offset]);
    }

    fn writeMemory(self: *GdbStub, data: []const u8) void {
        // Parse "addr,length:data" format with overflow checks
        var addr: u64 = 0;
        var length: usize = 0;
        var data_start: usize = 0;
        var state: enum { addr, len, data_bytes } = .addr;
        var seen_addr = false;
        var seen_len = false;

        for (data, 0..) |c, i| {
            switch (state) {
                .addr => {
                    if (c == ',') {
                        state = .len;
                        continue;
                    }
                    const digit = hexDigit(c) orelse {
                        self.sendPacket("E22");
                        return;
                    };
                    addr = (Basics.math.mul(u64, addr, 16) catch {
                        self.sendPacket("E22");
                        return;
                    }) + digit;
                    seen_addr = true;
                },
                .len => {
                    if (c == ':') {
                        state = .data_bytes;
                        data_start = i + 1;
                        break;
                    }
                    const digit = hexDigit(c) orelse {
                        self.sendPacket("E22");
                        return;
                    };
                    length = (Basics.math.mul(usize, length, 16) catch {
                        self.sendPacket("E22");
                        return;
                    }) + digit;
                    seen_len = true;
                },
                .data_bytes => break,
            }
        }

        if (state != .data_bytes or !seen_addr or !seen_len) {
            self.sendPacket("E22");
            return;
        }
        if (length == 0) {
            self.sendPacket("OK");
            return;
        }
        if (!isSafeDebugAddressRange(addr, length)) {
            self.sendPacket("E14");
            return;
        }

        const hex_data = data[data_start..];
        if (hex_data.len < length * 2) {
            self.sendPacket("E22");
            return;
        }

        const mem_ptr: [*]u8 = @ptrFromInt(addr);
        var i: usize = 0;
        while (i < length) : (i += 1) {
            const high = hexDigit(hex_data[i * 2]) orelse {
                self.sendPacket("E22");
                return;
            };
            const low = hexDigit(hex_data[i * 2 + 1]) orelse {
                self.sendPacket("E22");
                return;
            };
            mem_ptr[i] = @intCast((high << 4) | low);
        }

        self.sendPacket("OK");
    }

    fn hexDigit(c: u8) ?u8 {
        if (c >= '0' and c <= '9') return c - '0';
        if (c >= 'a' and c <= 'f') return c - 'a' + 10;
        if (c >= 'A' and c <= 'F') return c - 'A' + 10;
        return null;
    }
};

// ============================================================================
// Panic Handler
// ============================================================================

pub fn panic(msg: []const u8, stack_trace: ?*Basics.StackTrace, return_address: ?usize) noreturn {
    _ = stack_trace;
    _ = return_address;

    Basics.debug.print("\n!!! KERNEL PANIC !!!\n", .{});
    Basics.debug.print("Message: {s}\n\n", .{msg});

    printStackTrace();

    // Halt all CPUs (arch-gated)
    while (true) {
        if (comptime builtin.cpu.arch == .x86_64) {
            asm volatile ("cli; hlt");
        } else if (comptime builtin.cpu.arch == .aarch64) {
            asm volatile ("msr daifset, #2; wfi");
        } else {
            @import("std").atomic.spinLoopHint();
        }
    }
}

// ============================================================================
// Tests
// ============================================================================

test "stack trace capture" {
    var frames: [10]StackFrame = undefined;
    const count = captureStackTrace(&frames);

    try Basics.testing.expect(count > 0);
    try Basics.testing.expect(frames[0].rip != 0);
}

test "symbol table" {
    const allocator = Basics.testing.allocator;
    var table = SymbolTable.init(allocator);
    defer table.deinit();

    try table.addSymbol(0x1000, "function1");
    try table.addSymbol(0x2000, "function2");

    const sym1 = table.lookup(0x1050);
    try Basics.testing.expect(sym1 != null);
    try Basics.testing.expectEqualSlices(u8, "function1", sym1.?.name.?);

    const sym2 = table.lookup(0x2100);
    try Basics.testing.expect(sym2 != null);
    try Basics.testing.expectEqualSlices(u8, "function2", sym2.?.name.?);
}
