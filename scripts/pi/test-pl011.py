"""Run the linked Home driver against instrumented registers, without a board."""
import os
import struct
import subprocess
import unittest
from pathlib import Path

from unicorn import (Uc, UC_ARCH_ARM64, UC_MODE_ARM, UC_HOOK_MEM_READ,
                     UC_HOOK_MEM_WRITE, UC_MEM_READ)
from unicorn.arm64_const import (UC_ARM64_REG_LR, UC_ARM64_REG_PC, UC_ARM64_REG_SP,
                                 UC_ARM64_REG_X0, UC_ARM64_REG_X1)

TARGET = Path(os.environ.get("PROJECT_BUILD_DIR", "build")) / "rpi5"
UART = 0x107D001000
RETURN = 0x70000


class Polling(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        listing = subprocess.check_output(
            ["llvm-nm", TARGET / "bin/home-kernel.elf"], text=True)
        cls.entries = {line.split()[-1].split("__")[-1]: int(line.split()[0], 16)
                       for line in listing.splitlines() if " T drivers_serial_pl011__" in line}
        cls.image = (TARGET / "boot/kernel_2712.img").read_bytes()

    def invoke(self, name, control, flags=0, data=0):
        cpu = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
        cpu.mem_map(RETURN, 0x10000)
        cpu.mem_map(0x80000, (len(self.image) + 4095) & ~4095)
        cpu.mem_write(0x80000, self.image)
        cpu.mem_map(UART, 4096)
        for offset, value in [(0x30, control), (0x18, flags), (0, data)]:
            cpu.mem_write(UART + offset, struct.pack("<I", value))
        events = []

        def access(cpu, kind, address, size, value, context):
            self.assertEqual(size, 4)
            events.append(address - UART if kind == UC_MEM_READ else ("write", address - UART, value))

        cpu.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, access,
                     begin=UART, end=UART + 4095)
        cpu.reg_write(UC_ARM64_REG_SP, 0x80000)
        cpu.reg_write(UC_ARM64_REG_LR, RETURN)
        cpu.reg_write(UC_ARM64_REG_X0, UART)
        cpu.reg_write(UC_ARM64_REG_X1, data)
        cpu.emu_start(self.entries[name], RETURN, count=2000)
        self.assertEqual(cpu.reg_read(UC_ARM64_REG_PC), RETURN)
        return cpu.reg_read(UC_ARM64_REG_X0), events

    def test_disabled(self):
        for control in (0, 1, 0x101, 0x200):
            self.assertEqual(self.invoke("pl011_try_getc", control), (0x2000, [0x30]))

    def test_empty(self):
        self.assertEqual(self.invoke("pl011_try_getc", 0x201, 16), (0x1000, [0x30, 0x18]))

    def test_byte_and_error_bits(self):
        for word in (0, 0x7f, 0xff, 0x101, 0x202, 0x404, 0x808, 0xfff):
            with self.subTest(word=word):
                self.assertEqual(self.invoke("pl011_try_getc", 0x301, 32, 0xfffff000 | word),
                                 (word, [0x30, 0x18, 0]))

    def test_transmit(self):
        for control in (0, 1, 0x100, 0x201):
            self.assertEqual(self.invoke("pl011_putc", control), (0, [0x30]))
        self.assertEqual(self.invoke("pl011_putc", 0x101, 16, 0x1ff),
                         (1, [0x30, 0x18, ("write", 0, 255)]))


if __name__ == "__main__":
    unittest.main()
