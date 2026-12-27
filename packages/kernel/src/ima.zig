// Home Programming Language - Integrity Measurement Architecture (IMA)
// File integrity checking and measurement for secure boot

const Basics = @import("basics");
const std = @import("std");
const crypto = @import("crypto.zig");
const sync = @import("sync.zig");
const lockdown = @import("lockdown.zig");
const capabilities = @import("capabilities.zig");
const process = @import("process.zig");

/// IMA measurement list entry
pub const ImaEntry = struct {
    /// Template name (e.g., "ima-ng-sha256")
    template: []const u8,
    /// Owned file path (freed in deinit)
    path: []u8,
    /// File hash (SHA-256)
    hash: [32]u8,
    /// Length-prefixed SHA-256 template hash
    template_hash: [32]u8,
};

/// Signed/trusted reference digest entry for IMA verification
pub const ReferenceDigest = struct {
    path: []u8,
    expected_hash: [32]u8,
};

/// Global measurement list & reference digest policy
var measurement_list: Basics.ArrayList(ImaEntry) = undefined;
var reference_digests: Basics.ArrayList(ReferenceDigest) = undefined;
var ima_allocator: Basics.Allocator = undefined;
var measurement_list_initialized: bool = false;
var measurement_lock = sync.Spinlock.init();

fn computeTemplateHash(path: []const u8, file_hash: [32]u8) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(path.len), .little);
    hasher.update(&len_buf);
    hasher.update(path);
    std.mem.writeInt(u32, &len_buf, 32, .little);
    hasher.update(&len_buf);
    hasher.update(&file_hash);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

/// Initialize IMA subsystem
pub fn init(allocator: Basics.Allocator) !void {
    measurement_lock.acquire();
    defer measurement_lock.release();

    if (!measurement_list_initialized) {
        ima_allocator = allocator;
        measurement_list = Basics.ArrayList(ImaEntry).empty;
        reference_digests = Basics.ArrayList(ReferenceDigest).empty;
        measurement_list_initialized = true;
    }
}

/// Release all IMA measurement & reference memory
pub fn deinit() void {
    measurement_lock.acquire();
    defer measurement_lock.release();

    if (!measurement_list_initialized) return;

    for (measurement_list.items) |entry| {
        ima_allocator.free(entry.path);
    }
    measurement_list.deinit(ima_allocator);

    for (reference_digests.items) |ref| {
        ima_allocator.free(ref.path);
    }
    reference_digests.deinit(ima_allocator);

    measurement_list_initialized = false;
}

/// Register a trusted reference SHA-256 digest for a file path (requires CAP_SYS_ADMIN and non-lockdown)
pub fn registerReferenceDigest(path: []const u8, expected_hash: [32]u8) !void {
    if (lockdown.getLevel() != .NONE) {
        return error.LockedDown;
    }
    if (process.getCurrentProcess() != null and !capabilities.hasCapability(.CAP_SYS_ADMIN)) {
        return error.PermissionDenied;
    }

    measurement_lock.acquire();
    defer measurement_lock.release();

    if (!measurement_list_initialized) {
        return error.ImaNotInitialized;
    }

    for (reference_digests.items) |*ref| {
        if (Basics.mem.eql(u8, ref.path, path)) {
            ref.expected_hash = expected_hash;
            return;
        }
    }

    const owned_path = try ima_allocator.dupe(u8, path);
    errdefer ima_allocator.free(owned_path);

    try reference_digests.append(ima_allocator, .{
        .path = owned_path,
        .expected_hash = expected_hash,
    });
}

/// Measure a file and add to IMA log
pub fn measureFile(path: []const u8, data: []const u8) !void {
    if (path.len == 0 or path.len > 4096) return error.PathTooLong;

    // Calculate file hash (SHA-256) and length-prefixed SHA-256 template hash
    const file_hash = crypto.sha256(data);
    const template_hash = computeTemplateHash(path, file_hash);

    measurement_lock.acquire();
    defer measurement_lock.release();

    if (!measurement_list_initialized) {
        return error.ImaNotInitialized;
    }

    // Duplicate path so the measurement list never holds a dangling caller slice
    const owned_path = try ima_allocator.dupe(u8, path);
    errdefer ima_allocator.free(owned_path);

    const entry = ImaEntry{
        .template = "ima-ng-sha256",
        .path = owned_path,
        .hash = file_hash,
        .template_hash = template_hash,
    };

    try measurement_list.append(ima_allocator, entry);

    const hash_hex = std.fmt.bytesToHex(file_hash[0..4], .lower);
    Basics.debug.print("IMA: Measured {s} (hash: {s}...)\n", .{ owned_path, hash_hex[0..] });
}

/// Get measurement count
pub fn getMeasurementCount() usize {
    measurement_lock.acquire();
    defer measurement_lock.release();

    if (!measurement_list_initialized) return 0;
    return measurement_list.items.len;
}

/// Verify IMA measurements against template integrity and registered reference digests
pub fn verifyMeasurements() !bool {
    measurement_lock.acquire();
    defer measurement_lock.release();

    if (!measurement_list_initialized) {
        return error.ImaNotInitialized;
    }

    const zero_hash: [32]u8 = @splat(0);

    for (measurement_list.items) |entry| {
        // Reject all-zero file hash
        if (std.crypto.timing_safe.eql([32]u8, entry.hash, zero_hash)) {
            Basics.debug.print("IMA: Invalid all-zero measurement for {s}\n", .{entry.path});
            return false;
        }

        // Recompute and verify length-prefixed SHA-256 template hash
        const expected_template = computeTemplateHash(entry.path, entry.hash);
        if (!std.crypto.timing_safe.eql([32]u8, entry.template_hash, expected_template)) {
            Basics.debug.print("IMA: Template hash mismatch for {s}\n", .{entry.path});
            return false;
        }

        // Enforce registered reference digest if policy defines one for this path
        for (reference_digests.items) |ref| {
            if (Basics.mem.eql(u8, ref.path, entry.path)) {
                if (!std.crypto.timing_safe.eql([32]u8, entry.hash, ref.expected_hash)) {
                    Basics.debug.print("IMA: Reference digest mismatch for {s}\n", .{entry.path});
                    return false;
                }
                break;
            }
        }
    }

    Basics.debug.print("IMA: Verified {} measurements\n", .{measurement_list.items.len});
    return true;
}

test "ima - basic test" {
    const testing = Basics.testing;
    const allocator = testing.allocator;

    try init(allocator);
    defer deinit();

    const test_data = "Hello, IMA!";
    try registerReferenceDigest("/test/file.txt", crypto.sha256(test_data));
    try measureFile("/test/file.txt", test_data);

    try testing.expect(try verifyMeasurements());
    try testing.expectEqual(@as(usize, 1), getMeasurementCount());
}

test "ima - multiple measurements" {
    const testing = Basics.testing;
    const allocator = testing.allocator;

    try init(allocator);
    defer deinit();

    try measureFile("/bin/init", "init binary");
    try measureFile("/bin/sh", "shell binary");
    try measureFile("/etc/config", "config file");

    try testing.expect(try verifyMeasurements());
    try testing.expectEqual(@as(usize, 3), getMeasurementCount());
}
