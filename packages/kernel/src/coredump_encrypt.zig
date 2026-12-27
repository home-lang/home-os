// Home OS Kernel - Encrypted Core Dumps
// Prevents sensitive data leakage through core dumps

const std = @import("std");
const Basics = @import("basics");
const sync = @import("sync.zig");
const atomic = @import("atomic.zig");
const audit = @import("audit.zig");
const random = @import("random.zig");
const dm_crypt = @import("dm_crypt.zig");
const capabilities = @import("capabilities.zig");
const lockdown = @import("lockdown.zig");
const kheap = @import("kheap.zig");

pub const CoredumpPolicy = enum(u8) {
    DISABLED = 0,
    ENCRYPTED = 1,
    PLAIN = 2, // Not recommended
};

pub const EncryptedCoredump = struct {
    /// Encryption key (256-bit ChaCha20-Poly1305 key in key_material[0..32])
    key: dm_crypt.EncryptionKey,
    /// AEAD nonce
    nonce: [12]u8,
    /// Poly1305 authentication tag
    tag: [16]u8,
    /// Encrypted data
    encrypted_data: []u8,
    /// Process info
    pid: u32,
    uid: u32,
    /// Timestamp
    timestamp: u64,
    /// Policy
    policy: atomic.AtomicU8,
    /// Kernel allocator for encrypted coredump buffer
    allocator: Basics.Allocator,

    pub fn init(policy: CoredumpPolicy) EncryptedCoredump {
        return initWithAllocator(kheap.allocator(), policy);
    }

    pub fn initWithAllocator(allocator: Basics.Allocator, policy: CoredumpPolicy) EncryptedCoredump {
        return .{
            .key = dm_crypt.EncryptionKey.init(.CHACHA20),
            .nonce = @as([12]u8, @splat(0)),
            .tag = @as([16]u8, @splat(0)),
            .encrypted_data = &[_]u8{},
            .pid = 0,
            .uid = 0,
            .timestamp = 0,
            .policy = atomic.AtomicU8.init(@intFromEnum(policy)),
            .allocator = allocator,
        };
    }

    /// Release encrypted payload and zero all key material
    pub fn deinit(self: *EncryptedCoredump) void {
        if (self.encrypted_data.len > 0) {
            std.crypto.secureZero(u8, self.encrypted_data);
            self.allocator.free(self.encrypted_data);
            self.encrypted_data = &[_]u8{};
        }
        self.key.erase();
        std.crypto.secureZero(u8, &self.nonce);
        std.crypto.secureZero(u8, &self.tag);
    }

    pub fn encrypt(self: *EncryptedCoredump, plaintext: []const u8) !void {
        // Enforce kernel lockdown and both instance & global coredump policies
        try lockdown.checkAllowed(.CRASH_DUMPS);
        const inst_policy: CoredumpPolicy = @enumFromInt(self.policy.load(.Acquire));
        if (inst_policy == .DISABLED or getPolicy() == .DISABLED) {
            return error.CoredumpDisabled;
        }

        // Free any previously allocated coredump payload to prevent leaks
        if (self.encrypted_data.len > 0) {
            std.crypto.secureZero(u8, self.encrypted_data);
            self.allocator.free(self.encrypted_data);
            self.encrypted_data = &[_]u8{};
        }

        self.key.generate();
        for (&self.nonce) |*byte| {
            byte.* = @truncate(random.getRandom());
        }

        const out = try self.allocator.alloc(u8, plaintext.len);
        errdefer {
            std.crypto.secureZero(u8, out);
            self.allocator.free(out);
        }

        var aad: [8]u8 = undefined;
        std.mem.writeInt(u32, aad[0..4], self.pid, .little);
        std.mem.writeInt(u32, aad[4..8], self.uid, .little);

        const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
        Aead.encrypt(out, &self.tag, plaintext, &aad, self.nonce, self.key.key_material[0..32].*);

        self.encrypted_data = out;
        self.timestamp = @import("timer.zig").getNanoseconds();
        audit.logSecurityViolation("Core dump encrypted");
    }

    pub fn decrypt(self: *const EncryptedCoredump, out_plaintext: []u8) !void {
        if (out_plaintext.len != self.encrypted_data.len) {
            return error.InvalidBufferLength;
        }
        var aad: [8]u8 = undefined;
        std.mem.writeInt(u32, aad[0..4], self.pid, .little);
        std.mem.writeInt(u32, aad[4..8], self.uid, .little);

        const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
        Aead.decrypt(out_plaintext, self.encrypted_data, self.tag, &aad, self.nonce, self.key.key_material[0..32].*) catch {
            std.crypto.secureZero(u8, out_plaintext);
            return error.AuthenticationFailed;
        };
    }
};

var global_policy: atomic.AtomicU8 = atomic.AtomicU8.init(@intFromEnum(CoredumpPolicy.ENCRYPTED));

pub fn setPolicy(policy: CoredumpPolicy) !void {
    if (!capabilities.hasCapability(.CAP_SYS_ADMIN)) {
        return error.PermissionDenied;
    }
    global_policy.store(@intFromEnum(policy), .Release);
    audit.logSecurityViolation("Coredump policy changed");
}

pub fn getPolicy() CoredumpPolicy {
    return @enumFromInt(global_policy.load(.Acquire));
}
