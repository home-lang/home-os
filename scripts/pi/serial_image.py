"""Host-only Pi 5 serial image packer. No mounts, block devices or root access."""
import hashlib
import os
import signal
import stat
import struct
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path


def run_bounded(cmd, *, timeout=60):
    """Run cmd in its own process group and always reap the group on exit/timeout."""
    proc = subprocess.Popen(
        [str(c) for c in cmd],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError, OSError):
            pass
        proc.communicate()
        raise subprocess.TimeoutExpired(cmd, timeout)
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError, OSError):
            pass
    if proc.returncode != 0:
        raise subprocess.CalledProcessError(proc.returncode, cmd, output=stdout, stderr=stderr)
    return stdout

HERE = Path(__file__).resolve().parent
# One 512 MiB FAT32 LBA partition, aligned to 1 MiB. Fixed geometry,
# no root filesystem. See Microsoft's FAT specification, version 1.03.
SECTOR = 512
START = 2048
SECTORS = 1048576
RESERVED = 32
FAT_SECTORS = 1024
DATA = RESERVED + 2 * FAT_SECTORS
CLUSTER = 4096
CLUSTERS = (SECTORS - DATA) * SECTOR // CLUSTER
FILES = (
    ("config.txt", b"CONFIG  TXT"),
    ("kernel_2712.img", b"KERNEL~1IMG"),
    ("bcm2712-rpi-5-b.dtb", b"BCM271~1DTB"),
    ("bcm2712-d-rpi-5-b.dtb", b"BCM271~2DTB"),
    ("bcm2712d0-rpi-5-b.dtb", b"BCM271~3DTB"),
)


def timestamps():
    epoch = os.environ.get("SOURCE_DATE_EPOCH", "946684800")
    if not epoch.isascii() or not epoch.isdecimal() or len(epoch) > 10:
        raise ValueError("Expected decimal SOURCE_DATE_EPOCH")
    date = datetime.fromtimestamp(int(epoch), timezone.utc)
    if not 1980 <= date.year <= 2107:
        raise ValueError("SOURCE_DATE_EPOCH outside FAT date range")
    return ((date.hour << 11) | (date.minute << 5) | (date.second // 2),
            ((date.year - 1980) << 9) | (date.month << 5) | date.day)


def chs(lba):
    cylinder, track = divmod(lba, 255 * 63)
    head, sector = divmod(track, 63)
    return bytes((head, (sector + 1) | ((cylinder >> 2) & 0xc0), cylinder & 255))


def directory_entry(name, alias, start, size, stamp):
    # VFAT long entries immediately precede their unique 8.3 alias.
    checksum = 0
    for byte in alias:
        checksum = (((checksum & 1) << 7) + (checksum >> 1) + byte) & 255
    chars = [ord(c) for c in name]
    if len(chars) % 13:
        chars.append(0)
        chars.extend([0xffff] * (-len(chars) % 13))
    entries = bytearray()
    for offset in range(len(chars) - 13, -1, -13):
        order = 1 + offset // 13
        if offset + 13 == len(chars):
            order |= 0x40
        units = struct.pack("<13H", *chars[offset:offset + 13])
        entries += struct.pack("<B10sBBB12sH4s", order, units[:10], 15, 0,
                               checksum, units[10:22], 0, units[22:])
    time, date = stamp
    entries += struct.pack("<11sBBB7HI", alias, 32, 0, 0, time, date, date,
                           start >> 16, time, date, start & 0xffff, size)
    return entries


def read_stage(boot):
    if boot.is_symlink() or {p.name for p in boot.iterdir()} != {name for name, _ in FILES}:
        raise ValueError("Expected only the five serial boot files")
    files = {}
    for name, _ in FILES:
        info = (boot / name).lstat()
        if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= 16 * 1024 * 1024:
            raise ValueError("Invalid serial boot file: " + name)
        files[name] = (boot / name).read_bytes()
        if len(files[name]) != info.st_size:
            raise ValueError("Serial boot file changed: " + name)

    # Validate the in-memory snapshot that will actually be packed.
    if files["config.txt"] != (HERE.parent.parent / "rpi5/config.txt").read_bytes():
        raise ValueError("Unexpected Pi 5 serial configuration")
    with tempfile.TemporaryDirectory() as scratch:
        work = Path(scratch)
        for name, contents in files.items():
            if name.endswith(".dtb"):
                (work / name).write_bytes(contents)
        run_bounded(["bash", HERE / "fetch-firmware-dtb.sh", "--verify", work], timeout=60)
        elf = boot.parent / "bin/home-kernel.elf"
        if elf.is_symlink() or not elf.is_file():
            raise ValueError("Missing linked kernel")
        run_bounded([os.environ.get("ZIG", "zig"), "objcopy", "-O", "binary",
                     elf, work / "kernel"], timeout=60)
        if files["kernel_2712.img"] != (work / "kernel").read_bytes():
            raise ValueError("Boot kernel differs from linked ELF")
    return files


def build_prefix(files):
    stamp = timestamps()
    prefix = bytearray((START + DATA) * SECTOR)
    struct.pack_into("<I", prefix, 440, 0x354f5348)
    struct.pack_into("<B3sB3sII", prefix, 446, 0x80, chs(START), 0x0c,
                     chs(START + SECTORS - 1), START, SECTORS)
    prefix[510:512] = b"\x55\xaa"

    root = bytearray()
    fat = bytearray(FAT_SECTORS * SECTOR)
    struct.pack_into("<III", fat, 0, 0x0ffffff8, 0x0fffffff, 0x0fffffff)
    first = 3  # Root occupies cluster 2.
    data = bytearray()
    for name, alias in FILES:
        contents = files[name]
        root += directory_entry(name, alias, first, len(contents), stamp)
        data += contents
        data.extend(bytes(-len(contents) % CLUSTER))
        end = 3 + len(data) // CLUSTER
        for cluster in range(first, end):
            link = cluster + 1 if cluster + 1 < end else 0x0fffffff
            struct.pack_into("<I", fat, cluster * 4, link)
        first = end
    if len(root) >= CLUSTER or first - 2 > CLUSTERS:
        raise ValueError("Boot files do not fit")

    sector = bytearray(SECTOR)
    struct.pack_into("<3s8sHBHBHHBHHHII", sector, 0, b"\xeb\x58\x90", b"MSWIN4.1",
                     SECTOR, CLUSTER // SECTOR, RESERVED, 2, 0, 0, 0xf8, 0, 63, 255, START, SECTORS)
    struct.pack_into("<IHHIHH", sector, 36, FAT_SECTORS, 0, 0, 2, 1, 6)
    struct.pack_into("<BBBI11s8s", sector, 64, 0x80, 0, 0x29, 0x354f5348, b"NO NAME    ", b"FAT32   ")
    sector[510:] = b"\x55\xaa"
    info = bytearray(SECTOR)
    struct.pack_into("<I", info, 0, 0x41615252)
    struct.pack_into("<III", info, 484, 0x61417272, CLUSTERS - (first - 2), first)
    info[510:] = b"\x55\xaa"
    for backup in (0, 6):
        pos = (START + backup) * SECTOR
        prefix[pos:pos + SECTOR] = sector
        prefix[pos + SECTOR:pos + 2 * SECTOR] = info
        prefix[pos + 3 * SECTOR - 2:pos + 3 * SECTOR] = b"\x55\xaa"
    pos = (START + RESERVED) * SECTOR
    prefix[pos:] = fat + fat
    return prefix + root.ljust(CLUSTER, b"\0") + data


def publish(bundle):
    target = bundle / "home-os-rpi5-serial.img"
    if bundle.is_symlink() or os.path.lexists(target):
        raise ValueError("Refusing to replace or redirect the serial image")
    prefix = build_prefix(read_stage(bundle / "boot"))
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(dir=os.path.dirname(target), delete=False) as image:
            tmp_path = image.name
            image.write(prefix)
            image.truncate((START + SECTORS) * SECTOR)
            image.flush()
            os.fsync(image.fileno())
            image.seek(0)
            if image.read(len(prefix)) != prefix:
                raise OSError("Disk image readback mismatch")
            digest = hashlib.sha256(prefix)
            remaining = (START + SECTORS) * SECTOR - len(prefix)
            zeros = bytes(1024 * 1024)
            while remaining:
                size = min(remaining, len(zeros))
                if image.read(size) != zeros[:size]:
                    raise OSError("Disk image padding mismatch")
                digest.update(zeros[:size])
                remaining -= size
            if image.read(1):
                raise OSError("Oversized disk image")
        os.chmod(tmp_path, 0o644)
        os.replace(tmp_path, target)
        tmp_path = None
    finally:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
    print(f"{digest.hexdigest()}  {target}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Supply the staged rpi5 directory")
    publish(Path(sys.argv[1]))
