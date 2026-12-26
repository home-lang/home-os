const std = @import("std");

/// Global test framework instance (set by test runner main)
pub var global_test_framework: ?*ModernTest = null;

pub const Failure = struct {
    test_name: []const u8,
    message: []const u8,
};

/// Module-level test API (used as `t.describe(...)`, `t.it(...)`, etc.)
pub const t = struct {
    pub fn describe(name: []const u8, func: *const fn () anyerror!void) anyerror!void {
        const framework = global_test_framework orelse return error.NoTestFramework;
        try framework.addSuite(name, func);
    }

    pub fn it(name: []const u8, func: *const fn (*ModernTest.Expect) anyerror!void) anyerror!void {
        const framework = global_test_framework orelse return error.NoTestFramework;
        try framework.addTest(name, func);
    }

    pub fn expect(allocator: std.mem.Allocator, value: anytype, failures: *std.ArrayListUnmanaged(Failure)) ModernTest.Expect {
        const T = @TypeOf(value);
        return switch (@typeInfo(T)) {
            .bool => .{
                .allocator = allocator,
                .value = if (value) 1 else 0,
                .value_is_bool = true,
                .value_is_error = false,
                .failures = failures,
            },
            .int, .comptime_int => .{
                .allocator = allocator,
                .value = @as(i128, value),
                .value_is_bool = false,
                .value_is_error = false,
                .failures = failures,
            },
            .@"enum" => .{
                .allocator = allocator,
                .value = @intFromEnum(value),
                .value_is_bool = false,
                .value_is_error = false,
                .failures = failures,
            },
            .optional => .{
                .allocator = allocator,
                .value = if (value != null) 1 else 0,
                .value_is_bool = false,
                .value_is_error = false,
                .failures = failures,
            },
            .error_union => blk: {
                if (value) |_| {
                    break :blk .{
                        .allocator = allocator,
                        .value = 1,
                        .value_is_bool = false,
                        .value_is_error = false,
                        .failures = failures,
                    };
                } else |_| {
                    break :blk .{
                        .allocator = allocator,
                        .value = 0,
                        .value_is_bool = false,
                        .value_is_error = true,
                        .failures = failures,
                    };
                }
            },
            .pointer => |ptr_info| .{
                .allocator = allocator,
                .value = if (ptr_info.size == .slice) @as(i128, value.len) else @as(i128, @intFromPtr(value)),
                .value_is_bool = false,
                .value_is_error = false,
                .failures = failures,
            },
            else => @compileError("t.expect does not support type " ++ @typeName(T) ++ "; use t.expectTyped()"),
        };
    }

    pub fn expectTyped(allocator: std.mem.Allocator, value: anytype, failures: *std.ArrayListUnmanaged(Failure)) ModernTest.ExpectTyped(@TypeOf(value)) {
        return .{
            .allocator = allocator,
            .value = value,
            .failures = failures,
        };
    }
};

const TestFn = *const fn (*ModernTest.Expect) anyerror!void;
const SuiteFn = *const fn () anyerror!void;

const TestCase = struct {
    name: []const u8,
    func: TestFn,
    suite: []const u8,
};

const TestSuite = struct {
    name: []const u8,
    func: SuiteFn,
};

pub const Reporter = enum {
    pretty,
    minimal,
    json,
};

pub const Options = struct {
    reporter: Reporter = .pretty,
    verbose: bool = false,
};

pub const Results = struct {
    total: usize,
    passed: usize,
    failed: usize,
    skipped: usize,
};

pub const ModernTest = struct {
    allocator: std.mem.Allocator,
    options: Options,
    suites: std.ArrayListUnmanaged(TestSuite),
    tests: std.ArrayListUnmanaged(TestCase),
    current_suite: []const u8,
    failures: std.ArrayListUnmanaged(Failure),

    pub fn ExpectTyped(comptime T: type) type {
        return struct {
            const Self = @This();

            allocator: std.mem.Allocator,
            value: T,
            failures: *std.ArrayListUnmanaged(Failure),

            pub fn toBeError(self: *const Self) !void {
                if (@typeInfo(T) != .error_union) {
                    @compileError("toBeError requires an error union value");
                }
                if (self.value) |_| {
                    try self.failures.append(self.allocator, .{
                        .test_name = "assertion",
                        .message = "expected an error",
                    });
                    return error.AssertionFailed;
                } else |_| {}
            }

            pub fn toBe(self: *const Self, expected: anytype) !void {
                const E = @TypeOf(expected);
                const equal: bool = blk: {
                    if (comptime isByteSliceLike(T) and isByteSliceLike(E)) {
                        break :blk std.mem.eql(u8, asByteSlice(self.value), asByteSlice(expected));
                    }
                    if (comptime (@typeInfo(T) == .int or @typeInfo(T) == .comptime_int) and
                        (@typeInfo(E) == .int or @typeInfo(E) == .comptime_int))
                    {
                        break :blk @as(i128, self.value) == @as(i128, expected);
                    }
                    if (comptime (@typeInfo(T) == .float or @typeInfo(T) == .comptime_float) and
                        (@typeInfo(E) == .float or @typeInfo(E) == .comptime_float))
                    {
                        break :blk @as(f64, @floatCast(self.value)) == @as(f64, @floatCast(expected));
                    }
                    if (comptime T == E) {
                        break :blk std.meta.eql(self.value, expected);
                    }
                    @compileError("incompatible types in expect().toBe(): " ++ @typeName(T) ++ " vs " ++ @typeName(E));
                };
                if (!equal) {
                    try self.failures.append(self.allocator, .{
                        .test_name = "assertion",
                        .message = "expected values to be equal",
                    });
                    return error.AssertionFailed;
                }
            }

            pub fn toEqual(self: *const Self, expected: anytype) !void {
                return self.toBe(expected);
            }

            pub fn toBeGreaterThan(self: *const Self, expected: anytype) !void {
                const E = @TypeOf(expected);
                const greater: bool = blk: {
                    if (comptime (@typeInfo(T) == .int or @typeInfo(T) == .comptime_int) and
                        (@typeInfo(E) == .int or @typeInfo(E) == .comptime_int))
                    {
                        break :blk @as(i128, self.value) > @as(i128, expected);
                    }
                    if (comptime (@typeInfo(T) == .float or @typeInfo(T) == .comptime_float) and
                        (@typeInfo(E) == .float or @typeInfo(E) == .comptime_float))
                    {
                        break :blk @as(f64, @floatCast(self.value)) > @as(f64, @floatCast(expected));
                    }
                    @compileError("toBeGreaterThan requires numeric types, got " ++ @typeName(T) ++ " and " ++ @typeName(E));
                };
                if (!greater) {
                    try self.failures.append(self.allocator, .{
                        .test_name = "assertion",
                        .message = "expected value to be greater than",
                    });
                    return error.AssertionFailed;
                }
            }

            pub fn toBeTruthy(self: *const Self) !void {
                const truthy: bool = switch (@typeInfo(T)) {
                    .bool => self.value,
                    .int, .comptime_int => self.value != 0,
                    .optional => self.value != null,
                    else => @compileError("toBeTruthy does not support type " ++ @typeName(T)),
                };
                if (!truthy) {
                    try self.failures.append(self.allocator, .{
                        .test_name = "assertion",
                        .message = "expected truthy value",
                    });
                    return error.AssertionFailed;
                }
            }

            pub fn toBeFalsy(self: *const Self) !void {
                const truthy: bool = switch (@typeInfo(T)) {
                    .bool => self.value,
                    .int, .comptime_int => self.value != 0,
                    .optional => self.value != null,
                    else => @compileError("toBeFalsy does not support type " ++ @typeName(T)),
                };
                if (truthy) {
                    try self.failures.append(self.allocator, .{
                        .test_name = "assertion",
                        .message = "expected falsy value",
                    });
                    return error.AssertionFailed;
                }
            }

            fn isByteSliceLike(comptime U: type) bool {
                return switch (@typeInfo(U)) {
                    .pointer => |p| (p.size == .slice and p.child == u8) or
                        (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8),
                    else => false,
                };
            }

            fn asByteSlice(v: anytype) []const u8 {
                return v;
            }
        };
    }

    pub const Expect = struct {
        allocator: std.mem.Allocator,
        value: i128,
        value_is_bool: bool,
        value_is_error: bool = false,
        failures: *std.ArrayListUnmanaged(Failure),

        pub fn toBeError(self: *Expect) !void {
            if (!self.value_is_error) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected an error",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toBe(self: *Expect, expected: anytype) !void {
            const T = @TypeOf(expected);
            const expected_val: i128 = switch (@typeInfo(T)) {
                .bool => if (expected) 1 else 0,
                .comptime_int => @as(i128, expected),
                .int => @as(i128, @intCast(expected)),
                else => @compileError("ModernTest.Expect.toBe only supports bool and integer types; use t.expect() for " ++ @typeName(T)),
            };
            if (self.value != expected_val) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected values to be equal",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toBeGreaterThan(self: *Expect, expected: anytype) !void {
            const T = @TypeOf(expected);
            const expected_val: i128 = switch (@typeInfo(T)) {
                .bool => if (expected) 1 else 0,
                .comptime_int => @as(i128, expected),
                .int => @as(i128, @intCast(expected)),
                else => @compileError("ModernTest.Expect.toBeGreaterThan only supports integer types; got " ++ @typeName(T)),
            };
            if (self.value <= expected_val) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected value to be greater than",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toBeTruthy(self: *Expect) !void {
            if (self.value == 0) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected truthy value",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toBeFalsy(self: *Expect) !void {
            if (self.value != 0) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected falsy value",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toEqual(self: *Expect, expected: anytype) !void {
            return self.toBe(expected);
        }
    };

    pub fn init(allocator: std.mem.Allocator, options: Options) ModernTest {
        return .{
            .allocator = allocator,
            .options = options,
            .suites = .empty,
            .tests = .empty,
            .current_suite = "",
            .failures = .empty,
        };
    }

    pub fn deinit(self: *ModernTest) void {
        if (global_test_framework == self) global_test_framework = null;
        self.suites.deinit(self.allocator);
        self.tests.deinit(self.allocator);
        self.failures.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn addSuite(self: *ModernTest, name: []const u8, func: SuiteFn) !void {
        const suite_count = self.suites.items.len;
        const test_count = self.tests.items.len;
        errdefer {
            self.suites.shrinkRetainingCapacity(suite_count);
            self.tests.shrinkRetainingCapacity(test_count);
        }

        try self.suites.append(self.allocator, .{ .name = name, .func = func });

        const prev_suite = self.current_suite;
        defer self.current_suite = prev_suite;
        self.current_suite = name;
        try func();
    }

    pub fn addTest(self: *ModernTest, name: []const u8, func: TestFn) !void {
        try self.tests.append(self.allocator, .{
            .name = name,
            .func = func,
            .suite = self.current_suite,
        });
    }

    pub fn run(self: *ModernTest) !Results {
        var passed: usize = 0;
        var failed: usize = 0;
        var current_suite: []const u8 = "";

        for (self.tests.items) |test_case| {
            if (!std.mem.eql(u8, test_case.suite, current_suite)) {
                current_suite = test_case.suite;
                if (self.options.reporter == .pretty) {
                    std.debug.print("\n  {s}\n", .{current_suite});
                }
            }

            var expect_val = Expect{
                .allocator = self.allocator,
                .value = 0,
                .value_is_bool = false,
                .failures = &self.failures,
            };

            const prev_failures = self.failures.items.len;
            var test_failed = false;

            test_case.func(&expect_val) catch |err| {
                if (err == error.OutOfMemory) return err;
                test_failed = true;
                if (err != error.AssertionFailed and self.options.reporter == .pretty) {
                    std.debug.print("    x {s} (error: {})\n", .{ test_case.name, err });
                }
            };

            if (test_failed or self.failures.items.len > prev_failures) {
                failed += 1;
                if (self.options.reporter == .pretty) {
                    std.debug.print("    x {s}\n", .{test_case.name});
                }
            } else {
                passed += 1;
                if (self.options.reporter == .pretty) {
                    std.debug.print("    . {s}\n", .{test_case.name});
                }
            }
        }

        return Results{
            .total = passed + failed,
            .passed = passed,
            .failed = failed,
            .skipped = 0,
        };
    }
};

test {
    std.testing.refAllDecls(@This());
}
