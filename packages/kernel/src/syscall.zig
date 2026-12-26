// Home Programming Language - System Call Interface
// Fast system call mechanism using SYSCALL/SYSRET

const std = @import("std");
const Basics = @import("basics");
const asm_mod = @import("asm.zig");
const paging = @import("paging.zig");
const sched = @import("sched.zig");
const timer = @import("timer.zig");
const vfs_sync = @import("vfs_sync.zig");
const vmm = @import("vmm.zig");

// ============================================================================
// MSR Constants for SYSCALL
// ============================================================================

pub const IA32_STAR: u32 = 0xC0000081;
pub const IA32_LSTAR: u32 = 0xC0000082;
pub const IA32_FMASK: u32 = 0xC0000084;
pub const IA32_EFER: u32 = 0xC0000080;

pub const EFER_SCE: u64 = 1 << 0; // System Call Extensions

// ============================================================================
// System Call Numbers (POSIX-compatible)
// ============================================================================

pub const SyscallNumber = enum(u64) {
    // File operations
    Read = 0,
    Write = 1,
    Open = 2,
    Close = 3,
    Stat = 4,
    Fstat = 5,
    Lstat = 6,
    Poll = 7,
    Lseek = 8,
    Mmap = 9,
    Mprotect = 10,
    Munmap = 11,
    Brk = 12,

    // Signal handling
    RtSigaction = 13,
    RtSigprocmask = 14,
    RtSigreturn = 15,
    Ioctl = 16,
    Pread64 = 17,
    Pwrite64 = 18,
    Readv = 19,
    Writev = 20,

    // Process operations
    Access = 21,
    Pipe = 22,
    Select = 23,
    Sched_yield = 24,
    Mremap = 25,
    Msync = 26,
    Mincore = 27,
    Madvise = 28,
    Shmget = 29,
    Shmat = 30,
    Shmctl = 31,
    Dup = 32,
    Dup2 = 33,
    Pause = 34,
    Nanosleep = 35,
    Getitimer = 36,
    Alarm = 37,
    Setitimer = 38,
    Getpid = 39,

    // Network operations
    Sendfile = 40,
    Socket = 41,
    Connect = 42,
    Accept = 43,
    Sendto = 44,
    Recvfrom = 45,
    Sendmsg = 46,
    Recvmsg = 47,
    Shutdown = 48,
    Bind = 49,
    Listen = 50,
    Getsockname = 51,
    Getpeername = 52,
    Socketpair = 53,
    Setsockopt = 54,
    Getsockopt = 55,

    // Process management
    Clone = 56,
    Fork = 57,
    Vfork = 58,
    Execve = 59,
    Exit = 60,
    Wait4 = 61,
    Kill = 62,
    Uname = 63,
    Semget = 64,
    Semop = 65,
    Semctl = 66,
    Shmdt = 67,
    Msgget = 68,
    Msgsnd = 69,
    Msgrcv = 70,
    Msgctl = 71,

    // File control
    Fcntl = 72,
    Flock = 73,
    Fsync = 74,
    Fdatasync = 75,
    Truncate = 76,
    Ftruncate = 77,
    Getdents = 78,
    Getcwd = 79,
    Chdir = 80,
    Fchdir = 81,
    Rename = 82,
    Mkdir = 83,
    Rmdir = 84,
    Creat = 85,
    Link = 86,
    Unlink = 87,
    Symlink = 88,
    Readlink = 89,
    Chmod = 90,
    Fchmod = 91,
    Chown = 92,
    Fchown = 93,
    Lchown = 94,
    Umask = 95,

    // Time operations
    Gettimeofday = 96,
    Getrlimit = 97,
    Getrusage = 98,
    Sysinfo = 99,
    Times = 100,
    Ptrace = 101,
    Getuid = 102,
    Syslog = 103,
    Getgid = 104,
    Setuid = 105,
    Setgid = 106,
    Geteuid = 107,
    Getegid = 108,
    Setpgid = 109,
    Getppid = 110,
    Getpgrp = 111,
    Setsid = 112,
    Setreuid = 113,
    Setregid = 114,
    Getgroups = 115,
    Setgroups = 116,
    Setresuid = 117,
    Getresuid = 118,
    Setresgid = 119,
    Getresgid = 120,
    Getpgid = 121,
    Setfsuid = 122,
    Setfsgid = 123,
    Getsid = 124,
    Capget = 125,
    Capset = 126,

    // Signal handling (continued)
    RtSigpending = 127,
    RtSigtimedwait = 128,
    RtSigqueueinfo = 129,
    RtSigsuspend = 130,
    Sigaltstack = 131,
    Utime = 132,
    Mknod = 133,
    Uselib = 134,
    Personality = 135,
    Ustat = 136,
    Statfs = 137,
    Fstatfs = 138,
    Sysfs = 139,
    Getpriority = 140,
    Setpriority = 141,
    Sched_setparam = 142,
    Sched_getparam = 143,
    Sched_setscheduler = 144,
    Sched_getscheduler = 145,
    Sched_get_priority_max = 146,
    Sched_get_priority_min = 147,
    Sched_rr_get_interval = 148,
    Mlock = 149,
    Munlock = 150,
    Mlockall = 151,
    Munlockall = 152,
    Vhangup = 153,
    Modify_ldt = 154,
    Pivot_root = 155,
    Prctl = 156,
    Arch_prctl = 157,
    Adjtimex = 158,
    Setrlimit = 159,
    Chroot = 160,
    Sync = 161,
    Acct = 162,
    Settimeofday = 163,
    Mount = 164,
    Umount2 = 165,
    Swapon = 166,
    Swapoff = 167,
    Reboot = 168,
    Sethostname = 169,
    Setdomainname = 170,
    Iopl = 171,
    Ioperm = 172,
    Create_module = 173,
    Init_module = 174,
    Delete_module = 175,
    Get_kernel_syms = 176,
    Query_module = 177,
    Quotactl = 178,
    Nfsservctl = 179,
    Getpmsg = 180,
    Putpmsg = 181,
    Afs_syscall = 182,
    Tuxcall = 183,
    Security = 184,
    Gettid = 185,
    Readahead = 186,

    // Extended attributes
    Setxattr = 187,
    Lsetxattr = 188,
    Fsetxattr = 189,
    Getxattr = 190,
    Lgetxattr = 191,
    Fgetxattr = 192,
    Listxattr = 193,
    Llistxattr = 194,
    Flistxattr = 195,
    Removexattr = 196,
    Lremovexattr = 197,
    Fremovexattr = 198,
    Tkill = 199,
    Time = 200,
    Futex = 201,
    Sched_setaffinity = 202,
    Sched_getaffinity = 203,
    Set_thread_area = 204,
    Io_setup = 205,
    Io_destroy = 206,
    Io_getevents = 207,
    Io_submit = 208,
    Io_cancel = 209,
    Get_thread_area = 210,
    Lookup_dcookie = 211,
    Epoll_create = 212,
    Epoll_ctl_old = 213,
    Epoll_wait_old = 214,
    Remap_file_pages = 215,
    Getdents64 = 216,
    Set_tid_address = 217,
    Restart_syscall = 218,
    Semtimedop = 219,
    Fadvise64 = 220,

    // Timer operations
    Timer_create = 221,
    Timer_settime = 222,
    Timer_gettime = 223,
    Timer_getoverrun = 224,
    Timer_delete = 225,
    Clock_settime = 226,
    Clock_gettime = 227,
    Clock_getres = 228,
    Clock_nanosleep = 229,

    // Group and exit operations
    Exit_group = 230,
    Epoll_wait = 231,
    Epoll_ctl = 232,
    Tgkill = 233,
    Utimes = 234,
    Vserver = 235,
    Mbind = 236,
    Set_mempolicy = 237,
    Get_mempolicy = 238,
    Mq_open = 239,
    Mq_unlink = 240,
    Mq_timedsend = 241,
    Mq_timedreceive = 242,
    Mq_notify = 243,
    Mq_getsetattr = 244,
    Kexec_load = 245,
    Waitid = 246,
    Add_key = 247,
    Request_key = 248,
    Keyctl = 249,
    Ioprio_set = 250,
    Ioprio_get = 251,
    Inotify_init = 252,
    Inotify_add_watch = 253,
    Inotify_rm_watch = 254,
    Migrate_pages = 255,
    Openat = 256,
    Mkdirat = 257,
    Mknodat = 258,
    Fchownat = 259,
    Futimesat = 260,
    Newfstatat = 261,
    Unlinkat = 262,
    Renameat = 263,
    Linkat = 264,
    Symlinkat = 265,
    Readlinkat = 266,
    Fchmodat = 267,
    Faccessat = 268,
    Pselect6 = 269,
    Ppoll = 270,
    Unshare = 271,
    Set_robust_list = 272,
    Get_robust_list = 273,
    Splice = 274,
    Tee = 275,
    Sync_file_range = 276,
    Vmsplice = 277,
    Move_pages = 278,
    Utimensat = 279,
    Epoll_pwait = 280,
    Signalfd = 281,
    Timerfd_create = 282,
    Eventfd = 283,
    Fallocate = 284,
    Timerfd_settime = 285,
    Timerfd_gettime = 286,
    Accept4 = 287,
    Signalfd4 = 288,
    Eventfd2 = 289,
    Epoll_create1 = 290,
    Dup3 = 291,
    Pipe2 = 292,
    Inotify_init1 = 293,
    Preadv = 294,
    Pwritev = 295,
    Rt_tgsigqueueinfo = 296,
    Perf_event_open = 297,
    Recvmmsg = 298,

    _,

    pub fn fromU64(val: u64) SyscallNumber {
        return @enumFromInt(val);
    }
};

// ============================================================================
// System Call Arguments
// ============================================================================

pub const SyscallArgs = struct {
    number: u64,  // rax
    arg1: u64,    // rdi
    arg2: u64,    // rsi
    arg3: u64,    // rdx
    arg4: u64,    // r10
    arg5: u64,    // r8
    arg6: u64,    // r9
};

// ============================================================================
// System Call Handler Type
// ============================================================================

pub const SyscallHandler = *const fn (SyscallArgs) callconv(.c) u64;

// ============================================================================
// System Call Table
// ============================================================================

pub const SyscallTable = struct {
    const MAX_SYSCALLS = 512;

    handlers: [MAX_SYSCALLS]?SyscallHandler,

    pub fn init() SyscallTable {
        return .{
            .handlers = @as([MAX_SYSCALLS]?SyscallHandler, @splat(null)),
        };
    }

    pub fn register(self: *SyscallTable, number: SyscallNumber, handler: SyscallHandler) void {
        const idx = @intFromEnum(number);
        if (idx < MAX_SYSCALLS) {
            self.handlers[idx] = handler;
        }
    }

    pub fn unregister(self: *SyscallTable, number: SyscallNumber) void {
        const idx = @intFromEnum(number);
        if (idx < MAX_SYSCALLS) {
            self.handlers[idx] = null;
        }
    }

    pub fn get(self: *const SyscallTable, number: u64) ?SyscallHandler {
        if (number >= MAX_SYSCALLS) return null;
        return self.handlers[number];
    }
};

// ============================================================================
// System Call Dispatcher (called from assembly stub)
// ============================================================================

var syscall_table: SyscallTable = undefined;
var syscall_table_initialized: bool = false;

export fn syscallDispatcher(args: *const SyscallArgs) callconv(.c) u64 {
    if (!syscall_table_initialized) {
        // Syscall table not initialized
        return @as(u64, @bitCast(@as(i64, -38))); // ENOSYS
    }

    const handler = syscall_table.get(args.number) orelse {
        // Invalid/unimplemented syscall number
        return @as(u64, @bitCast(@as(i64, -38))); // ENOSYS
    };

    return handler(args.*);
}

/// Get mutable reference to syscall table for registration
pub fn getSyscallTable() *SyscallTable {
    return &syscall_table;
}

// ============================================================================
// System Call Entry Point (Assembly)
// ============================================================================

/// Assembly stub for SYSCALL entry
/// This is called when userspace executes SYSCALL instruction
export fn syscallEntry() callconv(.naked) noreturn {
    // Save userspace registers and switch to kernel GS base before touching per-CPU state
    asm volatile (
        \\// Switch GS base to kernel per-CPU area
        \\swapgs
        \\// Save userspace stack pointer
        \\movq %%rsp, %%gs:user_rsp
        \\// Load kernel stack
        \\movq %%gs:kernel_rsp, %%rsp
        \\
        \\// Build SyscallArgs on stack (56 bytes)
        \\pushq %%r9     // arg6
        \\pushq %%r8     // arg5
        \\pushq %%r10    // arg4
        \\pushq %%rdx    // arg3
        \\pushq %%rsi    // arg2
        \\pushq %%rdi    // arg1
        \\pushq %%rax    // number
        \\
        \\// Save other registers that might be clobbered (64 bytes)
        \\pushq %%r11    // RFLAGS (saved by SYSCALL)
        \\pushq %%rcx    // Return RIP (saved by SYSCALL)
        \\pushq %%rbx
        \\pushq %%rbp
        \\pushq %%r12
        \\pushq %%r13
        \\pushq %%r14
        \\pushq %%r15
        \\
        \\// Pass *const SyscallArgs (located 64 bytes above current RSP)
        \\leaq 64(%%rsp), %%rdi
        \\call syscallDispatcher
        \\
        \\// Restore registers
        \\popq %%r15
        \\popq %%r14
        \\popq %%r13
        \\popq %%r12
        \\popq %%rbp
        \\popq %%rbx
        \\popq %%rcx    // Return RIP
        \\popq %%r11    // RFLAGS
        \\
        \\// Clean up syscall args
        \\addq $56, %%rsp
        \\
        \\// CVE-2012-0217 mitigation: verify %rcx is a canonical user-space address (< 0x0000800000000000)
        \\movq %%rcx, %%rdx
        \\shrq $47, %%rdx
        \\testq %%rdx, %%rdx
        \\jnz 1f
        \\
        \\// Restore userspace stack and GS base, then return via sysretq
        \\movq %%gs:user_rsp, %%rsp
        \\swapgs
        \\sysretq
        \\
        \\1:
        \\// Non-canonical or non-user %rcx: safely return via iretq so fault occurs in ring 3
        \\movq %%gs:user_rsp, %%rdx
        \\pushq $0x1b          // User SS (RPL=3)
        \\pushq %%rdx          // User RSP
        \\pushq %%r11          // User RFLAGS
        \\pushq $0x23          // User CS (RPL=3)
        \\pushq %%rcx          // User RIP
        \\swapgs
        \\iretq
    );
    unreachable;
}

// ============================================================================
// System Call Initialization
// ============================================================================

pub fn initSyscalls(kernel_cs: u16, user_cs: u16) void {
    syscall_table = SyscallTable.init();
    syscall_table_initialized = true;

    // Enable SYSCALL/SYSRET in EFER
    var efer = asm_mod.rdmsr(IA32_EFER);
    efer |= EFER_SCE;
    asm_mod.wrmsr(IA32_EFER, efer);

    // Setup STAR (segment selectors)
    // Bits 32-47: Kernel CS (SYSCALL loads CS with this)
    // Bits 48-63: User CS (SYSRET loads CS with this + 16)
    const star = (@as(u64, user_cs - 16) << 48) | (@as(u64, kernel_cs) << 32);
    asm_mod.wrmsr(IA32_STAR, star);

    // Setup LSTAR (system call entry point)
    const entry_addr = @intFromPtr(&syscallEntry);
    asm_mod.wrmsr(IA32_LSTAR, entry_addr);

    // Setup FMASK (flags to clear on SYSCALL)
    // Clear TF (0x100), IF (0x200), DF (0x400), NT (0x4000), AC (0x40000)
    const fmask: u64 = 0x44700;
    asm_mod.wrmsr(IA32_FMASK, fmask);
}

// ============================================================================
// User-space System Call Wrapper
// ============================================================================

/// Make a system call from user space
pub inline fn syscall0(number: SyscallNumber) u64 {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [number] "{rax}" (@intFromEnum(number)),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

pub inline fn syscall1(number: SyscallNumber, arg1: u64) u64 {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [number] "{rax}" (@intFromEnum(number)),
          [arg1] "{rdi}" (arg1),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

pub inline fn syscall2(number: SyscallNumber, arg1: u64, arg2: u64) u64 {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [number] "{rax}" (@intFromEnum(number)),
          [arg1] "{rdi}" (arg1),
          [arg2] "{rsi}" (arg2),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

pub inline fn syscall3(number: SyscallNumber, arg1: u64, arg2: u64, arg3: u64) u64 {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [number] "{rax}" (@intFromEnum(number)),
          [arg1] "{rdi}" (arg1),
          [arg2] "{rsi}" (arg2),
          [arg3] "{rdx}" (arg3),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

pub inline fn syscall4(number: SyscallNumber, arg1: u64, arg2: u64, arg3: u64, arg4: u64) u64 {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [number] "{rax}" (@intFromEnum(number)),
          [arg1] "{rdi}" (arg1),
          [arg2] "{rsi}" (arg2),
          [arg3] "{rdx}" (arg3),
          [arg4] "{r10}" (arg4),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

pub inline fn syscall5(number: SyscallNumber, arg1: u64, arg2: u64, arg3: u64, arg4: u64, arg5: u64) u64 {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [number] "{rax}" (@intFromEnum(number)),
          [arg1] "{rdi}" (arg1),
          [arg2] "{rsi}" (arg2),
          [arg3] "{rdx}" (arg3),
          [arg4] "{r10}" (arg4),
          [arg5] "{r8}" (arg5),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

pub inline fn syscall6(
    number: SyscallNumber,
    arg1: u64,
    arg2: u64,
    arg3: u64,
    arg4: u64,
    arg5: u64,
    arg6: u64,
) u64 {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [number] "{rax}" (@intFromEnum(number)),
          [arg1] "{rdi}" (arg1),
          [arg2] "{rsi}" (arg2),
          [arg3] "{rdx}" (arg3),
          [arg4] "{r10}" (arg4),
          [arg5] "{r8}" (arg5),
          [arg6] "{r9}" (arg6),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

// ============================================================================
// System Call Implementations
// ============================================================================

const process = @import("process.zig");
const signal = @import("signal.zig");
const pipe = @import("pipe.zig");
const shm = @import("shm.zig");
const vfs = @import("vfs.zig");

// Convert syscall result to u64, handling errors
fn toSyscallResult(result: anytype) u64 {
    const ResultType = @TypeOf(result);
    const result_info = @typeInfo(ResultType);

    if (result_info == .error_union) {
        if (result) |val| {
            return toSyscallValue(val);
        } else |err| {
            // Return negative errno
            const errno = errorToErrno(err);
            return @bitCast(@as(i64, -@as(i64, @intCast(errno))));
        }
    } else {
        return toSyscallValue(result);
    }
}

fn toSyscallValue(value: anytype) u64 {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .int, .comptime_int => @intCast(value),
        .pointer => @intFromPtr(value),
        .void => 0,
        else => 0,
    };
}

fn errorToErrno(err: anyerror) u32 {
    return switch (err) {
        error.OutOfMemory => 12, // ENOMEM
        error.PermissionDenied => 13, // EACCES
        error.InvalidArgument => 22, // EINVAL
        error.NoSuchProcess => 3, // ESRCH
        error.NoSuchSegment => 2, // ENOENT
        error.AlreadyExists => 17, // EEXIST
        error.InvalidSegment => 22, // EINVAL
        error.StillAttached => 16, // EBUSY
        error.InvalidCommand => 22, // EINVAL
        error.BrokenPipe => 32, // EPIPE
        error.InvalidOperation => 95, // EOPNOTSUPP
        error.NoProcess => 3, // ESRCH
        else => 1, // EPERM (generic)
    };
}

// File operations
fn sysRead(args: SyscallArgs) callconv(.c) u64 {
    const fd = std.math.cast(i32, args.arg1) orelse return toSyscallResult(error.InvalidArgument);
    const count = std.math.cast(usize, args.arg3) orelse return toSyscallResult(error.InvalidArgument);
    if (count > 0) {
        vmm.validateUserPointer(args.arg2, count, true) catch |err| return toSyscallResult(err);
    }
    const buf = @as([*]u8, @ptrFromInt(args.arg2));

    const proc = process.current() orelse return toSyscallResult(error.NoProcess);
    const file = proc.getFile(fd) orelse return toSyscallResult(error.InvalidArgument);

    const result = file.read(buf[0..count]);
    return toSyscallResult(result);
}

fn sysWrite(args: SyscallArgs) callconv(.c) u64 {
    const fd = std.math.cast(i32, args.arg1) orelse return toSyscallResult(error.InvalidArgument);
    const count = std.math.cast(usize, args.arg3) orelse return toSyscallResult(error.InvalidArgument);
    if (count > 0) {
        vmm.validateUserPointer(args.arg2, count, false) catch |err| return toSyscallResult(err);
    }
    const buf = @as([*]const u8, @ptrFromInt(args.arg2));

    const proc = process.current() orelse return toSyscallResult(error.NoProcess);
    const file = proc.getFile(fd) orelse return toSyscallResult(error.InvalidArgument);

    const result = file.write(buf[0..count]);
    return toSyscallResult(result);
}

fn sysOpen(args: SyscallArgs) callconv(.c) u64 {
    const flags = std.math.cast(u32, args.arg2) orelse return toSyscallResult(error.InvalidArgument);
    const mode: u16 = @truncate(args.arg3 & 0o7777);

    vmm.validateUserPointer(args.arg1, 1, false) catch |err| return toSyscallResult(err);
    const proc = process.current() orelse return toSyscallResult(error.NoProcess);

    // Safely validate and measure user NUL-terminated path up to 4096 bytes
    var path_len: usize = 0;
    var found_nul = false;
    while (path_len < 4096) : (path_len += 1) {
        const byte_addr = std.math.add(usize, args.arg1, path_len) catch return toSyscallResult(error.InvalidArgument);
        vmm.validateUserPointer(byte_addr, 1, false) catch |err| return toSyscallResult(err);
        const ch = @as(*const u8, @ptrFromInt(byte_addr)).*;
        if (ch == 0) {
            found_nul = true;
            break;
        }
    }
    if (!found_nul) return toSyscallResult(error.InvalidArgument);
    const path = @as([*]const u8, @ptrFromInt(args.arg1))[0..path_len];

    // Open file flags
    const O_CREAT: u32 = 0x0040;
    const O_EXCL: u32 = 0x0080;
    const O_TRUNC: u32 = 0x0200;
    const O_APPEND: u32 = 0x0400;

    // Determine access mode
    const access_flags = flags & 0x03;
    const create_flags = flags & O_CREAT;

    // Open file through VFS
    const vfs_flags = vfs_sync.OpenFlags{
        .read = (access_flags == 0x00 or access_flags == 0x02),
        .write = (access_flags == 0x01 or access_flags == 0x02),
        .create = (create_flags != 0),
        .exclusive = (flags & O_EXCL) != 0,
        .truncate = (flags & O_TRUNC) != 0,
        .append = (flags & O_APPEND) != 0,
    };

    const file = vfs_sync.open(path, vfs_flags, mode) catch |err| {
        return toSyscallResult(err);
    };

    // Allocate file descriptor
    const fd = proc.allocateFd(file) catch |err| {
        file.close() catch {};
        return toSyscallResult(err);
    };

    return @intCast(fd);
}

fn sysClose(args: SyscallArgs) callconv(.c) u64 {
    const fd = std.math.cast(i32, args.arg1) orelse return toSyscallResult(error.InvalidArgument);

    const proc = process.current() orelse return toSyscallResult(error.NoProcess);
    proc.removeFile(fd);
    return 0;
}

// Process operations
fn sysExit(args: SyscallArgs) callconv(.c) u64 {
    const exit_code: i32 = @truncate(@as(i64, @bitCast(args.arg1)));
    const proc = process.current() orelse return 0;

    proc.exit_code = exit_code;
    proc.state = .Zombie;

    // Notify parent if waiting
    if (proc.parent) |parent| {
        if (parent.state == .Waiting) {
            parent.state = .Runnable;
            // Send SIGCHLD to parent
            signal.sysKill(@intCast(parent.pid), signal.SIGCHLD) catch {};
        }
    }

    // Close all open file descriptors
    proc.closeAllFds();

    // Release memory mappings
    proc.releaseAllMemory();

    // Schedule next process
    sched.schedule();

    // Should not return after schedule() when process is zombie
    return 0;
}

fn sysFork(args: SyscallArgs) callconv(.c) u64 {
    _ = args;
    const proc = process.current() orelse return toSyscallResult(error.NoProcess);
    const result = proc.fork();
    return toSyscallResult(result);
}

fn sysGetpid(args: SyscallArgs) callconv(.c) u64 {
    _ = args;
    const proc = process.current() orelse return 0;
    return proc.pid;
}

fn sysGetppid(args: SyscallArgs) callconv(.c) u64 {
    _ = args;
    const proc = process.current() orelse return 0;
    return if (proc.parent) |p| p.pid else 0;
}

fn sysGetuid(args: SyscallArgs) callconv(.c) u64 {
    _ = args;
    const proc = process.current() orelse return 0;
    return proc.uid;
}

fn sysGetgid(args: SyscallArgs) callconv(.c) u64 {
    _ = args;
    const proc = process.current() orelse return 0;
    return proc.gid;
}

// Signal operations
fn sysKill(args: SyscallArgs) callconv(.c) u64 {
    const pid = std.math.cast(i32, @as(i64, @bitCast(args.arg1))) orelse return toSyscallResult(error.InvalidArgument);
    const sig = std.math.cast(i32, @as(i64, @bitCast(args.arg2))) orelse return toSyscallResult(error.InvalidArgument);

    const result = signal.sysKill(pid, sig);
    return toSyscallResult(result);
}

fn sysRtSigaction(args: SyscallArgs) callconv(.c) u64 {
    const sig = std.math.cast(i32, @as(i64, @bitCast(args.arg1))) orelse return toSyscallResult(error.InvalidArgument);
    if (args.arg2 != 0) {
        vmm.validateUserPointer(args.arg2, @sizeOf(signal.SigAction), false) catch |err| return toSyscallResult(err);
    }
    if (args.arg3 != 0) {
        vmm.validateUserPointer(args.arg3, @sizeOf(signal.SigAction), true) catch |err| return toSyscallResult(err);
    }
    const act = if (args.arg2 != 0) @as(?*const signal.SigAction, @ptrFromInt(args.arg2)) else null;
    const oldact = if (args.arg3 != 0) @as(?*signal.SigAction, @ptrFromInt(args.arg3)) else null;

    const result = signal.sysSigaction(sig, act, oldact);
    return toSyscallResult(result);
}

fn sysRtSigprocmask(args: SyscallArgs) callconv(.c) u64 {
    const how = std.math.cast(i32, @as(i64, @bitCast(args.arg1))) orelse return toSyscallResult(error.InvalidArgument);
    if (args.arg2 != 0) {
        vmm.validateUserPointer(args.arg2, @sizeOf(signal.SignalSet), false) catch |err| return toSyscallResult(err);
    }
    if (args.arg3 != 0) {
        vmm.validateUserPointer(args.arg3, @sizeOf(signal.SignalSet), true) catch |err| return toSyscallResult(err);
    }
    const set = if (args.arg2 != 0) @as(?*const signal.SignalSet, @ptrFromInt(args.arg2)) else null;
    const oldset = if (args.arg3 != 0) @as(?*signal.SignalSet, @ptrFromInt(args.arg3)) else null;

    const result = signal.sysSigprocmask(how, set, oldset);
    return toSyscallResult(result);
}

fn sysRtSigpending(args: SyscallArgs) callconv(.c) u64 {
    vmm.validateUserPointer(args.arg1, @sizeOf(signal.SignalSet), true) catch |err| return toSyscallResult(err);
    const set = @as(*signal.SignalSet, @ptrFromInt(args.arg1));

    const result = signal.sysSigpending(set);
    return toSyscallResult(result);
}

// Pipe operations
fn sysPipe(args: SyscallArgs) callconv(.c) u64 {
    vmm.validateUserPointer(args.arg1, @sizeOf([2]i32), true) catch |err| return toSyscallResult(err);
    const pipefd = @as(*[2]i32, @ptrFromInt(args.arg1));

    const result = pipe.sysPipe(pipefd);
    return toSyscallResult(result);
}

fn sysPipe2(args: SyscallArgs) callconv(.c) u64 {
    vmm.validateUserPointer(args.arg1, @sizeOf([2]i32), true) catch |err| return toSyscallResult(err);
    const pipefd = @as(*[2]i32, @ptrFromInt(args.arg1));
    const flags = std.math.cast(u32, args.arg2) orelse return toSyscallResult(error.InvalidArgument);

    const result = pipe.sysPipe2(pipefd, flags);
    return toSyscallResult(result);
}

// Shared memory operations
fn sysShmget(args: SyscallArgs) callconv(.c) u64 {
    const key = std.math.cast(i32, @as(i64, @bitCast(args.arg1))) orelse return toSyscallResult(error.InvalidArgument);
    const size = args.arg2;
    const flags = std.math.cast(i32, @as(i64, @bitCast(args.arg3))) orelse return toSyscallResult(error.InvalidArgument);

    const result = shm.sysShmget(key, size, flags);
    return toSyscallResult(result);
}

fn sysShmat(args: SyscallArgs) callconv(.c) u64 {
    const shmid = std.math.cast(i32, @as(i64, @bitCast(args.arg1))) orelse return toSyscallResult(error.InvalidArgument);
    const addr = if (args.arg2 == 0) null else @as(usize, args.arg2);
    const flags = std.math.cast(i32, @as(i64, @bitCast(args.arg3))) orelse return toSyscallResult(error.InvalidArgument);

    const result = shm.sysShmat(shmid, addr, flags);
    return toSyscallResult(result);
}

fn sysShmdt(args: SyscallArgs) callconv(.c) u64 {
    const addr = args.arg1;

    const result = shm.sysShmdt(addr);
    return toSyscallResult(result);
}

fn sysShmctl(args: SyscallArgs) callconv(.c) u64 {
    const shmid = std.math.cast(i32, @as(i64, @bitCast(args.arg1))) orelse return toSyscallResult(error.InvalidArgument);
    const cmd = std.math.cast(i32, @as(i64, @bitCast(args.arg2))) orelse return toSyscallResult(error.InvalidArgument);
    const buf = if (args.arg3 != 0) @as(?*anyopaque, @ptrFromInt(args.arg3)) else null;

    const result = shm.sysShmctl(shmid, cmd, buf);
    return toSyscallResult(result);
}

// Memory operations
fn sysBrk(args: SyscallArgs) callconv(.c) u64 {
    const addr = args.arg1;

    const proc = process.current() orelse return toSyscallResult(error.NoProcess);

    // If addr is 0, return current program break
    if (addr == 0) {
        return proc.brk_addr;
    }

    // Align address to page boundary with overflow protection
    const page_size: u64 = 4096;
    const added_addr = std.math.add(u64, addr, page_size - 1) catch return proc.brk_addr;
    const aligned_addr = added_addr & ~(page_size - 1);

    // Validate new break address stays within user space and heap bounds
    if (aligned_addr < proc.heap_start or aligned_addr > paging.USER_END) {
        return proc.brk_addr;
    }

    const max_heap: u64 = 0x8000_0000; // 2GB heap limit
    if (aligned_addr - proc.heap_start > max_heap) {
        return proc.brk_addr; // Heap too large
    }

    // Get old break address (page-aligned)
    const old_brk = proc.brk_addr;
    const old_added = std.math.add(u64, old_brk, page_size - 1) catch return proc.brk_addr;
    const old_brk_aligned = old_added & ~(page_size - 1);

    const mapper = &proc.address_space.page_mapper;

    // If expanding, map new pages
    if (aligned_addr > old_brk_aligned) {
        const start_page = old_brk_aligned;
        const page_count = (aligned_addr - old_brk_aligned) / page_size;

        var i: u64 = 0;
        while (i < page_count) : (i += 1) {
            const virt_addr = start_page + (i * page_size);

            // Allocate a physical page
            const phys_page = Basics.heap.page_allocator.alloc(u8, page_size) catch {
                // Rollback on failure: unmap AND free previously allocated physical frames
                var j: u64 = 0;
                while (j < i) : (j += 1) {
                    const rollback_addr = start_page + (j * page_size);
                    if (mapper.translate(rollback_addr)) |rb_phys| {
                        mapper.unmap(rollback_addr) catch {};
                        const rb_ptr: [*]u8 = @ptrFromInt(rb_phys & ~(page_size - 1));
                        Basics.heap.page_allocator.free(rb_ptr[0..page_size]);
                    } else |_| {
                        mapper.unmap(rollback_addr) catch {};
                    }
                }
                return proc.brk_addr; // Return old break on failure
            };

            // Zero the page
            @memset(phys_page, 0);

            const phys_addr = @intFromPtr(phys_page.ptr);

            // Map the page (readable, writable, user-accessible)
            mapper.map(virt_addr, phys_addr, .{
                .writable = true,
                .user = true,
                .no_execute = true, // Heap should not be executable
            }) catch {
                // Rollback on failure: free current page + previously mapped frames
                Basics.heap.page_allocator.free(phys_page);
                var j: u64 = 0;
                while (j < i) : (j += 1) {
                    const rollback_addr = start_page + (j * page_size);
                    if (mapper.translate(rollback_addr)) |rb_phys| {
                        mapper.unmap(rollback_addr) catch {};
                        const rb_ptr: [*]u8 = @ptrFromInt(rb_phys & ~(page_size - 1));
                        Basics.heap.page_allocator.free(rb_ptr[0..page_size]);
                    } else |_| {
                        mapper.unmap(rollback_addr) catch {};
                    }
                }
                return proc.brk_addr;
            };
        }
    } else if (aligned_addr < old_brk_aligned) {
        // Shrinking - unmap and free pages
        const page_count = (old_brk_aligned - aligned_addr) / page_size;
        var i: u64 = 0;

        while (i < page_count) : (i += 1) {
            const virt_addr = aligned_addr + (i * page_size);

            // Get physical address before unmapping
            const phys_addr = mapper.translate(virt_addr) catch {
                continue;
            };

            // Unmap the page
            mapper.unmap(virt_addr) catch {
                continue;
            };

            // Free the physical page
            const page_ptr: [*]u8 = @ptrFromInt(phys_addr & ~(page_size - 1));
            Basics.heap.page_allocator.free(page_ptr[0..page_size]);
        }

        // TLB shootdown for unmapped range
        paging.tlbShootdownRange(aligned_addr, old_brk_aligned - aligned_addr);
    }

    // Update program break
    proc.brk_addr = aligned_addr;

    return proc.brk_addr;
}

fn sysMmap(args: SyscallArgs) callconv(.c) u64 {
    const addr = args.arg1;
    const length = args.arg2;
    const prot = std.math.cast(u32, args.arg3) orelse return toSyscallResult(error.InvalidArgument);
    const flags = std.math.cast(u32, args.arg4) orelse return toSyscallResult(error.InvalidArgument);
    const fd = std.math.cast(i32, @as(i64, @bitCast(args.arg5))) orelse return toSyscallResult(error.InvalidArgument);
    const offset = args.arg6;

    const proc = process.current() orelse return toSyscallResult(error.NoProcess);

    // Validate length and align without u64 overflow
    const page_size: u64 = 4096;
    const max_mmap_size: u64 = 0x8000_0000; // 2 GiB cap per mapping
    if (length == 0 or length > max_mmap_size) {
        return toSyscallResult(error.InvalidArgument);
    }
    const added_len = std.math.add(u64, length, page_size - 1) catch return toSyscallResult(error.InvalidArgument);
    const aligned_length = added_len & ~(page_size - 1);
    if (aligned_length == 0 or aligned_length > max_mmap_size) {
        return toSyscallResult(error.InvalidArgument);
    }

    // Protection flags
    const PROT_READ: u32 = 0x1;
    const PROT_WRITE: u32 = 0x2;
    const PROT_EXEC: u32 = 0x4;
    _ = PROT_READ;

    // Enforce W^X: never map writable + executable memory
    if ((prot & PROT_WRITE) != 0 and (prot & PROT_EXEC) != 0) {
        return toSyscallResult(error.PermissionDenied);
    }

    // Mapping flags
    const MAP_SHARED: u32 = 0x01;
    const MAP_PRIVATE: u32 = 0x02;
    const MAP_FIXED: u32 = 0x10;
    const MAP_ANONYMOUS: u32 = 0x20;

    const is_anonymous = (flags & MAP_ANONYMOUS) != 0;
    const is_fixed = (flags & MAP_FIXED) != 0;
    const is_shared = (flags & MAP_SHARED) != 0;
    const is_private = (flags & MAP_PRIVATE) != 0;

    _ = is_shared;

    // Determine and validate mapping address strictly within user address space [page_size, USER_END]
    var map_addr: u64 = addr;

    if (is_fixed) {
        if (addr < page_size or (addr & (page_size - 1)) != 0) {
            return toSyscallResult(error.InvalidArgument);
        }
        if (addr > paging.USER_END or aligned_length > paging.USER_END - addr) {
            return toSyscallResult(error.InvalidArgument);
        }
    } else {
        // Find free region in address space
        map_addr = proc.findFreeVirtualRegion(aligned_length) catch {
            return toSyscallResult(error.OutOfMemory);
        };
        if (map_addr < page_size or map_addr > paging.USER_END or aligned_length > paging.USER_END - map_addr) {
            return toSyscallResult(error.OutOfMemory);
        }
    }

    // Validate file descriptor for file-backed mappings
    if (!is_anonymous) {
        const file = proc.getFile(fd) orelse return toSyscallResult(error.InvalidArgument);
        _ = file;
        _ = offset;
        // File-backed mappings will be handled on page fault (demand paging)
    }

    // Track the virtual memory mapping
    proc.addMemoryMapping(map_addr, aligned_length, prot, flags, if (is_anonymous) null else fd) catch {
        return toSyscallResult(error.OutOfMemory);
    };

    const mapper = &proc.address_space.page_mapper;

    // For anonymous mappings, allocate and map physical pages
    if (is_anonymous) {
        const page_count = aligned_length / page_size;
        var i: u64 = 0;

        while (i < page_count) : (i += 1) {
            const virt_addr = map_addr + (i * page_size);

            // Allocate a physical page
            const phys_page = Basics.heap.page_allocator.alloc(u8, page_size) catch {
                // Rollback on failure - unmap AND free already allocated physical pages
                var j: u64 = 0;
                while (j < i) : (j += 1) {
                    const rb_virt = map_addr + (j * page_size);
                    if (mapper.translate(rb_virt)) |rb_phys| {
                        mapper.unmap(rb_virt) catch {};
                        const rb_ptr: [*]u8 = @ptrFromInt(rb_phys & ~(page_size - 1));
                        Basics.heap.page_allocator.free(rb_ptr[0..page_size]);
                    } else |_| {
                        mapper.unmap(rb_virt) catch {};
                    }
                }
                proc.removeMemoryMapping(map_addr, aligned_length) catch {};
                return toSyscallResult(error.OutOfMemory);
            };

            // Zero the page for security (anonymous mappings should be zeroed)
            @memset(phys_page, 0);

            const phys_addr = @intFromPtr(phys_page.ptr);

            // Map the physical page to virtual address
            mapper.map(virt_addr, phys_addr, .{
                .writable = (prot & PROT_WRITE) != 0,
                .user = true, // User-accessible
                .no_execute = (prot & PROT_EXEC) == 0,
            }) catch {
                // Rollback on failure - free current page and all previously mapped pages
                Basics.heap.page_allocator.free(phys_page);
                var j: u64 = 0;
                while (j < i) : (j += 1) {
                    const rb_virt = map_addr + (j * page_size);
                    if (mapper.translate(rb_virt)) |rb_phys| {
                        mapper.unmap(rb_virt) catch {};
                        const rb_ptr: [*]u8 = @ptrFromInt(rb_phys & ~(page_size - 1));
                        Basics.heap.page_allocator.free(rb_ptr[0..page_size]);
                    } else |_| {
                        mapper.unmap(rb_virt) catch {};
                    }
                }
                proc.removeMemoryMapping(map_addr, aligned_length) catch {};
                return toSyscallResult(error.OutOfMemory);
            };

            // For MAP_PRIVATE, mark page as copy-on-write ready
            // (actual COW happens on fork, not here)
            _ = is_private;
        }
    }

    return map_addr;
}

fn sysMunmap(args: SyscallArgs) callconv(.c) u64 {
    const addr = args.arg1;
    const length = args.arg2;

    const proc = process.current() orelse return toSyscallResult(error.NoProcess);

    // Validate address alignment and user-space bounds (never allow unmapping null/kernel pages)
    const page_size: u64 = 4096;
    if (addr < page_size or (addr & (page_size - 1)) != 0) {
        return toSyscallResult(error.InvalidArgument);
    }

    // Validate length and align without u64 overflow
    if (length == 0) {
        return toSyscallResult(error.InvalidArgument);
    }
    const added_len = std.math.add(u64, length, page_size - 1) catch return toSyscallResult(error.InvalidArgument);
    const aligned_length = added_len & ~(page_size - 1);
    if (aligned_length == 0 or addr > paging.USER_END or aligned_length > paging.USER_END - addr) {
        return toSyscallResult(error.InvalidArgument);
    }

    const mapper = &proc.address_space.page_mapper;

    // Only unmap pages belonging to tracked user VMAs
    const page_count = aligned_length / page_size;
    var i: u64 = 0;

    while (i < page_count) : (i += 1) {
        const virt_addr = addr + (i * page_size);
        if (proc.address_space.findVma(virt_addr) == null) {
            continue;
        }

        // Get physical address before unmapping (for freeing)
        const phys_addr = mapper.translate(virt_addr) catch {
            // Page not mapped, skip
            continue;
        };

        // Unmap the page
        mapper.unmap(virt_addr) catch {
            // Already unmapped or error, continue
            continue;
        };

        // Free the physical page
        const page_ptr: [*]u8 = @ptrFromInt(phys_addr & ~(page_size - 1));
        Basics.heap.page_allocator.free(page_ptr[0..page_size]);
    }

    // Perform TLB shootdown for the unmapped range
    paging.tlbShootdownRange(addr, aligned_length);

    // Remove memory mapping from process tracking
    proc.removeMemoryMapping(addr, aligned_length) catch {
        // Already removed or never existed, not an error
    };

    return 0;
}

// Scheduling operations
fn sysSchedYield(args: SyscallArgs) callconv(.c) u64 {
    _ = args;
    // Yield CPU to next runnable process
    sched.schedule();
    return 0;
}

fn sysNanosleep(args: SyscallArgs) callconv(.c) u64 {
    const Timespec = extern struct {
        tv_sec: i64,
        tv_nsec: i64,
    };

    vmm.validateUserPointer(args.arg1, @sizeOf(Timespec), false) catch |err| return toSyscallResult(err);
    if (args.arg2 != 0) {
        vmm.validateUserPointer(args.arg2, @sizeOf(Timespec), true) catch |err| return toSyscallResult(err);
    }
    const req = @as(*const Timespec, @ptrFromInt(args.arg1));
    const rem = if (args.arg2 != 0) @as(*Timespec, @ptrFromInt(args.arg2)) else null;

    const proc = process.current() orelse return toSyscallResult(error.NoProcess);

    // Validate timespec
    if (req.tv_sec < 0 or req.tv_nsec < 0 or req.tv_nsec >= 1_000_000_000) {
        return toSyscallResult(error.InvalidArgument);
    }

    // Convert to nanoseconds
    const sleep_ns = @as(u64, @intCast(req.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(req.tv_nsec));

    // Calculate wake time using hardware timer
    const current_ns = getMonotonicTime();
    const wake_time = current_ns + sleep_ns;

    // Set process to sleeping state with wake time
    proc.state = .Sleeping;
    proc.wake_time = wake_time;

    // Register with timer subsystem for wakeup
    timer.registerSleepingProcess(proc, wake_time) catch {};

    // Yield to scheduler - will switch to another process
    sched.schedule();

    // When we resume, check if we were interrupted
    const actual_wake = getMonotonicTime();
    if (actual_wake < wake_time) {
        // We were interrupted early (e.g., by signal)
        if (rem) |remaining| {
            const remaining_ns = wake_time - actual_wake;
            remaining.tv_sec = @intCast(remaining_ns / 1_000_000_000);
            remaining.tv_nsec = @intCast(remaining_ns % 1_000_000_000);
        }
        return toSyscallResult(error.Interrupted);
    }

    // Sleep completed normally
    if (rem) |remaining| {
        remaining.tv_sec = 0;
        remaining.tv_nsec = 0;
    }

    return 0;
}

// Helper function to get monotonic time in nanoseconds
fn getMonotonicTime() u64 {
    // Read Time Stamp Counter (TSC) - high precision hardware timer
    const tsc = readTSC();

    // Convert TSC to nanoseconds using calibrated frequency
    // TSC frequency is calibrated during boot (typically 2-4 GHz)
    const tsc_freq = timer.getTscFrequency();
    if (tsc_freq == 0) {
        // Fallback if not calibrated - assume 3 GHz
        return tsc / 3;
    }

    // Calculate: (tsc * 1_000_000_000) / tsc_freq
    // Using 128-bit arithmetic to avoid overflow
    const ns_per_cycle = @as(u128, 1_000_000_000);
    const tsc_128 = @as(u128, tsc);
    const freq_128 = @as(u128, tsc_freq);

    return @intCast((tsc_128 * ns_per_cycle) / freq_128);
}

// Read Time Stamp Counter using RDTSC instruction
inline fn readTSC() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;

    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );

    return (@as(u64, hi) << 32) | lo;
}

// Time operations
fn sysGettimeofday(args: SyscallArgs) callconv(.c) u64 {
    const Timeval = extern struct {
        tv_sec: i64,
        tv_usec: i64,
    };

    const Timezone = extern struct {
        tz_minuteswest: i32,
        tz_dsttime: i32,
    };

    if (args.arg1 != 0) {
        vmm.validateUserPointer(args.arg1, @sizeOf(Timeval), true) catch |err| return toSyscallResult(err);
    }
    if (args.arg2 != 0) {
        vmm.validateUserPointer(args.arg2, @sizeOf(Timezone), true) catch |err| return toSyscallResult(err);
    }
    const tv = if (args.arg1 != 0) @as(*Timeval, @ptrFromInt(args.arg1)) else null;
    const tz = if (args.arg2 != 0) @as(*Timezone, @ptrFromInt(args.arg2)) else null;

    // Get current Unix timestamp
    const current_ns = getRealTime();
    const seconds = current_ns / 1_000_000_000;
    const nanoseconds = current_ns % 1_000_000_000;
    const microseconds = nanoseconds / 1000;

    // Fill timeval structure
    if (tv) |timeval| {
        timeval.tv_sec = @intCast(seconds);
        timeval.tv_usec = @intCast(microseconds);
    }

    // Fill timezone structure (deprecated, usually NULL)
    if (tz) |timezone| {
        timezone.tz_minuteswest = 0;
        timezone.tz_dsttime = 0;
    }

    return 0;
}

// Helper function to get real time (Unix epoch) in nanoseconds
fn getRealTime() u64 {
    // Read base time from RTC (Real Time Clock)
    const rtc_time = readRtcTime();

    // Add elapsed time from monotonic clock since boot
    return rtc_time + getMonotonicTime();
}

// Read Real Time Clock (CMOS RTC at ports 0x70/0x71)
fn readRtcTime() u64 {
    // Wait for RTC update to complete
    while (readRtcRegister(0x0A) & 0x80 != 0) {}

    // Read RTC registers (BCD format)
    const seconds = bcdToBinary(readRtcRegister(0x00));
    const minutes = bcdToBinary(readRtcRegister(0x02));
    const hours = bcdToBinary(readRtcRegister(0x04));
    const day = bcdToBinary(readRtcRegister(0x07));
    const month = bcdToBinary(readRtcRegister(0x08));
    const year = bcdToBinary(readRtcRegister(0x09));

    // Convert to Unix timestamp (simplified - assumes 20xx year)
    const full_year = @as(u64, year) + 2000;

    // Days since Unix epoch (Jan 1, 1970)
    var days: u64 = 0;

    // Add days for complete years
    var y: u64 = 1970;
    while (y < full_year) : (y += 1) {
        if (isLeapYear(y)) {
            days += 366;
        } else {
            days += 365;
        }
    }

    // Days in each month
    const days_in_month = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

    // Add days for complete months
    var m: usize = 1;
    while (m < month) : (m += 1) {
        days += days_in_month[m - 1];
        if (m == 2 and isLeapYear(full_year)) {
            days += 1;
        }
    }

    // Add remaining days
    days += day - 1;

    // Convert to nanoseconds
    const total_seconds = days * 86400 + @as(u64, hours) * 3600 + @as(u64, minutes) * 60 + @as(u64, seconds);
    return total_seconds * 1_000_000_000;
}

fn readRtcRegister(reg: u8) u8 {
    // Select register
    asm volatile ("outb %[val], $0x70"
        :
        : [val] "{al}" (reg),
    );
    // Read value
    var value: u8 = undefined;
    asm volatile ("inb $0x71, %[result]"
        : [result] "={al}" (value),
    );
    return value;
}

fn bcdToBinary(bcd: u8) u8 {
    return (bcd & 0x0F) + ((bcd >> 4) * 10);
}

fn isLeapYear(year: u64) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

fn sysClockGettime(args: SyscallArgs) callconv(.c) u64 {
    const Timespec = extern struct {
        tv_sec: i64,
        tv_nsec: i64,
    };

    // Clock IDs (POSIX)
    const CLOCK_REALTIME: i32 = 0;
    const CLOCK_MONOTONIC: i32 = 1;
    const CLOCK_PROCESS_CPUTIME_ID: i32 = 2;
    const CLOCK_THREAD_CPUTIME_ID: i32 = 3;
    const CLOCK_MONOTONIC_RAW: i32 = 4;
    const CLOCK_REALTIME_COARSE: i32 = 5;
    const CLOCK_MONOTONIC_COARSE: i32 = 6;
    const CLOCK_BOOTTIME: i32 = 7;

    const clock_id = @as(i32, @intCast(args.arg1));
    const tp = @as(*Timespec, @ptrFromInt(args.arg2));

    var time_ns: u64 = undefined;

    switch (clock_id) {
        CLOCK_REALTIME, CLOCK_REALTIME_COARSE => {
            // Real time (Unix epoch)
            time_ns = getRealTime();
        },
        CLOCK_MONOTONIC, CLOCK_MONOTONIC_RAW, CLOCK_MONOTONIC_COARSE, CLOCK_BOOTTIME => {
            // Monotonic time (since boot)
            time_ns = getMonotonicTime();
        },
        CLOCK_PROCESS_CPUTIME_ID => {
            // Process CPU time
            const proc = process.current() orelse return toSyscallResult(error.NoProcess);
            time_ns = proc.cpu_time_ns;
        },
        CLOCK_THREAD_CPUTIME_ID => {
            // Thread CPU time (for now, same as process)
            const proc = process.current() orelse return toSyscallResult(error.NoProcess);
            time_ns = proc.cpu_time_ns;
        },
        else => {
            return toSyscallResult(error.InvalidArgument);
        },
    }

    const seconds = time_ns / 1_000_000_000;
    const nanoseconds = time_ns % 1_000_000_000;

    tp.tv_sec = @intCast(seconds);
    tp.tv_nsec = @intCast(nanoseconds);

    return 0;
}

/// Register all system call handlers
pub fn registerAllHandlers(table: *SyscallTable) void {
    // File operations
    table.register(.Read, sysRead);
    table.register(.Write, sysWrite);
    table.register(.Open, sysOpen);
    table.register(.Close, sysClose);

    // Process operations
    table.register(.Exit, sysExit);
    table.register(.Fork, sysFork);
    table.register(.Getpid, sysGetpid);
    table.register(.Getppid, sysGetppid);
    table.register(.Getuid, sysGetuid);
    table.register(.Getgid, sysGetgid);

    // Signal operations
    table.register(.Kill, sysKill);
    table.register(.RtSigaction, sysRtSigaction);
    table.register(.RtSigprocmask, sysRtSigprocmask);
    table.register(.RtSigpending, sysRtSigpending);

    // Pipe operations
    table.register(.Pipe, sysPipe);
    table.register(.Pipe2, sysPipe2);

    // Shared memory operations
    table.register(.Shmget, sysShmget);
    table.register(.Shmat, sysShmat);
    table.register(.Shmdt, sysShmdt);
    table.register(.Shmctl, sysShmctl);

    // Memory operations
    table.register(.Brk, sysBrk);
    table.register(.Mmap, sysMmap);
    table.register(.Munmap, sysMunmap);

    // Scheduling
    table.register(.Sched_yield, sysSchedYield);
    table.register(.Nanosleep, sysNanosleep);

    // Time operations
    table.register(.Gettimeofday, sysGettimeofday);
    table.register(.Clock_gettime, sysClockGettime);
}

/// Register default system call handlers (deprecated - use registerAllHandlers)
pub fn registerDefaultHandlers(table: *SyscallTable) void {
    registerAllHandlers(table);
}

// ============================================================================
// Per-CPU System Call State
// ============================================================================

pub const SyscallState = struct {
    kernel_rsp: u64,
    user_rsp: u64,

    pub fn init(kernel_stack: u64) SyscallState {
        return .{
            .kernel_rsp = kernel_stack,
            .user_rsp = 0,
        };
    }

    /// Load syscall state into GS segment
    pub fn load(self: *const SyscallState) void {
        // This would use WRGSBASE to set GS base to point to this structure
        // For now, just a placeholder
        _ = self;
    }
};

// Tests
test "syscall number conversion" {
    const num = SyscallNumber.Write;
    try Basics.testing.expectEqual(@as(u64, 2), @intFromEnum(num));
}

test "syscall table" {
    var table = SyscallTable.init();

    table.register(.Exit, sysExit);

    const handler = table.get(@intFromEnum(SyscallNumber.Exit));
    try Basics.testing.expect(handler != null);

    table.unregister(.Exit);
    const handler2 = table.get(@intFromEnum(SyscallNumber.Exit));
    try Basics.testing.expect(handler2 == null);
}
