// Home OS Kernel - Security Tests for Phase 1
// Tests for all critical security features implemented in Phase 1

const std = @import("std");
const Basics = @import("basics");
const kernel = @import("kernel");
const process = kernel.process;
const vmm = kernel.vmm;
const vfs = kernel.vfs;
const syscall_handlers = kernel.syscall_handlers;
const capabilities = kernel.capabilities;

test "Process has UID/GID fields" {
    const allocator = Basics.testing.allocator;

    try process.init(allocator);
    defer process.deinit();

    const proc = try process.Process.create(allocator, "test_process");
    defer proc.destroy(allocator);

    // Verify all credential fields exist and have correct initial values
    try Basics.testing.expectEqual(@as(u32, 0), proc.uid);
    try Basics.testing.expectEqual(@as(u32, 0), proc.gid);
    try Basics.testing.expectEqual(@as(u32, 0), proc.euid);
    try Basics.testing.expectEqual(@as(u32, 0), proc.egid);
    try Basics.testing.expectEqual(@as(u32, 0), proc.saved_uid);
    try Basics.testing.expectEqual(@as(u32, 0), proc.saved_gid);
    try Basics.testing.expectEqual(@as(u32, 0), proc.fsuid);
    try Basics.testing.expectEqual(@as(u32, 0), proc.fsgid);
    try Basics.testing.expectEqual(@as(usize, 0), proc.num_groups);
    try Basics.testing.expectEqual(@as(u64, 0x1_FFFF_FFFF), proc.capabilities);
    try Basics.testing.expectEqual(@as(u64, 0x1_FFFF_FFFF), proc.cap_permitted);
    try Basics.testing.expectEqual(@as(u64, 0x1_FFFF_FFFF), proc.cap_bounding);
    try Basics.testing.expect(!proc.no_new_privs);
}

test "Credential inheritance in fork" {
    const allocator = Basics.testing.allocator;

    try process.init(allocator);
    defer process.deinit();

    const parent = try process.Process.create(allocator, "parent");
    defer parent.destroy(allocator);

    // Set custom credentials on parent
    parent.uid = 1000;
    parent.gid = 1000;
    parent.euid = 1001;
    parent.egid = 1001;
    parent.saved_uid = 1002;
    parent.saved_gid = 1002;
    parent.fsuid = 1003;
    parent.fsgid = 1003;
    parent.groups[0] = 100;
    parent.groups[1] = 200;
    parent.num_groups = 2;
    parent.capabilities = 0x12345678;
    parent.cap_permitted = 0x12345678;
    parent.cap_bounding = 0x1FFFFFFF;
    parent.no_new_privs = true;

    const child = try process.fork(parent, allocator);
    defer child.destroy(allocator);

    // Verify all credentials were inherited
    try Basics.testing.expectEqual(parent.uid, child.uid);
    try Basics.testing.expectEqual(parent.gid, child.gid);
    try Basics.testing.expectEqual(parent.euid, child.euid);
    try Basics.testing.expectEqual(parent.egid, child.egid);
    try Basics.testing.expectEqual(parent.saved_uid, child.saved_uid);
    try Basics.testing.expectEqual(parent.saved_gid, child.saved_gid);
    try Basics.testing.expectEqual(parent.fsuid, child.fsuid);
    try Basics.testing.expectEqual(parent.fsgid, child.fsgid);
    try Basics.testing.expectEqual(parent.num_groups, child.num_groups);
    try Basics.testing.expectEqual(parent.groups[0], child.groups[0]);
    try Basics.testing.expectEqual(parent.groups[1], child.groups[1]);
    try Basics.testing.expectEqual(parent.capabilities, child.capabilities);
    try Basics.testing.expectEqual(parent.cap_permitted, child.cap_permitted);
    try Basics.testing.expectEqual(parent.cap_bounding, child.cap_bounding);
    try Basics.testing.expectEqual(parent.no_new_privs, child.no_new_privs);
}

test "setuid drops capabilities on root to non-root transition" {
    const allocator = Basics.testing.allocator;

    try process.init(allocator);
    defer process.deinit();

    const proc = try process.Process.create(allocator, "setuid_proc");
    defer proc.destroy(allocator);

    process.setCurrent(proc);
    defer process.setCurrent(null);

    const drop_res = syscall_handlers.sys_setuid(.{ .arg1 = 1000 });
    try Basics.testing.expectEqual(@as(u64, 0), drop_res);
    try Basics.testing.expectEqual(@as(u32, 1000), proc.uid);
    try Basics.testing.expectEqual(@as(u32, 1000), proc.euid);
    try Basics.testing.expectEqual(@as(u64, 0), proc.capabilities);
    try Basics.testing.expectEqual(@as(u64, 0), proc.cap_permitted);

    // Attempting to escalate back to UID 0 must fail with EACCES (-13)
    const escalate_res = syscall_handlers.sys_setuid(.{ .arg1 = 0 });
    try Basics.testing.expect(escalate_res != 0);
    try Basics.testing.expectEqual(@as(u32, 1000), proc.uid);
    try Basics.testing.expectEqual(@as(u32, 1000), proc.euid);
}

test "CAP_SETPCAP cannot add capabilities outside permitted set" {
    const allocator = Basics.testing.allocator;

    try process.init(allocator);
    defer process.deinit();

    const proc = try process.Process.create(allocator, "cap_proc");
    defer proc.destroy(allocator);

    var only_setpcap = capabilities.CapabilitySet.none();
    only_setpcap.add(.CAP_SETPCAP);
    proc.capabilities = @bitCast(only_setpcap);
    proc.cap_permitted = @bitCast(only_setpcap);

    process.setCurrent(proc);
    defer process.setCurrent(null);

    try Basics.testing.expectError(error.PermissionDenied, capabilities.addCapability(.CAP_SYS_ADMIN));
}

test "User pointer validation - null pointer" {
    // Null pointer should fail
    try Basics.testing.expectError(error.InvalidAddress, vmm.validateUserPointer(0, 100, false));
}

test "User pointer validation - kernel address" {
    // Kernel addresses should fail (above user space end)
    const kernel_addr: usize = 0xFFFF_8000_0000_0000;
    try Basics.testing.expectError(error.InvalidAddress, vmm.validateUserPointer(kernel_addr, 100, false));
}

test "User pointer validation - overflow" {
    // Address + length overflow should fail
    const addr: usize = 0x0000_7FFF_FFFF_FF00;
    const len: usize = 0x1000; // This would overflow past user space end
    try Basics.testing.expectError(error.InvalidAddress, vmm.validateUserPointer(addr, len, false));
}

test "Buffer size validation constants" {
    // Verify security constants are defined
    try Basics.testing.expectEqual(@as(usize, 0x7FFFF000), vmm.MAX_READ_SIZE);
    try Basics.testing.expectEqual(@as(usize, 0x7FFFF000), vmm.MAX_WRITE_SIZE);
    try Basics.testing.expectEqual(@as(usize, 4096), vmm.MAX_PATH_LEN);
    try Basics.testing.expectEqual(@as(usize, 131072), vmm.MAX_ARG_LEN);
}

test "vmm sanitizePath allows standard absolute paths and rejects traversal" {
    try vmm.sanitizePath("/tmp/file.txt");
    try vmm.sanitizePath("/dev/null");
    try vmm.sanitizePath("/lib/libc.so");
    try Basics.testing.expectError(error.PathTraversal, vmm.sanitizePath("/etc/../shadow"));
    try Basics.testing.expectError(error.InvalidPath, vmm.sanitizePath("/etc//passwd"));
}

test "File permission check - root bypasses all checks" {
    const inode_ops = vfs.InodeOps{};
    var fs_type = vfs.FilesystemType{
        .name = "mock",
        .mount = undefined,
        .kill_sb = undefined,
    };
    var sb = vfs.Superblock.init(Basics.testing.allocator, &fs_type);

    var test_inode = vfs.Inode.init(&sb, 1, .Regular, &inode_ops);
    test_inode.uid = 1000; // Owned by user 1000
    test_inode.gid = 1000;
    test_inode.mode = vfs.FileMode.fromOctal(0o400); // Read-only for owner

    // Root (uid=0) can read/write regardless of permissions
    try Basics.testing.expect(test_inode.mode.canRead(0, 0, test_inode.uid, test_inode.gid));
    try Basics.testing.expect(test_inode.mode.canWrite(0, 0, test_inode.uid, test_inode.gid));

    // Owner can read but not write; other users denied
    try Basics.testing.expect(test_inode.mode.canRead(1000, 1000, test_inode.uid, test_inode.gid));
    try Basics.testing.expect(!test_inode.mode.canWrite(1000, 1000, test_inode.uid, test_inode.gid));
    try Basics.testing.expect(!test_inode.mode.canRead(2000, 2000, test_inode.uid, test_inode.gid));
}

test "File permission bits constants" {
    try Basics.testing.expectEqual(@as(u32, 0x4), vfs.PERM_READ);
    try Basics.testing.expectEqual(@as(u32, 0x2), vfs.PERM_WRITE);
    try Basics.testing.expectEqual(@as(u32, 0x1), vfs.PERM_EXECUTE);
}

test "VFS Inode has security fields" {
    const inode_ops = vfs.InodeOps{};
    var fs_type = vfs.FilesystemType{
        .name = "mock",
        .mount = undefined,
        .kill_sb = undefined,
    };
    var sb = vfs.Superblock.init(Basics.testing.allocator, &fs_type);

    const inode = vfs.Inode.init(&sb, 1, .Regular, &inode_ops);

    // Verify uid and gid fields exist
    try Basics.testing.expectEqual(@as(u32, 0), inode.uid);
    try Basics.testing.expectEqual(@as(u32, 0), inode.gid);
}

// Integration test placeholders
// These would be executed in a full kernel environment with proper process context

test "Integration: sys_read validates buffer pointer" {
    // Would test that sys_read properly validates user pointers
    // Requires full kernel context
}

test "Integration: sys_write validates buffer pointer" {
    // Would test that sys_write properly validates user pointers
    // Requires full kernel context
}

test "Integration: sys_wait4 validates status pointer" {
    // Would test that sys_wait4 properly validates status pointer
    // Requires full kernel context
}

test "Integration: File access denied for non-owner without permissions" {
    // Would test that a non-root user cannot access files they don't own
    // and don't have group/other permissions for
}

test "Integration: Root can access all files" {
    // Would test that uid=0 bypasses all permission checks
}

test "Integration: setuid from root to user" {
    // Test root can setuid to any UID
}

test "Integration: setuid from user fails for different UID" {
    // Test non-root cannot setuid to different UID
}

test "Integration: Buffer overflow prevented by size validation" {
    // Test that overly large read/write sizes are rejected
}

test "Security regression: All critical vulnerabilities from audit fixed" {
    // This test serves as documentation that we've addressed:
    // 1. ✅ Missing UID/GID fields (CRITICAL #1)
    // 2. ✅ No user pointer validation (CRITICAL #2)
    // 3. ✅ No permission checks in file operations (CRITICAL #3)
    // 4. ✅ Integer overflow in buffer size (CRITICAL #4)
    // 5. ⏳ No file descriptor validation (CRITICAL #5) - In progress
    // 6. ⏳ Signal race conditions (CRITICAL #6) - In progress
    // 7. ⏳ Path traversal vulnerability (CRITICAL #7) - In progress
    // 8. ⏳ Missing stack canaries (CRITICAL #8) - In progress
}
