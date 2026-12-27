"""Exercise the linked virt receiver with a counter step inside a PL011 read."""
import os
import signal
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


def run_bounded(cmd, *, timeout=60, text=True):
    """Run cmd in its own process group and always reap the group on exit/timeout."""
    proc = subprocess.Popen(
        [str(c) for c in cmd],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=text,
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

from unicorn import Uc, UC_ARCH_ARM64, UC_MODE_ARM, UC_HOOK_INSN, UC_HOOK_MEM_READ, UC_HOOK_MEM_WRITE, UC_MEM_WRITE
from unicorn.arm64_const import UC_ARM64_INS_MRS, UC_ARM64_REG_LR, UC_ARM64_REG_SP, UC_ARM64_REG_X0, UC_ARM64_REG_X1

UART = 0x09000000
REPORT = 0x41000000
RETURN = 0x40010000
START = 100000
# Unsigned synthetic PX4 quadrotor heartbeat frames, sequences 1 and 2.
FIRST = bytes.fromhex("fd09000001010100000000000000020c000403a633")
SECOND = bytes.fromhex("fd09000002010100000000000000020c00040387a9")


class Receipts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        listing = run_bounded(["llvm-nm", cls.elf], timeout=30, text=True)
        cls.entry = int(next(line.split()[0] for line in listing.splitlines()
                             if line.endswith(" kernel_main")), 16)
        with tempfile.TemporaryDirectory() as tmp:
            raw = Path(tmp) / "kernel.bin"
            run_bounded(["llvm-objcopy", "-O", "binary", cls.elf, raw], timeout=30, text=False)
            cls.image = raw.read_bytes()

    def replay(self, hz, second, extra):
        cpu = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
        cpu.mem_map(0x40000000, 0x2000000)
        cpu.mem_write(0x40080000, self.image)
        cpu.mem_map(UART, 4096)
        stream = FIRST + SECOND if second else FIRST
        boundary = hz + hz // 2 if second else hz
        consumed = 0

        def field(offset):
            return int.from_bytes(cpu.mem_read(REPORT + offset, 8), "little")

        def timer(machine, reg, cp, _):
            if cp.crn != 14:
                return False
            # The next frame begins one second after the first. Only the
            # last data register access crosses the boundary under test.
            elapsed = hz if field(32) else 0
            if consumed == len(stream):
                elapsed = boundary + extra
            machine.reg_write(reg, START + elapsed)
            return True

        def access(machine, kind, address, size, value, _):
            nonlocal consumed
            self.assertEqual(size, 4)
            if kind == UC_MEM_WRITE:
                self.assertIn(address - UART, (48, 56, 36, 40, 44))
                return
            if consumed == len(stream) and address == UART + 48:
                machine.emu_stop()
                return
            if address == UART:
                machine.mem_write(UART, struct.pack("<I", stream[consumed]))
                consumed += 1

        cpu.hook_add(UC_HOOK_INSN, timer, None, 1, 0, UC_ARM64_INS_MRS)
        cpu.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, access, begin=UART, end=UART + 4095)
        for reg, value in [(UC_ARM64_REG_SP, 0x40ff0000), (UC_ARM64_REG_LR, RETURN),
                           (UC_ARM64_REG_X0, 0), (UC_ARM64_REG_X1, hz)]:
            cpu.reg_write(reg, value)
        cpu.emu_start(self.entry, RETURN, count=500000)
        self.assertEqual(consumed, len(stream))
        self.assertEqual(field(8), consumed)
        self.assertEqual(field(408), 0)
        self.assertEqual(field(0), (3 if second else 5) if extra else 2)
        self.assertEqual(field(32), int(second) + int(not extra))
        self.assertEqual(field(24), (2 if second else 0) if extra else (3 if second else 2))
        self.assertEqual(field(40), START + boundary + extra if second and extra else 0)
        self.assertEqual(field(136), 0 if extra else 1)
        if not second:
            self.assertEqual(field(416), boundary + extra)
        if extra:
            self.assertEqual(field(16), START if second else 0)
            self.assertEqual(field(144), START + boundary + extra)
            self.assertEqual(field(200) & 0xffff, 0x7ff)
        else:
            self.assertEqual(field(16), START + boundary)

    def test_last_byte(self):
        for hz in (54000000, 62500000, 1000000001):
            for second in (False, True):
                for extra in (0, 1):
                    with self.subTest(hz=hz, second=second, extra=extra):
                        self.replay(hz, second, extra)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(f"Usage: {sys.argv[0]} <kernel.elf> [unittest args...]", file=sys.stderr)
        sys.exit(2)
    Receipts.elf = Path(sys.argv.pop(1))
    unittest.main()
