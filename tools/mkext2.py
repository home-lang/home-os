#!/usr/bin/env python3
"""Build a small ext2 filesystem image, and check one.

No mke2fs or e2fsck exists on every machine this repo is developed on, and
the storage gate needs both: something to hand the kernel, and something
independent to verify what the kernel wrote back. Writing both here means the
check is not the kernel grading its own work.

The image is deliberately minimal — revision 1, 1024-byte blocks, a single
block group, no journal — because every feature left out is one the kernel
does not have to implement to be correct.

  python3 tools/mkext2.py build IMAGE [--size-mb N] [FILE=CONTENT ...]
  python3 tools/mkext2.py check IMAGE [--expect PATH=CONTENT ...]
"""
import argparse
import struct
import sys

BLOCK_SIZE = 1024
INODE_SIZE = 128
ROOT_INO = 2
FIRST_INO = 11
EXT2_MAGIC = 0xEF53

S_IFREG = 0x8000
S_IFDIR = 0x4000

FT_REG = 1
FT_DIR = 2

# A fixed timestamp keeps the image byte-identical between runs, so a gate
# comparing images is comparing content rather than clocks.
FIXED_TIME = 1700000000


class Image:
    def __init__(self, blocks):
        self.blocks = blocks
        self.data = bytearray(blocks * BLOCK_SIZE)

    def put(self, block, payload, offset=0):
        base = block * BLOCK_SIZE + offset
        self.data[base:base + len(payload)] = payload

    def get(self, block, length=BLOCK_SIZE, offset=0):
        base = block * BLOCK_SIZE + offset
        return bytes(self.data[base:base + length])


def superblock(inodes, blocks, free_blocks, free_inodes, inodes_per_group):
    sb = bytearray(1024)
    struct.pack_into('<IIIIII', sb, 0,
                     inodes, blocks, 0, free_blocks, free_inodes, 1)
    struct.pack_into('<II', sb, 24, 0, 0)          # log block/frag size: 1024
    struct.pack_into('<III', sb, 32, blocks, blocks, inodes_per_group)
    struct.pack_into('<II', sb, 44, FIXED_TIME, FIXED_TIME)
    struct.pack_into('<HH', sb, 52, 1, 20)         # mount count, max mounts
    struct.pack_into('<HHH', sb, 56, EXT2_MAGIC, 1, 1)  # magic, clean, errors
    struct.pack_into('<H', sb, 62, 0)              # minor rev
    struct.pack_into('<II', sb, 64, FIXED_TIME, 0)
    struct.pack_into('<II', sb, 72, 0, 1)          # creator Linux, rev 1
    struct.pack_into('<HH', sb, 80, 0, 0)
    struct.pack_into('<I', sb, 84, FIRST_INO)
    struct.pack_into('<H', sb, 88, INODE_SIZE)
    struct.pack_into('<H', sb, 90, 0)
    struct.pack_into('<III', sb, 92, 0, 0, 0)      # no optional features
    sb[120:120 + 8] = b'home-os\x00'
    return bytes(sb)


def group_desc(block_bitmap, inode_bitmap, inode_table,
               free_blocks, free_inodes, used_dirs):
    gd = bytearray(32)
    struct.pack_into('<III', gd, 0, block_bitmap, inode_bitmap, inode_table)
    struct.pack_into('<HHH', gd, 12, free_blocks, free_inodes, used_dirs)
    return bytes(gd)


def inode(mode, size, blocks_512, block_ptrs, links=1):
    ino = bytearray(INODE_SIZE)
    struct.pack_into('<HHI', ino, 0, mode, 0, size)
    struct.pack_into('<IIII', ino, 8, FIXED_TIME, FIXED_TIME, FIXED_TIME, 0)
    struct.pack_into('<HH', ino, 24, 0, links)
    struct.pack_into('<II', ino, 28, blocks_512, 0)
    for i, b in enumerate(block_ptrs[:15]):
        struct.pack_into('<I', ino, 40 + i * 4, b)
    return bytes(ino)


def dir_block(entries):
    """Pack directory entries into one block, the last one filling it out."""
    out = bytearray()
    for i, (ino, name, ftype) in enumerate(entries):
        nb = name.encode()
        if len(nb) > 255:
            raise SystemExit(f'directory entry name exceeds 255 bytes: {name!r}')
        need = 8 + len(nb)
        rec = (need + 3) & ~3
        if len(out) + rec > BLOCK_SIZE:
            raise SystemExit(f'directory entries exceed single {BLOCK_SIZE}-byte block at {name!r}')
        if i == len(entries) - 1:
            rec = BLOCK_SIZE - len(out)
        out += struct.pack('<IHBB', ino, rec, len(nb), ftype)
        out += nb
        out += b'\x00' * (rec - 8 - len(nb))
    if len(out) != BLOCK_SIZE:
        raise SystemExit(f'directory block is {len(out)} bytes (expected {BLOCK_SIZE})')
    return bytes(out)


def set_bit(bitmap, index):
    bitmap[index // 8] |= 1 << (index % 8)


def build(path, size_mb, files):
    if size_mb < 1 or size_mb > 8:
        raise SystemExit(f'size_mb must be in 1..8 for single-group 1KB ext2 (got {size_mb})')
    blocks = (size_mb * 1024 * 1024) // BLOCK_SIZE
    inodes_per_group = 64

    # Fixed layout: 0 boot, 1 superblock, 2 group descriptors, 3 block bitmap,
    # 4 inode bitmap, 5.. inode table, then data.
    bb_block, ib_block, it_block = 3, 4, 5
    it_blocks = (inodes_per_group * INODE_SIZE + BLOCK_SIZE - 1) // BLOCK_SIZE
    first_data = it_block + it_blocks

    img = Image(blocks)
    inode_table = {}
    next_ino = FIRST_INO
    next_block = first_data
    used_blocks = list(range(0, first_data))

    root_entries = [(ROOT_INO, '.', FT_DIR), (ROOT_INO, '..', FT_DIR)]
    seen_names = set()

    for name, content in files:
        if not name or name in ('.', '..') or '/' in name or '\x00' in name:
            raise SystemExit(f'unsafe filename: {name!r}')
        if name in seen_names:
            raise SystemExit(f'duplicate filename: {name!r}')
        seen_names.add(name)
        if next_ino > inodes_per_group:
            raise SystemExit(f'too many files: exceeds {inodes_per_group} inodes')
        payload = content.encode() if isinstance(content, str) else content
        needed = (len(payload) + BLOCK_SIZE - 1) // BLOCK_SIZE
        if needed > 12:
            raise SystemExit(f'{name} needs {needed} blocks (>12 direct blocks); keep test files <= 12 KiB')
        if next_block + needed + 1 > blocks:
            raise SystemExit(f'filesystem image too small for {name}')
        ptrs = []
        for i in range(needed):
            b = next_block
            next_block += 1
            used_blocks.append(b)
            img.put(b, payload[i * BLOCK_SIZE:(i + 1) * BLOCK_SIZE])
            ptrs.append(b)
        inode_table[next_ino] = inode(
            S_IFREG | 0o644, len(payload), needed * (BLOCK_SIZE // 512), ptrs)
        root_entries.append((next_ino, name, FT_REG))
        next_ino += 1

    # The root directory's own data block, allocated last so its entries are
    # complete.
    root_block = next_block
    next_block += 1
    used_blocks.append(root_block)
    img.put(root_block, dir_block(root_entries))
    inode_table[ROOT_INO] = inode(
        S_IFDIR | 0o755, BLOCK_SIZE, BLOCK_SIZE // 512, [root_block], links=2)

    # Bitmaps (s_first_data_block == 1 on 1 KiB EXT2: bit 0 represents block 1).
    # Block 0 is the boot block outside the block-group bitmap.
    used_in_group = [b for b in used_blocks if b >= 1]
    block_bitmap = bytearray(BLOCK_SIZE)
    for b in used_in_group:
        set_bit(block_bitmap, b - 1)
    # Bits past the end of the filesystem (blocks - 1 valid group blocks) are padded as 1.
    group_blocks = blocks - 1
    for idx in range(group_blocks, BLOCK_SIZE * 8):
        set_bit(block_bitmap, idx)
    img.put(bb_block, bytes(block_bitmap))

    inode_bitmap = bytearray(BLOCK_SIZE)
    for i in range(1, next_ino):
        set_bit(inode_bitmap, i - 1)
    for i in range(inodes_per_group, BLOCK_SIZE * 8):
        set_bit(inode_bitmap, i)
    img.put(ib_block, bytes(inode_bitmap))

    for ino, raw in inode_table.items():
        off = (ino - 1) * INODE_SIZE
        img.put(it_block + off // BLOCK_SIZE, raw, off % BLOCK_SIZE)

    free_blocks = group_blocks - len(used_in_group)
    free_inodes = inodes_per_group - (next_ino - 1)

    img.put(1, superblock(inodes_per_group, blocks, free_blocks,
                          free_inodes, inodes_per_group))
    img.put(2, group_desc(bb_block, ib_block, it_block,
                          free_blocks, free_inodes, 1))

    with open(path, 'wb') as f:
        f.write(img.data)
    print(f'built {path}: {blocks} blocks, {next_ino - 1} inodes, '
          f'{len(files)} file(s), {free_blocks} free blocks')


def read_inode(data, it_block, ino):
    off = it_block * BLOCK_SIZE + (ino - 1) * INODE_SIZE
    return data[off:off + INODE_SIZE]


MAX_CHECK_IMAGE_BYTES = 9 * 1024 * 1024


def check(path, expect):
    with open(path, 'rb') as f:
        data = f.read(MAX_CHECK_IMAGE_BYTES + 1)
    if len(data) > MAX_CHECK_IMAGE_BYTES:
        print(f'FAIL: image exceeds maximum supported single-group size ({MAX_CHECK_IMAGE_BYTES} bytes)')
        return 1
    problems = []

    if len(data) < 3 * BLOCK_SIZE:
        print(f'FAIL: image too small ({len(data)} bytes, minimum {3 * BLOCK_SIZE})')
        return 1

    magic = struct.unpack_from('<H', data, 1024 + 56)[0]
    if magic != EXT2_MAGIC:
        print(f'FAIL: bad magic 0x{magic:04X}')
        return 1

    inodes, blocks, _, free_blocks, free_inodes, first_data = \
        struct.unpack_from('<IIIIII', data, 1024)
    log_bs = struct.unpack_from('<I', data, 1024 + 24)[0]
    blocks_per_group = struct.unpack_from('<I', data, 1024 + 32)[0]
    inodes_per_group = struct.unpack_from('<I', data, 1024 + 40)[0]
    state = struct.unpack_from('<H', data, 1024 + 58)[0]
    inode_size = struct.unpack_from('<H', data, 1024 + 88)[0]

    if blocks_per_group == 0 or inodes_per_group == 0:
        print(f'FAIL: invalid superblock geometry (blocks_per_group={blocks_per_group}, inodes_per_group={inodes_per_group})')
        return 1

    if log_bs != 0:
        problems.append(f'block size is {1024 << log_bs}, this checker is 1024-only')
    if inode_size != INODE_SIZE:
        problems.append(f'inode size {inode_size}, expected {INODE_SIZE}')
    if state != 1:
        problems.append(f'filesystem not marked clean (state={state})')
    if blocks < 4 or blocks * BLOCK_SIZE > len(data):
        print(f'FAIL: superblock claims {blocks} blocks, image holds {len(data) // BLOCK_SIZE}')
        return 1
    if first_data >= blocks:
        print(f'FAIL: invalid first_data_block {first_data} for {blocks}-block image')
        return 1
    if blocks - first_data > BLOCK_SIZE * 8:
        print(f'FAIL: image has {blocks - first_data} group blocks, exceeding single-group 1KB bitmap capacity ({BLOCK_SIZE * 8})')
        return 1
    if inodes < ROOT_INO or inodes > BLOCK_SIZE * 8:
        print(f'FAIL: invalid inode count {inodes}')
        return 1

    bb, ib, it = struct.unpack_from('<III', data, 2 * BLOCK_SIZE)
    gd_free_blocks, gd_free_inodes, used_dirs = \
        struct.unpack_from('<HHH', data, 2 * BLOCK_SIZE + 12)

    if bb >= blocks or ib >= blocks or it >= blocks:
        print(f'FAIL: group descriptor block indices out of range (bb={bb}, ib={ib}, it={it}, blocks={blocks})')
        return 1
    if it * BLOCK_SIZE + inodes * INODE_SIZE > len(data):
        print(f'FAIL: inode table at block {it} for {inodes} inodes exceeds image size')
        return 1
    it_blocks = (inodes * INODE_SIZE + BLOCK_SIZE - 1) // BLOCK_SIZE
    it_end = it + it_blocks
    if bb == ib or (it <= bb < it_end) or (it <= ib < it_end):
        print(f'FAIL: overlapping metadata blocks (bb={bb}, ib={ib}, it={it}..{it_end - 1})')
        return 1
    if bb <= 2 or ib <= 2 or it <= 2:
        problems.append(f'metadata overlaps reserved boot/superblock/gdt blocks (bb={bb}, ib={ib}, it={it})')

    if gd_free_blocks != free_blocks:
        problems.append(f'free block count: superblock {free_blocks}, '
                        f'group descriptor {gd_free_blocks}')
    if gd_free_inodes != free_inodes:
        problems.append(f'free inode count: superblock {free_inodes}, '
                        f'group descriptor {gd_free_inodes}')

    # Every block a file references must be marked used in the bitmap. This is
    # the invariant that catches a write path that allocated without
    # recording, which is the corruption that survives a remount and then
    # eats the next file.
    bitmap = data[bb * BLOCK_SIZE:(bb + 1) * BLOCK_SIZE]

    def bit(i):
        if i < 0 or i >= BLOCK_SIZE * 8:
            return 0
        return (bitmap[i // 8] >> (i % 8)) & 1

    root = read_inode(data, it, ROOT_INO)
    root_mode = struct.unpack_from('<H', root, 0)[0]
    if (root_mode & 0xF000) != 0x4000:
        problems.append(f'root inode mode 0x{root_mode:04X} is not S_IFDIR (0x4000)')
    root_block = struct.unpack_from('<I', root, 40)[0]
    if root_block < first_data or root_block >= blocks:
        print(f'FAIL: root inode data block {root_block} out of range')
        return 1
    if not bit(root_block - first_data):
        problems.append(f'root directory block {root_block} is not marked used in block bitmap')

    entries = {}
    off = root_block * BLOCK_SIZE
    pos = 0
    while pos < BLOCK_SIZE - 8:
        ino, rec, nlen, _ft = struct.unpack_from('<IHBB', data, off + pos)
        if rec < 8 or (rec % 4) != 0 or pos + rec > BLOCK_SIZE:
            problems.append(f'directory entry at +{pos} has invalid rec_len {rec}')
            break
        if 8 + nlen > rec:
            problems.append(f'directory entry at +{pos} has nlen {nlen} > rec_len - 8 ({rec - 8})')
            break
        if ino != 0:
            name = data[off + pos + 8:off + pos + 8 + nlen].decode('latin1')
            if name in entries:
                problems.append(f'duplicate directory entry {name!r} (inodes {entries[name]} and {ino})')
            else:
                entries[name] = ino
        pos += rec
    if pos != BLOCK_SIZE:
        problems.append(f'directory block slack: traversal ended at +{pos}, expected {BLOCK_SIZE}')

    # Check inode bitmap consistency alongside block bitmap.
    ibitmap = data[ib * BLOCK_SIZE:(ib + 1) * BLOCK_SIZE]
    def ibit(i):
        return (ibitmap[i // 8] >> (i % 8)) & 1
    used_inodes = sum(1 for i in range(inodes) if ibit(i))
    expected_free_inodes = inodes - used_inodes
    if expected_free_inodes != free_inodes:
        problems.append(f'free inode count is {free_inodes}, but inode bitmap '
                        f'has {used_inodes} of {inodes} used ({expected_free_inodes} free)')

    # The free-block count must match the bitmap (bit idx = block - first_data).
    group_blocks = blocks - first_data
    used_in_bitmap = sum(1 for idx in range(group_blocks) if bit(idx))
    expected_free = group_blocks - used_in_bitmap
    if expected_free != free_blocks:
        problems.append(f'free block count is {free_blocks}, but the bitmap '
                        f'has {used_in_bitmap} of {group_blocks} blocks in use '
                        f'({expected_free} free)')

    # Verify direct and singly-indirect blocks for every regular file in root dir,
    # and check for double-allocation overlaps across all claimed blocks.
    claimed_blocks = {root_block: 'root directory'}

    def claim_block(blk, owner):
        prev = claimed_blocks.get(blk)
        if prev is not None:
            problems.append(f'double-allocated block {blk}: claimed by both {prev} and {owner}')
        else:
            claimed_blocks[blk] = owner

    for ename, eino in entries.items():
        if ename in ('.', '..'):
            continue
        if eino < 1 or eino > inodes:
            problems.append(f'entry {ename!r} references out-of-range inode {eino}')
            continue
        if not ibit(eino - 1):
            problems.append(f'inode {eino} ({ename}) is not marked used in inode bitmap')
        raw_ino = read_inode(data, it, eino)
        direct_ptrs = struct.unpack_from('<12I', raw_ino, 40)
        for dp in direct_ptrs:
            if dp != 0:
                if dp < first_data or dp >= blocks:
                    problems.append(f'{ename} (inode {eino}): direct block {dp} out of range')
                elif not bit(dp - first_data):
                    problems.append(f'{ename} (inode {eino}): direct block {dp} not marked in bitmap')
                else:
                    claim_block(dp, f'{ename} (inode {eino})')
        ind_blk = struct.unpack_from('<I', raw_ino, 40 + 12 * 4)[0]
        if ind_blk != 0:
            if ind_blk < first_data or ind_blk >= blocks:
                problems.append(f'{ename} (inode {eino}): indirect block {ind_blk} out of range')
            else:
                if not bit(ind_blk - first_data):
                    problems.append(f'{ename} (inode {eino}): indirect block {ind_blk} not marked in bitmap')
                else:
                    claim_block(ind_blk, f'{ename} (inode {eino} indirect)')
                ind_off = ind_blk * BLOCK_SIZE
                for idx in range(BLOCK_SIZE // 4):
                    bp = struct.unpack_from('<I', data, ind_off + idx * 4)[0]
                    if bp != 0:
                        if bp < first_data or bp >= blocks:
                            problems.append(f'{ename} (inode {eino}): indirect entry {bp} out of range')
                        elif not bit(bp - first_data):
                            problems.append(f'{ename} (inode {eino}): indirect entry {bp} not marked in bitmap')
                        else:
                            claim_block(bp, f'{ename} (inode {eino})')
        dind_blk, tind_blk = struct.unpack_from('<2I', raw_ino, 40 + 13 * 4)
        if dind_blk != 0:
            problems.append(f'{ename} (inode {eino}): unsupported doubly-indirect block {dind_blk}')
        if tind_blk != 0:
            problems.append(f'{ename} (inode {eino}): unsupported triply-indirect block {tind_blk}')

    for spec in expect:
        if '=' not in spec:
            raise SystemExit(f'invalid --expect spec (expected NAME=CONTENT): {spec!r}')
        name, _, want = spec.partition('=')
        if name not in entries:
            problems.append(f'{name}: not present in the root directory')
            continue
        eino = entries[name]
        if eino < 1 or eino > inodes:
            problems.append(f'{name}: inode {eino} out of range')
            continue
        raw = read_inode(data, it, eino)
        size = struct.unpack_from('<I', raw, 4)[0]
        needed_blocks = (size + BLOCK_SIZE - 1) // BLOCK_SIZE
        max_supported_blocks = 12 + BLOCK_SIZE // 4
        if needed_blocks > max_supported_blocks:
            problems.append(
                f'{name}: file size {size} requires {needed_blocks} blocks, '
                f'exceeding checker limit of {max_supported_blocks} blocks'
            )
            continue
        chunks = []
        # Read 12 direct blocks (treating b == 0 as sparse zero blocks)
        for i in range(min(12, needed_blocks)):
            b = struct.unpack_from('<I', raw, 40 + i * 4)[0]
            if b == 0:
                chunks.append(b'\x00' * BLOCK_SIZE)
            elif b < first_data or b >= blocks:
                problems.append(f'{name}: direct block {b} out of range')
                break
            else:
                chunks.append(data[b * BLOCK_SIZE:(b + 1) * BLOCK_SIZE])
        # Read singly-indirect blocks if file spans beyond 12 direct blocks
        if needed_blocks > 12:
            ind_blk = struct.unpack_from('<I', raw, 40 + 12 * 4)[0]
            if ind_blk == 0:
                chunks.append(b'\x00' * ((needed_blocks - 12) * BLOCK_SIZE))
            elif ind_blk < first_data or ind_blk >= blocks:
                problems.append(f'{name}: indirect block {ind_blk} out of range')
            else:
                ind_off = ind_blk * BLOCK_SIZE
                max_ind = min(needed_blocks - 12, BLOCK_SIZE // 4)
                for idx in range(max_ind):
                    bp = struct.unpack_from('<I', data, ind_off + idx * 4)[0]
                    if bp == 0:
                        chunks.append(b'\x00' * BLOCK_SIZE)
                    elif bp < first_data or bp >= blocks:
                        problems.append(f'{name}: indirect block entry {bp} out of range')
                        break
                    else:
                        chunks.append(data[bp * BLOCK_SIZE:(bp + 1) * BLOCK_SIZE])
        got = b''.join(chunks)[:size].decode('latin1')
        if got != want:
            problems.append(f'{name}: content is {got!r}, expected {want!r}')

    if problems:
        print(f'FAIL: {len(problems)} problem(s)')
        for p in problems:
            print(f'  - {p}')
        return 1

    listing = ', '.join(sorted(n for n in entries if n not in ('.', '..')))
    print(f'OK: {blocks} blocks, {len(entries) - 2} file(s) [{listing}], '
          f'{free_blocks} free blocks, clean')
    return 0


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest='cmd', required=True)

    b = sub.add_parser('build')
    b.add_argument('image')
    b.add_argument('--size-mb', type=int, default=8)
    b.add_argument('--file', action='append', default=[], dest='files', help='NAME=CONTENT')

    c = sub.add_parser('check')
    c.add_argument('image')
    c.add_argument('--expect', action='append', default=[],
                   help='NAME=CONTENT the image must contain')

    a = ap.parse_args()
    if a.cmd == 'build':
        files = []
        for spec in a.files:
            if '=' not in spec:
                raise SystemExit(f'invalid --file spec (expected NAME=CONTENT): {spec!r}')
            name, _, content = spec.partition('=')
            files.append((name, content.replace('\\n', '\n')))
        build(a.image, a.size_mb, files)
        return 0
    return check(a.image, [e.replace('\\n', '\n') for e in a.expect])


if __name__ == '__main__':
    sys.exit(main())
