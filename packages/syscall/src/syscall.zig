// Home Programming Language - System Calls Wrapper Library
// Low-level system call abstractions
//
// NOTE: For most use cases, prefer the `basics` package which provides
// higher-level, user-friendly APIs. This package is for when you need
// direct system call access.

const std = @import("std");
const builtin = @import("builtin");

// Low-level I/O operations (read, write, dup, ioctl, fcntl)
pub const io = @import("io.zig");

// Low-level file system operations (stat, chmod, chown, symlink)
pub const fs = @import("fs.zig");

pub const Error = error{
    PermissionDenied,
    FileNotFound,
    DirectoryNotFound,
    PathTooLong,
    NotADirectory,
    IsADirectory,
    BadFileDescriptor,
    InputOutput,
    BadAddress,
    FileTooBig,
    InvalidArgument,
    TooManyOpenFiles,
    NoSpaceLeft,
    ReadOnlyFileSystem,
    Busy,
    OperationNotSupported,
    Interrupted,
    WouldBlock,
    TimedOut,
    BrokenPipe,
    ConnectionRefused,
    ConnectionReset,
    AddressInUse,
    AddressNotAvailable,
    NetworkUnreachable,
    HostUnreachable,
} || std.mem.Allocator.Error;

// Platform detection helper
pub fn isUnix() bool {
    return switch (builtin.os.tag) {
        .linux, .macos, .freebsd, .openbsd => true,
        else => false,
    };
}

pub fn isWindows() bool {
    return builtin.os.tag == .windows;
}

// File descriptor wrapper
pub const FileDescriptor = struct {
    fd: i32,

    pub fn close(self: FileDescriptor) void {
        if (comptime isUnix()) {
            if (!self.isValid()) return;
            _ = std.posix.system.close(self.fd);
        }
    }

    pub fn read(self: FileDescriptor, buffer: []u8) !usize {
        if (comptime isUnix()) {
            if (!self.isValid()) return error.BadFileDescriptor;
            while (true) {
                const rc = std.posix.system.read(self.fd, buffer.ptr, buffer.len);
                switch (std.posix.errno(rc)) {
                    .SUCCESS => return @intCast(rc),
                    .INTR => continue,
                    .AGAIN => return error.WouldBlock,
                    .BADF => return error.BadFileDescriptor,
                    .IO => return error.InputOutput,
                    .FAULT => return error.BadAddress,
                    .ACCES => return error.PermissionDenied,
                    .ISDIR => return error.IsADirectory,
                    .INVAL => return error.InvalidArgument,
                    else => return error.InputOutput,
                }
            }
        }
        return error.OperationNotSupported;
    }

    pub fn write(self: FileDescriptor, data: []const u8) !usize {
        if (comptime isUnix()) {
            if (!self.isValid()) return error.BadFileDescriptor;
            while (true) {
                const rc = std.posix.system.write(self.fd, data.ptr, data.len);
                switch (std.posix.errno(rc)) {
                    .SUCCESS => return @intCast(rc),
                    .INTR => continue,
                    .AGAIN => return error.WouldBlock,
                    .BADF => return error.BadFileDescriptor,
                    .IO => return error.InputOutput,
                    .FAULT => return error.BadAddress,
                    .FBIG => return error.FileTooBig,
                    .PIPE => return error.BrokenPipe,
                    .NOSPC => return error.NoSpaceLeft,
                    .ACCES => return error.PermissionDenied,
                    .INVAL => return error.InvalidArgument,
                    else => return error.InputOutput,
                }
            }
        }
        return error.OperationNotSupported;
    }

    pub fn isValid(self: FileDescriptor) bool {
        return self.fd >= 0;
    }
};

// Standard file descriptors
pub const stdin = FileDescriptor{ .fd = 0 };
pub const stdout = FileDescriptor{ .fd = 1 };
pub const stderr = FileDescriptor{ .fd = 2 };

// User and group IDs (Unix-specific)
pub const Credentials = struct {
    uid: u32,
    gid: u32,
    euid: u32,
    egid: u32,

    pub fn current() !Credentials {
        if (comptime !isUnix()) {
            return error.OperationNotSupported;
        }

        return .{
            .uid = std.posix.system.getuid(),
            .gid = std.posix.system.getgid(),
            .euid = std.posix.system.geteuid(),
            .egid = std.posix.system.getegid(),
        };
    }

    pub fn isRoot(self: Credentials) bool {
        return self.euid == 0;
    }
};

// Resource limits (Unix-specific)
pub const ResourceLimit = enum {
    cpu_time,
    file_size,
    data_segment,
    stack_size,
    core_file,
    open_files,
    virtual_memory,
    process_count,
};

fn toPosixRlimitResource(resource: ResourceLimit) std.posix.rlimit_resource {
    return switch (resource) {
        .cpu_time => .CPU,
        .file_size => .FSIZE,
        .data_segment => .DATA,
        .stack_size => .STACK,
        .core_file => .CORE,
        .open_files => .NOFILE,
        .virtual_memory => if (comptime builtin.os.tag == .freebsd) .VMEM else .AS,
        .process_count => .NPROC,
    };
}

pub fn getResourceLimit(resource: ResourceLimit) !struct { soft: u64, hard: u64 } {
    if (comptime !isUnix()) {
        return error.OperationNotSupported;
    }

    var rlim: std.posix.rlimit = undefined;
    const rc = std.posix.system.getrlimit(toPosixRlimitResource(resource), &rlim);
    switch (std.posix.errno(rc)) {
        .SUCCESS => return .{ .soft = rlim.cur, .hard = rlim.max },
        .PERM => return error.PermissionDenied,
        else => return error.InvalidArgument,
    }
}

pub fn setResourceLimit(resource: ResourceLimit, soft: u64, hard: u64) !void {
    if (comptime !isUnix()) {
        return error.OperationNotSupported;
    }

    // Soft limit must never exceed hard limit
    if (soft > hard) {
        return error.InvalidArgument;
    }

    const rlim = std.posix.rlimit{
        .cur = soft,
        .max = hard,
    };

    const rc = std.posix.system.setrlimit(toPosixRlimitResource(resource), &rlim);
    switch (std.posix.errno(rc)) {
        .SUCCESS => return,
        .PERM => return error.PermissionDenied,
        else => return error.InvalidArgument,
    }
}

// Utility functions
pub fn getPageSize() usize {
    return std.heap.pageSize();
}

pub fn getCpuCount() !usize {
    return try std.Thread.getCpuCount();
}

test "platform detection" {
    const testing = std.testing;

    // At least one should be true
    const is_unix = isUnix();
    const is_win = isWindows();
    try testing.expect(is_unix or is_win);
}

test "standard file descriptors" {
    const testing = std.testing;

    try testing.expect(stdin.isValid());
    try testing.expect(stdout.isValid());
    try testing.expect(stderr.isValid());
}

test "resource limits" {
    const testing = std.testing;

    if (isUnix()) {
        const limit = try getResourceLimit(.open_files);
        try testing.expect(limit.soft > 0);
        try testing.expect(limit.hard > 0);
    }
}

test {
    std.testing.refAllDecls(io);
    std.testing.refAllDecls(fs);
}
