// Home OS Kernel - ext4 Filesystem Driver
// Read-only ext4 filesystem implementation

const std = @import("std");
const Basics = @import("basics");
const vfs = @import("vfs.zig");
const sync = @import("sync.zig");

/// Inline sector-based block device abstraction for ext4 I/O.
pub const block = struct {
    pub const BlockError = error{
        InvalidBlockDevice,
        OutOfBounds,
        UnalignedBuffer,
        ReadOnly,
        IoError,
        Unsupported,
    };

    pub const BlockDevice = struct {
        name: []const u8 = "blk0",
        block_size: u32 = 512,
        sector_count: u64 = 0,
        read_only: bool = false,
        ctx: ?*anyopaque = null,
        read_fn: *const fn (ctx: ?*anyopaque, sector: u64, buffer: []u8) anyerror!void,
        write_fn: ?*const fn (ctx: ?*anyopaque, sector: u64, data: []const u8) anyerror!void = null,
        flush_fn: ?*const fn (ctx: ?*anyopaque) anyerror!void = null,

        pub fn read(self: *BlockDevice, sector: u64, buffer: []u8) !void {
            if (self.block_size == 0) return BlockError.InvalidBlockDevice;
            if (buffer.len == 0) return;
            const sectors_needed = std.math.divCeil(u64, @as(u64, @intCast(buffer.len)), self.block_size) catch
                return BlockError.OutOfBounds;
            const end_sector = std.math.add(u64, sector, sectors_needed) catch return BlockError.OutOfBounds;
            if (self.sector_count != 0 and end_sector > self.sector_count) {
                return BlockError.OutOfBounds;
            }
            try self.read_fn(self.ctx, sector, buffer);
        }

        pub fn write(self: *BlockDevice, sector: u64, data: []const u8) !void {
            if (self.block_size == 0) return BlockError.InvalidBlockDevice;
            if (self.read_only) return BlockError.ReadOnly;
            const write_cb = self.write_fn orelse return BlockError.Unsupported;
            if (data.len == 0) return;
            if (data.len % self.block_size != 0) return BlockError.UnalignedBuffer;
            const sectors_needed: u64 = @intCast(data.len / self.block_size);
            const end_sector = std.math.add(u64, sector, sectors_needed) catch return BlockError.OutOfBounds;
            if (self.sector_count != 0 and end_sector > self.sector_count) {
                return BlockError.OutOfBounds;
            }
            try write_cb(self.ctx, sector, data);
        }

        pub fn flush(self: *BlockDevice) !void {
            if (self.flush_fn) |flush_cb| {
                try flush_cb(self.ctx);
            }
        }
    };

    pub const MemoryBlockDevice = struct {
        storage: []u8,
        block_size: u32,

        pub fn init(storage: []u8, block_size: u32) BlockError!MemoryBlockDevice {
            if (block_size == 0 or (storage.len % block_size) != 0) {
                return BlockError.InvalidBlockDevice;
            }
            return .{
                .storage = storage,
                .block_size = block_size,
            };
        }

        pub fn blockDevice(self: *MemoryBlockDevice) BlockDevice {
            return .{
                .name = "memblk0",
                .block_size = self.block_size,
                .sector_count = self.storage.len / self.block_size,
                .read_only = false,
                .ctx = self,
                .read_fn = memRead,
                .write_fn = memWrite,
                .flush_fn = null,
            };
        }

        fn memRead(ctx: ?*anyopaque, sector: u64, buffer: []u8) anyerror!void {
            const self: *MemoryBlockDevice = @ptrCast(@alignCast(ctx orelse return BlockError.InvalidBlockDevice));
            const byte_off = std.math.mul(u64, sector, self.block_size) catch return BlockError.OutOfBounds;
            const byte_end = std.math.add(u64, byte_off, @as(u64, @intCast(buffer.len))) catch return BlockError.OutOfBounds;
            if (byte_end > self.storage.len) return BlockError.OutOfBounds;
            const start: usize = @intCast(byte_off);
            @memcpy(buffer, self.storage[start .. start + buffer.len]);
        }

        fn memWrite(ctx: ?*anyopaque, sector: u64, data: []const u8) anyerror!void {
            const self: *MemoryBlockDevice = @ptrCast(@alignCast(ctx orelse return BlockError.InvalidBlockDevice));
            const byte_off = std.math.mul(u64, sector, self.block_size) catch return BlockError.OutOfBounds;
            const byte_end = std.math.add(u64, byte_off, @as(u64, @intCast(data.len))) catch return BlockError.OutOfBounds;
            if (byte_end > self.storage.len) return BlockError.OutOfBounds;
            const start: usize = @intCast(byte_off);
            @memcpy(self.storage[start .. start + data.len], data);
        }
    };
};

// ============================================================================
// ext4 On-Disk Structures
// ============================================================================

/// ext4 Superblock (1024 bytes at offset 1024)
pub const Ext4Superblock = extern struct {
    s_inodes_count: u32, // Total inodes
    s_blocks_count_lo: u32, // Total blocks (low 32 bits)
    s_r_blocks_count_lo: u32, // Reserved blocks (low)
    s_free_blocks_count_lo: u32, // Free blocks (low)
    s_free_inodes_count: u32, // Free inodes
    s_first_data_block: u32, // First data block
    s_log_block_size: u32, // Block size = 1024 << s_log_block_size
    s_log_cluster_size: u32, // Cluster size
    s_blocks_per_group: u32, // Blocks per group
    s_clusters_per_group: u32, // Clusters per group
    s_inodes_per_group: u32, // Inodes per group
    s_mtime: u32, // Mount time
    s_wtime: u32, // Write time
    s_mnt_count: u16, // Mount count
    s_max_mnt_count: u16, // Max mount count
    s_magic: u16, // Magic number (0xEF53)
    s_state: u16, // Filesystem state
    s_errors: u16, // Error behavior
    s_minor_rev_level: u16, // Minor revision level
    s_lastcheck: u32, // Last check time
    s_checkinterval: u32, // Check interval
    s_creator_os: u32, // Creator OS
    s_rev_level: u32, // Revision level
    s_def_resuid: u16, // Default UID for reserved blocks
    s_def_resgid: u16, // Default GID for reserved blocks

    // ext4 dynamic revision fields
    s_first_ino: u32, // First non-reserved inode
    s_inode_size: u16, // Inode size
    s_block_group_nr: u16, // Block group number of this superblock
    s_feature_compat: u32, // Compatible feature flags
    s_feature_incompat: u32, // Incompatible feature flags
    s_feature_ro_compat: u32, // Read-only compatible feature flags
    s_uuid: [16]u8, // UUID
    s_volume_name: [16]u8, // Volume name
    s_last_mounted: [64]u8, // Last mount path
    s_algorithm_usage_bitmap: u32, // Compression algorithm bitmap

    // Performance hints
    s_prealloc_blocks: u8, // Blocks to preallocate
    s_prealloc_dir_blocks: u8, // Blocks to preallocate for directories
    s_reserved_gdt_blocks: u16, // Reserved GDT blocks for growth

    // Journaling support
    s_journal_uuid: [16]u8, // Journal UUID
    s_journal_inum: u32, // Journal inode
    s_journal_dev: u32, // Journal device
    s_last_orphan: u32, // Head of orphan inode list

    // Directory indexing support
    s_hash_seed: [4]u32, // HTREE hash seed
    s_def_hash_version: u8, // Default hash version
    s_jnl_backup_type: u8, // Journal backup type
    s_desc_size: u16, // Group descriptor size

    // Default mount options
    s_default_mount_opts: u32,
    s_first_meta_bg: u32, // First metablock block group
    s_mkfs_time: u32, // Filesystem creation time
    s_jnl_blocks: [17]u32, // Journal backup blocks

    // 64-bit support
    s_blocks_count_hi: u32, // Total blocks (high 32 bits)
    s_r_blocks_count_hi: u32, // Reserved blocks (high)
    s_free_blocks_count_hi: u32, // Free blocks (high)
    s_min_extra_isize: u16, // Min extra inode size
    s_want_extra_isize: u16, // Desired extra inode size
    s_flags: u32, // Misc flags
    s_raid_stride: u16, // RAID stride
    s_mmp_interval: u16, // MMP interval
    s_mmp_block: u64, // MMP block
    s_raid_stripe_width: u32, // RAID stripe width
    s_log_groups_per_flex: u8, // Flex block group size
    s_checksum_type: u8, // Checksum algorithm
    s_reserved_pad: u16,
    s_kbytes_written: u64, // KB written
    s_snapshot_inum: u32, // Snapshot inode
    s_snapshot_id: u32, // Snapshot ID
    s_snapshot_r_blocks_count: u64, // Reserved blocks for snapshot
    s_snapshot_list: u32, // Snapshot list head inode
    s_error_count: u32, // Error count
    s_first_error_time: u32, // First error time
    s_first_error_ino: u32, // First error inode
    s_first_error_block: u64, // First error block
    s_first_error_func: [32]u8, // First error function
    s_first_error_line: u32, // First error line
    s_last_error_time: u32, // Last error time
    s_last_error_ino: u32, // Last error inode
    s_last_error_line: u32, // Last error line
    s_last_error_block: u64, // Last error block
    s_last_error_func: [32]u8, // Last error function
    s_mount_opts: [64]u8, // Mount options
    s_usr_quota_inum: u32, // User quota inode
    s_grp_quota_inum: u32, // Group quota inode
    s_overhead_blocks: u32, // Overhead blocks
    s_backup_bgs: [2]u32, // Backup block groups
    s_encrypt_algos: [4]u8, // Encryption algorithms
    s_encrypt_pw_salt: [16]u8, // Encryption password salt
    s_lpf_ino: u32, // Lost+found inode
    s_prj_quota_inum: u32, // Project quota inode
    s_checksum_seed: u32, // Checksum seed
    s_reserved: [98]u32, // Padding
    s_checksum: u32, // Superblock checksum

    pub fn getBlockSize(self: *const Ext4Superblock) u32 {
        if (self.s_log_block_size > 6) return 0; // Valid ext4 block sizes: 1 KiB..64 KiB
        return @as(u32, 1024) << @intCast(self.s_log_block_size);
    }

    pub fn getTotalBlocks(self: *const Ext4Superblock) u64 {
        return (@as(u64, self.s_blocks_count_hi) << 32) | self.s_blocks_count_lo;
    }

    pub fn getBlockGroupCount(self: *const Ext4Superblock) u32 {
        if (self.s_blocks_per_group == 0) return 0;
        const total_blocks = self.getTotalBlocks();
        const num = total_blocks +| (@as(u64, self.s_blocks_per_group) - 1);
        const groups = num / @as(u64, self.s_blocks_per_group);
        return if (groups > Basics.math.maxInt(u32)) Basics.math.maxInt(u32) else @intCast(groups);
    }

    pub fn isValid(self: *const Ext4Superblock) bool {
        if (self.s_magic != 0xEF53) return false;
        if (self.s_log_block_size > 6) return false;
        if (self.s_blocks_per_group == 0 or self.s_inodes_per_group == 0 or self.s_inodes_count == 0) return false;
        return true;
    }
};

/// Group Descriptor (32 or 64 bytes)
pub const Ext4GroupDesc = extern struct {
    bg_block_bitmap_lo: u32, // Block bitmap block (low)
    bg_inode_bitmap_lo: u32, // Inode bitmap block (low)
    bg_inode_table_lo: u32, // Inode table block (low)
    bg_free_blocks_count_lo: u16, // Free blocks count (low)
    bg_free_inodes_count_lo: u16, // Free inodes count (low)
    bg_used_dirs_count_lo: u16, // Used directories count (low)
    bg_flags: u16, // Flags
    bg_exclude_bitmap_lo: u32, // Exclude bitmap (low)
    bg_block_bitmap_csum_lo: u16, // Block bitmap checksum (low)
    bg_inode_bitmap_csum_lo: u16, // Inode bitmap checksum (low)
    bg_itable_unused_lo: u16, // Unused inodes count (low)
    bg_checksum: u16, // Group descriptor checksum

    // 64-bit fields (if s_desc_size > 32)
    bg_block_bitmap_hi: u32, // Block bitmap block (high)
    bg_inode_bitmap_hi: u32, // Inode bitmap block (high)
    bg_inode_table_hi: u32, // Inode table block (high)
    bg_free_blocks_count_hi: u16, // Free blocks count (high)
    bg_free_inodes_count_hi: u16, // Free inodes count (high)
    bg_used_dirs_count_hi: u16, // Used directories count (high)
    bg_itable_unused_hi: u16, // Unused inodes count (high)
    bg_exclude_bitmap_hi: u32, // Exclude bitmap (high)
    bg_block_bitmap_csum_hi: u16, // Block bitmap checksum (high)
    bg_inode_bitmap_csum_hi: u16, // Inode bitmap checksum (high)
    bg_reserved: u32,

    pub fn getInodeTable(self: *const Ext4GroupDesc) u64 {
        return (@as(u64, self.bg_inode_table_hi) << 32) | self.bg_inode_table_lo;
    }

    pub fn getBlockBitmap(self: *const Ext4GroupDesc) u64 {
        return (@as(u64, self.bg_block_bitmap_hi) << 32) | self.bg_block_bitmap_lo;
    }

    pub fn getInodeBitmap(self: *const Ext4GroupDesc) u64 {
        return (@as(u64, self.bg_inode_bitmap_hi) << 32) | self.bg_inode_bitmap_lo;
    }
};

/// Inode structure (typically 256 bytes in ext4)
pub const Ext4Inode = extern struct {
    i_mode: u16, // File mode
    i_uid: u16, // Owner UID (low)
    i_size_lo: u32, // Size (low)
    i_atime: u32, // Access time
    i_ctime: u32, // Inode change time
    i_mtime: u32, // Modification time
    i_dtime: u32, // Deletion time
    i_gid: u16, // Owner GID (low)
    i_links_count: u16, // Links count
    i_blocks_lo: u32, // Blocks count (low)
    i_flags: u32, // Flags
    i_osd1: u32, // OS-dependent 1
    i_block: [15]u32, // Block pointers / extent tree
    i_generation: u32, // File generation
    i_file_acl_lo: u32, // File ACL (low)
    i_size_high: u32, // Size (high for regular files)
    i_obso_faddr: u32, // Obsolete fragment address
    i_osd2: [12]u8, // OS-dependent 2
    i_extra_isize: u16, // Extra inode size
    i_checksum_hi: u16, // Checksum (high)
    i_ctime_extra: u32, // Extra change time
    i_mtime_extra: u32, // Extra modification time
    i_atime_extra: u32, // Extra access time
    i_crtime: u32, // Creation time
    i_crtime_extra: u32, // Extra creation time
    i_version_hi: u32, // Version (high)
    i_projid: u32, // Project ID

    pub fn getSize(self: *const Ext4Inode) u64 {
        return (@as(u64, self.i_size_high) << 32) | self.i_size_lo;
    }

    pub fn isDirectory(self: *const Ext4Inode) bool {
        return (self.i_mode & 0xF000) == 0x4000;
    }

    pub fn isRegularFile(self: *const Ext4Inode) bool {
        return (self.i_mode & 0xF000) == 0x8000;
    }

    pub fn isSymlink(self: *const Ext4Inode) bool {
        return (self.i_mode & 0xF000) == 0xA000;
    }

    pub fn usesExtents(self: *const Ext4Inode) bool {
        return (self.i_flags & EXT4_EXTENTS_FL) != 0;
    }
};

// Inode flags
pub const EXT4_EXTENTS_FL = 0x00080000;

/// Extent header
pub const Ext4ExtentHeader = extern struct {
    eh_magic: u16, // Magic number (0xF30A)
    eh_entries: u16, // Number of valid entries
    eh_max: u16, // Max entries
    eh_depth: u16, // Depth (0 = leaf)
    eh_generation: u32, // Generation
};

/// Extent index (internal node)
pub const Ext4ExtentIdx = extern struct {
    ei_block: u32, // Logical block
    ei_leaf_lo: u32, // Physical block (low)
    ei_leaf_hi: u16, // Physical block (high)
    ei_unused: u16,

    pub fn getLeaf(self: *const Ext4ExtentIdx) u64 {
        return (@as(u64, self.ei_leaf_hi) << 32) | self.ei_leaf_lo;
    }
};

/// Extent (leaf node)
pub const Ext4Extent = extern struct {
    ee_block: u32, // First logical block
    ee_len: u16, // Number of blocks
    ee_start_hi: u16, // Physical block (high)
    ee_start_lo: u32, // Physical block (low)

    pub fn getStart(self: *const Ext4Extent) u64 {
        return (@as(u64, self.ee_start_hi) << 32) | self.ee_start_lo;
    }

    pub fn getLength(self: *const Ext4Extent) u32 {
        // High bit indicates uninitialized extent
        return self.ee_len & 0x7FFF;
    }
};

/// Directory entry
pub const Ext4DirEntry = extern struct {
    inode: u32, // Inode number
    rec_len: u16, // Record length
    name_len: u8, // Name length
    file_type: u8, // File type
    // name follows (variable length)
};

// Directory entry file types
pub const EXT4_FT_UNKNOWN = 0;
pub const EXT4_FT_REG_FILE = 1;
pub const EXT4_FT_DIR = 2;
pub const EXT4_FT_CHRDEV = 3;
pub const EXT4_FT_BLKDEV = 4;
pub const EXT4_FT_FIFO = 5;
pub const EXT4_FT_SOCK = 6;
pub const EXT4_FT_SYMLINK = 7;

// ============================================================================
// ext4 Filesystem Implementation
// ============================================================================

pub const Ext4Filesystem = struct {
    allocator: Basics.Allocator,
    device: *block.BlockDevice,
    superblock: Ext4Superblock,
    block_size: u32,
    group_desc_size: u16,
    inodes_per_group: u32,
    inode_size: u16,
    groups_count: u32,
    lock: sync.RwLock,

    pub fn mount(allocator: Basics.Allocator, device: *block.BlockDevice) !*Ext4Filesystem {
        const fs = try allocator.create(Ext4Filesystem);
        errdefer allocator.destroy(fs);

        fs.allocator = allocator;
        fs.device = device;
        fs.lock = sync.RwLock.init();

        if (device.block_size == 0) return error.InvalidBlockDevice;

        // Read superblock (at byte offset 1024); supports 512B, 1K, 2K, and 4Kn block sizes
        const start_sector: u64 = 1024 / device.block_size;
        const sector_offset: usize = @intCast(1024 % device.block_size);
        const read_bytes: usize = ((sector_offset + 1024 + device.block_size - 1) / device.block_size) * device.block_size;
        const raw_buf = try allocator.alloc(u8, read_bytes);
        defer allocator.free(raw_buf);

        try device.read(start_sector, raw_buf);

        fs.superblock = Basics.mem.zeroes(Ext4Superblock);
        @memcpy(Basics.mem.asBytes(&fs.superblock), raw_buf[sector_offset..][0..1024]);

        // Validate superblock geometry invariants
        if (!fs.superblock.isValid()) {
            return error.InvalidFilesystem;
        }

        const blk_size = fs.superblock.getBlockSize();
        if (blk_size == 0 or blk_size < device.block_size or (blk_size % device.block_size) != 0) {
            return error.InvalidFilesystem;
        }

        const desc_size: u16 = if (fs.superblock.s_desc_size >= 32) fs.superblock.s_desc_size else 32;
        const inode_size: u16 = if (fs.superblock.s_inode_size >= 128) fs.superblock.s_inode_size else 128;
        if (desc_size > blk_size or inode_size > blk_size) {
            return error.InvalidFilesystem;
        }

        // Cache validated values
        fs.block_size = blk_size;
        fs.group_desc_size = desc_size;
        fs.inodes_per_group = fs.superblock.s_inodes_per_group;
        fs.inode_size = inode_size;
        fs.groups_count = fs.superblock.getBlockGroupCount();
        if (fs.groups_count == 0) return error.InvalidFilesystem;

        return fs;
    }

    pub fn unmount(self: *Ext4Filesystem) void {
        self.allocator.destroy(self);
    }

    /// Read an inode from disk (validates ino bounds and copies only on-disk inode_size bytes)
    pub fn readInode(self: *Ext4Filesystem, ino: u32) !Ext4Inode {
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        if (ino == 0 or ino > self.superblock.s_inodes_count) return error.InvalidInode;

        // Calculate which block group the inode is in
        const group = (ino - 1) / self.inodes_per_group;
        const index = (ino - 1) % self.inodes_per_group;
        if (group >= self.groups_count) return error.InvalidInode;

        // Read group descriptor
        const gd = try self.readGroupDescriptor(group);

        // Calculate inode table block and offset
        const inode_table_block = gd.getInodeTable();
        const inodes_per_block = self.block_size / self.inode_size;
        if (inodes_per_block == 0) return error.InvalidFilesystem;
        const block_offset = index / inodes_per_block;
        const inode_offset = (index % inodes_per_block) * self.inode_size;

        // Read the block containing the inode
        const buffer = try self.allocator.alloc(u8, self.block_size);
        defer self.allocator.free(buffer);

        try self.readBlock(inode_table_block + block_offset, buffer);

        // Safely copy on-disk bytes (handles 128-byte ext2/3 inodes without OOB read)
        var inode = Basics.mem.zeroes(Ext4Inode);
        const copy_len = @min(@as(usize, self.inode_size), @sizeOf(Ext4Inode));
        if (inode_offset + copy_len > buffer.len) return error.InvalidInode;
        @memcpy(Basics.mem.asBytes(&inode)[0..copy_len], buffer[inode_offset..][0..copy_len]);
        return inode;
    }

    /// Read a block from the device (with bounds check and overflow-safe sector math)
    pub fn readBlock(self: *Ext4Filesystem, block_num: u64, buffer: []u8) !void {
        const total_blocks: u64 = (@as(u64, self.superblock.s_blocks_count_hi) << 32) | self.superblock.s_blocks_count_lo;
        if (total_blocks > 0 and block_num >= total_blocks) {
            return error.BlockOutOfRange;
        }
        const sectors_per_block: u64 = self.block_size / self.device.block_size;
        const start_sector = Basics.math.mul(u64, block_num, sectors_per_block) catch return error.BlockOutOfRange;

        try self.device.read(start_sector, buffer[0..self.block_size]);
    }

    /// Read a group descriptor (handles 32-byte and 64-byte descriptors without OOB read)
    fn readGroupDescriptor(self: *Ext4Filesystem, group: u32) !Ext4GroupDesc {
        if (group >= self.groups_count) return error.InvalidBlockGroup;
        // Group descriptors start at block 1 (or 2 if block_size = 1024)
        const gd_start_block: u64 = if (self.block_size == 1024) 2 else 1;
        const gd_per_block = self.block_size / self.group_desc_size;
        if (gd_per_block == 0) return error.InvalidFilesystem;
        const gd_block = gd_start_block + (group / gd_per_block);
        const gd_offset = (group % gd_per_block) * self.group_desc_size;

        const buffer = try self.allocator.alloc(u8, self.block_size);
        defer self.allocator.free(buffer);

        try self.readBlock(gd_block, buffer);

        var gd = Basics.mem.zeroes(Ext4GroupDesc);
        const copy_len = @min(@as(usize, self.group_desc_size), @sizeOf(Ext4GroupDesc));
        if (gd_offset + copy_len > buffer.len) return error.InvalidBlockGroup;
        @memcpy(Basics.mem.asBytes(&gd)[0..copy_len], buffer[gd_offset..][0..copy_len]);
        return gd;
    }

    /// Read file data using extent tree
    pub fn readFileData(self: *Ext4Filesystem, inode: *const Ext4Inode, offset: u64, buffer: []u8) !usize {
        if (!inode.usesExtents()) {
            return self.readFileDataDirect(inode, offset, buffer);
        }

        return self.readFileDataExtents(inode, offset, buffer);
    }

    /// Read file data using extent tree
    fn readFileDataExtents(self: *Ext4Filesystem, inode: *const Ext4Inode, offset: u64, buffer: []u8) !usize {
        const file_size = inode.getSize();
        if (offset >= file_size) return 0;

        const to_read = @min(buffer.len, file_size - offset);
        var bytes_read: usize = 0;

        // Parse extent header from i_block
        const header: *const Ext4ExtentHeader = @ptrCast(@alignCast(&inode.i_block));

        if (header.eh_magic != 0xF30A) {
            return error.InvalidExtentHeader;
        }

        // Read data by traversing extent tree
        const logical_block = offset / self.block_size;
        const block_offset = offset % self.block_size;

        const phys_block = try self.lookupExtent(header, &inode.i_block, logical_block);
        const available = self.block_size - block_offset;
        const copy_len = @min(to_read, available);

        // Sparse hole or uninitialized extent (ee_len > 32768): return zeroes (never leak raw disk blocks)
        if (phys_block == 0) {
            @memset(buffer[0..copy_len], 0);
            return copy_len;
        }

        // Read the block
        const block_buffer = try self.allocator.alloc(u8, self.block_size);
        defer self.allocator.free(block_buffer);

        try self.readBlock(phys_block, block_buffer);

        // Copy data
        @memcpy(buffer[0..copy_len], block_buffer[block_offset..][0..copy_len]);
        bytes_read += copy_len;

        return bytes_read;
    }

    /// Look up physical block from inline i_block extent tree (max 4 entries in 60-byte i_block).
    /// Returns 0 for sparse holes AND uninitialized extents (ee_len > 32768) so callers zero-fill.
    fn lookupExtent(self: *Ext4Filesystem, header: *const Ext4ExtentHeader, block_data: *const [15]u32, logical_block: u64) !u64 {
        _ = self;
        if (header.eh_depth == 0) {
            // Inline i_block is 60 bytes: 12B header + at most 4 * 12B extents
            const max_inline_extents: usize = (@sizeOf(@TypeOf(block_data.*)) - @sizeOf(Ext4ExtentHeader)) / @sizeOf(Ext4Extent);
            if (header.eh_entries > max_inline_extents) {
                return error.InvalidExtentHeader;
            }
            const raw_bytes = Basics.mem.asBytes(block_data);
            for (0..header.eh_entries) |i| {
                const off = @sizeOf(Ext4ExtentHeader) + (i * @sizeOf(Ext4Extent));
                var ext: Ext4Extent = undefined;
                @memcpy(Basics.mem.asBytes(&ext), raw_bytes[off..][0..@sizeOf(Ext4Extent)]);
                const start: u64 = ext.ee_block;
                const is_uninitialized = ext.ee_len > 32768;
                const len: u64 = if (is_uninitialized) @as(u64, ext.ee_len - 32768) else @as(u64, ext.ee_len);

                if (logical_block >= start and logical_block < start + len) {
                    if (is_uninitialized) return 0;
                    const offset = logical_block - start;
                    return ext.getStart() + offset;
                }
            }
            return 0;
        } else {
            return error.UnsupportedExtentDepth;
        }
    }

    /// Alignment-safe little-endian u32 read from a byte buffer
    fn readU32LE(buf: []const u8, index: u64) !u32 {
        const byte_off = Basics.math.mul(usize, @intCast(index), 4) catch return error.InvalidBlockIndex;
        if (byte_off + 4 > buf.len) return error.InvalidBlockIndex;
        return Basics.mem.readInt(u32, buf[byte_off..][0..4], .little);
    }

    /// Read file data using direct/indirect blocks (legacy)
    fn readFileDataDirect(self: *Ext4Filesystem, inode: *const Ext4Inode, offset: u64, buffer: []u8) !usize {
        const file_size = inode.getSize();
        if (offset >= file_size) return 0;

        const to_read = @min(buffer.len, file_size - offset);
        const logical_block = offset / self.block_size;
        const block_offset = offset % self.block_size;

        // Direct blocks (0-11)
        if (logical_block < 12) {
            const phys_block = inode.i_block[@intCast(logical_block)];
            const available = self.block_size - block_offset;
            const copy_len = @min(to_read, available);
            if (phys_block == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const block_buffer = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(block_buffer);

            try self.readBlock(phys_block, block_buffer);
            @memcpy(buffer[0..copy_len], block_buffer[block_offset..][0..copy_len]);
            return copy_len;
        }

        const ptrs_per_block: u64 = self.block_size / 4;

        // Single indirect (block 12)
        if (logical_block < 12 + ptrs_per_block) {
            const indirect_block = inode.i_block[12];
            const available = self.block_size - block_offset;
            const copy_len = @min(to_read, available);
            if (indirect_block == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const ind_buf = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(ind_buf);
            try self.readBlock(indirect_block, ind_buf);

            const phys_block = try readU32LE(ind_buf, logical_block - 12);
            if (phys_block == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const block_buffer = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(block_buffer);
            try self.readBlock(phys_block, block_buffer);
            @memcpy(buffer[0..copy_len], block_buffer[block_offset..][0..copy_len]);
            return copy_len;
        }

        // Double indirect (block 13)
        const double_start: u64 = 12 + ptrs_per_block;
        const double_range: u64 = ptrs_per_block * ptrs_per_block;
        if (logical_block < double_start + double_range) {
            const dbl_block = inode.i_block[13];
            const available = self.block_size - block_offset;
            const copy_len = @min(to_read, available);
            if (dbl_block == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const adjusted = logical_block - double_start;
            const l1_idx = adjusted / ptrs_per_block;
            const l2_idx = adjusted % ptrs_per_block;

            const l1_buf = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(l1_buf);
            try self.readBlock(dbl_block, l1_buf);
            const l1_entry = try readU32LE(l1_buf, l1_idx);
            if (l1_entry == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const l2_buf = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(l2_buf);
            try self.readBlock(l1_entry, l2_buf);
            const phys_block = try readU32LE(l2_buf, l2_idx);
            if (phys_block == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const block_buffer = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(block_buffer);
            try self.readBlock(phys_block, block_buffer);
            @memcpy(buffer[0..copy_len], block_buffer[block_offset..][0..copy_len]);
            return copy_len;
        }

        // Triple indirect (block 14)
        const triple_start: u64 = double_start + double_range;
        const triple_range: u64 = Basics.math.mul(u64, double_range, ptrs_per_block) catch return error.UnsupportedBlockType;
        if (logical_block < triple_start +| triple_range) {
            const tri_block = inode.i_block[14];
            const available = self.block_size - block_offset;
            const copy_len = @min(to_read, available);
            if (tri_block == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const adjusted = logical_block - triple_start;
            const l1_idx = adjusted / double_range;
            const l2_idx = (adjusted / ptrs_per_block) % ptrs_per_block;
            const l3_idx = adjusted % ptrs_per_block;

            const l1_buf = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(l1_buf);
            try self.readBlock(tri_block, l1_buf);
            const l1_entry = try readU32LE(l1_buf, l1_idx);
            if (l1_entry == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const l2_buf = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(l2_buf);
            try self.readBlock(l1_entry, l2_buf);
            const l2_entry = try readU32LE(l2_buf, l2_idx);
            if (l2_entry == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const l3_buf = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(l3_buf);
            try self.readBlock(l2_entry, l3_buf);
            const phys_block = try readU32LE(l3_buf, l3_idx);
            if (phys_block == 0) {
                @memset(buffer[0..copy_len], 0);
                return copy_len;
            }

            const block_buffer = try self.allocator.alloc(u8, self.block_size);
            defer self.allocator.free(block_buffer);
            try self.readBlock(phys_block, block_buffer);
            @memcpy(buffer[0..copy_len], block_buffer[block_offset..][0..copy_len]);
            return copy_len;
        }

        return error.UnsupportedBlockType;
    }

    /// Read directory entries
    pub fn readDirectory(self: *Ext4Filesystem, inode: *const Ext4Inode, callback: *const fn (name: []const u8, ino: u32, file_type: u8) bool) !void {
        if (!inode.isDirectory()) {
            return error.NotADirectory;
        }

        const dir_size = inode.getSize();
        var offset: u64 = 0;

        const block_buffer = try self.allocator.alloc(u8, self.block_size);
        defer self.allocator.free(block_buffer);

        while (offset < dir_size) {
            const bytes_read = try self.readFileData(inode, offset, block_buffer);
            if (bytes_read == 0) break;

            var pos: usize = 0;
            while (pos + @sizeOf(Ext4DirEntry) <= bytes_read) {
                var entry: Ext4DirEntry = undefined;
                @memcpy(Basics.mem.asBytes(&entry), block_buffer[pos..][0..@sizeOf(Ext4DirEntry)]);

                if (entry.rec_len < @sizeOf(Ext4DirEntry) or pos + entry.rec_len > bytes_read) {
                    break;
                }

                if (entry.inode != 0 and entry.name_len > 0) {
                    if (@sizeOf(Ext4DirEntry) + @as(usize, entry.name_len) > entry.rec_len) {
                        break;
                    }
                    const name = block_buffer[pos + @sizeOf(Ext4DirEntry) ..][0..entry.name_len];
                    if (!callback(name, entry.inode, entry.file_type)) {
                        return;
                    }
                }

                pos += entry.rec_len;
            }

            offset += bytes_read;
        }
    }
};

// ============================================================================
// VFS Integration
// ============================================================================

/// ext4-specific inode data
const Ext4InodeData = struct {
    ino: u32,
    ext4_inode: Ext4Inode,
    fs: *Ext4Filesystem,
};

fn ext4Lookup(dir: *vfs.Inode, name: []const u8) anyerror!?*vfs.Dentry {
    const data: *Ext4InodeData = @ptrCast(@alignCast(dir.private_data));
    const fs = data.fs;
    if (!data.ext4_inode.isDirectory()) return error.NotADirectory;

    const dir_size = data.ext4_inode.getSize();
    var offset: u64 = 0;

    const block_buffer = try fs.allocator.alloc(u8, fs.block_size);
    defer fs.allocator.free(block_buffer);

    var found_ino: ?u32 = null;
    search: while (offset < dir_size) {
        const bytes_read = try fs.readFileData(&data.ext4_inode, offset, block_buffer);
        if (bytes_read == 0) break;

        var pos: usize = 0;
        while (pos + @sizeOf(Ext4DirEntry) <= bytes_read) {
            var entry: Ext4DirEntry = undefined;
            @memcpy(Basics.mem.asBytes(&entry), block_buffer[pos..][0..@sizeOf(Ext4DirEntry)]);

            if (entry.rec_len < @sizeOf(Ext4DirEntry) or pos + entry.rec_len > bytes_read) {
                break;
            }

            if (entry.inode != 0 and entry.name_len > 0) {
                if (@sizeOf(Ext4DirEntry) + @as(usize, entry.name_len) > entry.rec_len) {
                    break;
                }
                const entry_name = block_buffer[pos + @sizeOf(Ext4DirEntry) ..][0..entry.name_len];
                if (Basics.mem.eql(u8, entry_name, name)) {
                    found_ino = entry.inode;
                    break :search;
                }
            }

            pos += entry.rec_len;
        }

        offset += bytes_read;
    }

    const child_ino = found_ino orelse return null;
    const child_ext4_inode = try fs.readInode(child_ino);
    const sb = dir.sb;

    const inode_type: vfs.InodeType = if (child_ext4_inode.isDirectory())
        .Directory
    else if (child_ext4_inode.isSymlink())
        .Symlink
    else
        .RegularFile;

    const child_inode = try sb.allocator.create(vfs.Inode);
    errdefer sb.allocator.destroy(child_inode);
    child_inode.* = vfs.Inode.init(sb, child_ino, inode_type, &ext4_inode_ops);
    child_inode.size = child_ext4_inode.getSize();
    child_inode.mode = vfs.FileMode.fromU16(child_ext4_inode.i_mode);

    const child_data = try sb.allocator.create(Ext4InodeData);
    errdefer sb.allocator.destroy(child_data);
    child_data.* = .{
        .ino = child_ino,
        .ext4_inode = child_ext4_inode,
        .fs = fs,
    };
    child_inode.private_data = child_data;

    return try vfs.Dentry.init(sb, null, name, child_inode);
}

fn ext4Read(file: *vfs.File, buffer: []u8, offset: u64) anyerror!usize {
    const inode = file.dentry.inode;
    const data: *Ext4InodeData = @ptrCast(@alignCast(inode.private_data));

    return data.fs.readFileData(&data.ext4_inode, offset, buffer);
}

fn ext4Readdir(file: *vfs.File, callback: *const fn (name: []const u8, ino: u64, dtype: u8) bool) anyerror!void {
    const inode = file.dentry.inode;
    const data: *Ext4InodeData = @ptrCast(@alignCast(inode.private_data));
    const fs = data.fs;

    if (!data.ext4_inode.isDirectory()) {
        return error.NotADirectory;
    }

    const dir_size = data.ext4_inode.getSize();
    var offset: u64 = 0;

    const block_buffer = try fs.allocator.alloc(u8, fs.block_size);
    defer fs.allocator.free(block_buffer);

    while (offset < dir_size) {
        const bytes_read = try fs.readFileData(&data.ext4_inode, offset, block_buffer);
        if (bytes_read == 0) break;

        var pos: usize = 0;
        while (pos + @sizeOf(Ext4DirEntry) <= bytes_read) {
            var entry: Ext4DirEntry = undefined;
            @memcpy(Basics.mem.asBytes(&entry), block_buffer[pos..][0..@sizeOf(Ext4DirEntry)]);

            if (entry.rec_len < @sizeOf(Ext4DirEntry) or pos + entry.rec_len > bytes_read) {
                break;
            }

            if (entry.inode != 0 and entry.name_len > 0) {
                if (@sizeOf(Ext4DirEntry) + @as(usize, entry.name_len) > entry.rec_len) {
                    break;
                }
                const entry_name = block_buffer[pos + @sizeOf(Ext4DirEntry) ..][0..entry.name_len];
                if (!callback(entry_name, entry.inode, entry.file_type)) {
                    return;
                }
            }

            pos += entry.rec_len;
        }

        offset += bytes_read;
    }
}

const ext4_inode_ops = vfs.InodeOperations{
    .lookup = ext4Lookup,
};

const ext4_file_ops = vfs.FileOperations{
    .read = ext4Read,
    .readdir = ext4Readdir,
};

fn ext4Mount(sb: *vfs.Superblock, source: ?[]const u8, mount_data: ?*anyopaque) anyerror!void {
    _ = source;

    // Require an explicit valid *block.BlockDevice instead of dereferencing undefined
    const dev_ptr = mount_data orelse return error.NoBlockDevice;
    const device: *block.BlockDevice = @ptrCast(@alignCast(dev_ptr));

    const fs = try Ext4Filesystem.mount(sb.allocator, device);
    errdefer fs.unmount();

    // Read root inode (always inode 2 in ext4)
    const root_ext4_inode = try fs.readInode(2);

    // Create VFS inode
    const root_inode = try sb.allocator.create(vfs.Inode);
    errdefer sb.allocator.destroy(root_inode);
    root_inode.* = vfs.Inode.init(sb, 2, .Directory, &ext4_inode_ops);
    root_inode.size = root_ext4_inode.getSize();
    root_inode.mode = vfs.FileMode.fromU16(root_ext4_inode.i_mode);

    // Create inode data
    const inode_data = try sb.allocator.create(Ext4InodeData);
    errdefer sb.allocator.destroy(inode_data);
    inode_data.* = .{
        .ino = 2,
        .ext4_inode = root_ext4_inode,
        .fs = fs,
    };
    root_inode.private_data = inode_data;

    // Create root dentry using vfs.Dentry.init(sb, parent, name, inode)
    const root_dentry = try vfs.Dentry.init(sb, null, "/", root_inode);

    sb.root = root_dentry;
    sb.fs_data = fs;
}

fn ext4Umount(sb: *vfs.Superblock) void {
    if (sb.root) |root_dentry| {
        const root_inode = root_dentry.inode;
        if (root_inode.private_data) |priv| {
            const inode_data: *Ext4InodeData = @ptrCast(@alignCast(priv));
            sb.allocator.destroy(inode_data);
            root_inode.private_data = null;
        }
        sb.allocator.destroy(root_inode);
        sb.allocator.free(root_dentry.name);
        sb.allocator.destroy(root_dentry);
        sb.root = null;
    }
    if (sb.fs_data) |fs_ptr| {
        const fs: *Ext4Filesystem = @ptrCast(@alignCast(fs_ptr));
        fs.unmount();
        sb.fs_data = null;
    }
}

const ext4_fs_type = vfs.FilesystemType{
    .name = "ext4",
    .flags = .{},
    .mount = ext4Mount,
    .umount = ext4Umount,
};

/// Initialize ext4 filesystem driver
pub fn init() void {
    vfs.registerFilesystem(&ext4_fs_type);
}
