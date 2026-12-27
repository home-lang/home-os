//! Host-side unit tests for the OS support packages that moved here from
//! home-lang/home (see home-lang/home#6 and home-lang/home-os#9).
//!
//! Run from this directory:
//!
//!     zig build test            # every package
//!     zig build test -Dfilter=tpm
//!
//! The freestanding kernel image itself is built by `packages/kernel/build.zig`.

const std = @import("std");

const UnitTest = struct {
    name: []const u8,
    root: []const u8,
};

/// Self-contained package roots whose inline `test` blocks run on the host.
const unit_tests = [_]UnitTest{
    .{ .name = "syscall", .root = "syscall/src/syscall.zig" },
    .{ .name = "syscall_io", .root = "syscall/src/io.zig" },
    .{ .name = "syscall_fs", .root = "syscall/src/fs.zig" },
    .{ .name = "tpm", .root = "tpm/src/tpm.zig" },
    .{ .name = "modsign", .root = "modsign/src/modsign.zig" },
    .{ .name = "coredump", .root = "coredump/src/coredump.zig" },
    .{ .name = "syslog", .root = "syslog/src/syslog.zig" },
    .{ .name = "usb", .root = "usb/src/usb.zig" },
    .{ .name = "iommu", .root = "iommu/src/iommu.zig" },
    .{ .name = "bootloader", .root = "bootloader/src/bootloader.zig" },
    .{ .name = "dtb", .root = "dtb/src/main.zig" },
};

/// Kernel test executables built on `testing/modern_test.zig`.
const kernel_tests = [_]UnitTest{
    .{ .name = "kernel_memory", .root = "kernel/tests/test_memory.zig" },
    .{ .name = "kernel_paging", .root = "kernel/tests/test_paging.zig" },
    .{ .name = "kernel_scheduler", .root = "kernel/tests/test_scheduler.zig" },
    .{ .name = "kernel_integration", .root = "kernel/tests/test_integration.zig" },
};

fn matches(filter: ?[]const u8, name: []const u8) bool {
    const needle = filter orelse return true;
    return std.mem.indexOf(u8, name, needle) != null;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const filter = b.option([]const u8, "filter", "Only run packages whose name contains this text");

    const test_step = b.step("test", "Run host-side OS package tests");

    for (unit_tests) |unit| {
        if (!matches(filter, unit.name)) continue;
        const t = b.addTest(.{
            .name = unit.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(unit.root),
                .target = target,
                .optimize = optimize,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    const testing_mod = b.createModule(.{
        .root_source_file = b.path("testing/modern_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    const basics_wf = b.addWriteFiles();
    const basics_src = basics_wf.add("basics.zig",
        \\const std = @import("std");
        \\pub const mem = std.mem;
        \\pub const math = std.math;
        \\pub const atomic = std.atomic;
        \\pub const sort = std.sort;
        \\pub const fmt = std.fmt;
        \\pub const builtin = std.builtin;
        \\pub const debug = std.debug;
        \\pub const heap = std.heap;
        \\pub const testing = std.testing;
        \\pub const Allocator = std.mem.Allocator;
        \\pub const ArrayList = std.ArrayList;
        \\pub const AutoHashMap = std.AutoHashMap;
        \\pub const StackTrace = std.builtin.StackTrace;
        \\pub fn println(comptime format: []const u8, args: anytype) void {
        \\    std.debug.print(format ++ "\n", args);
        \\}
        \\
    );
    const host_basics_mod = b.createModule(.{
        .root_source_file = basics_src,
        .target = target,
        .optimize = optimize,
    });
    const kernel_memory_mod = b.createModule(.{
        .root_source_file = b.path("kernel/src/memory.zig"),
        .target = target,
        .optimize = optimize,
    });
    kernel_memory_mod.addImport("basics", host_basics_mod);

    for (kernel_tests) |kt| {
        if (!matches(filter, kt.name)) continue;
        const root = b.createModule(.{
            .root_source_file = b.path(kt.root),
            .target = target,
            .optimize = optimize,
        });
        root.addImport("testing", testing_mod);
        root.addImport("memory", kernel_memory_mod);
        const exe = b.addExecutable(.{ .name = kt.name, .root_module = root });
        test_step.dependOn(&b.addRunArtifact(exe).step);
    }

    // Kernel unit test suites (`test "..."` blocks)
    const multiboot2_mod = b.createModule(.{
        .root_source_file = b.path("kernel/src/multiboot2.zig"),
        .target = target,
        .optimize = optimize,
    });
    multiboot2_mod.addImport("basics", host_basics_mod);

    if (matches(filter, "kernel_boot")) {
        const boot_test_mod = b.createModule(.{
            .root_source_file = b.path("kernel/tests/test_boot.zig"),
            .target = target,
            .optimize = optimize,
        });
        boot_test_mod.addImport("basics", host_basics_mod);
        boot_test_mod.addImport("multiboot2", multiboot2_mod);
        const t = b.addTest(.{ .name = "kernel_boot", .root_module = boot_test_mod });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    const kernel_mod = b.createModule(.{
        .root_source_file = b.path("kernel/src/kernel.zig"),
        .target = target,
        .optimize = optimize,
    });
    kernel_mod.addImport("basics", host_basics_mod);

    const kernel_unit_tests = [_]UnitTest{
        .{ .name = "kernel_security", .root = "kernel/tests/test_security.zig" },
        .{ .name = "kernel_symlink_security", .root = "kernel/tests/test_symlink_security.zig" },
    };
    for (kernel_unit_tests) |kut| {
        if (!matches(filter, kut.name)) continue;
        const mod = b.createModule(.{
            .root_source_file = b.path(kut.root),
            .target = target,
            .optimize = optimize,
        });
        mod.addImport("basics", host_basics_mod);
        mod.addImport("kernel", kernel_mod);
        const t = b.addTest(.{ .name = kut.name, .root_module = mod });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
