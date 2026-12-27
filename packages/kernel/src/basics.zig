// Home OS Kernel - Freestanding Zig 0.17 Basics Compatibility Shim
// Exports the stdlib primitives expected by kernel modules and tests across
// both freestanding kernel targets and host unit-test targets.

const std = @import("std");

pub const mem = std.mem;
pub const math = std.math;
pub const atomic = std.atomic;
pub const sort = std.sort;
pub const fmt = std.fmt;
pub const builtin = std.builtin;
pub const debug = std.debug;
pub const heap = std.heap;
pub const testing = std.testing;

pub const Allocator = std.mem.Allocator;
pub const ArrayList = std.ArrayList;
pub const AutoHashMap = std.AutoHashMap;
pub const StackTrace = std.builtin.StackTrace;

/// Formatted print followed by newline (used by host tests and examples)
pub fn println(comptime format: []const u8, args: anytype) void {
    std.debug.print(format ++ "\n", args);
}
