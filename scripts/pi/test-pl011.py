"""Run the linked Home driver against instrumented registers, without a board."""
import os
import signal
import struct
import subprocess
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

from serial_capture import Pi5Boot
from unicorn import (UC_HOOK_INSN, Uc, UC_ARCH_ARM64, UC_MODE_ARM, UC_HOOK_MEM_READ,
                     UC_HOOK_MEM_WRITE, UC_MEM_READ)
from unicorn.arm64_const import (UC_ARM64_INS_MRS, UC_ARM64_REG_LR, UC_ARM64_REG_PC, UC_ARM64_REG_SP,
                                 UC_ARM64_REG_X0, UC_ARM64_REG_X1)

TARGET = Path(os.environ.get("PROJECT_BUILD_DIR", "build")) / "rpi5"
UART = 0x107D001000
RETURN = 0x70000


class Polling(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        listing = run_bounded(["llvm-nm", TARGET / "bin/home-kernel.elf"], timeout=30, text=True)
        cls.entries = {line.split()[-1].split("__")[-1]: int(line.split()[0], 16)
                       for line in listing.splitlines() if " T drivers_serial_pl011" in line}
        cls.halt = int(next(line.split()[0] for line in listing.splitlines()
                            if line.endswith(" halt_forever")), 16)
        cls.image = (TARGET / "boot/kernel_2712.img").read_bytes()

    def invoke(self, name, control, flags=0, data=0, raw=0, during_read=0, arg=UART):
        cpu = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
        cpu.mem_map(RETURN, 0x10000)
        cpu.mem_map(0x80000, (len(self.image) + 4095) & ~4095)
        cpu.mem_write(0x80000, self.image)
        cpu.mem_map(UART, 4096)
        for offset, value in [(0x30, control), (0x18, flags), (0x3c, raw), (0, data)]:
            cpu.mem_write(UART + offset, struct.pack("<I", value))
        events = []

        def access(cpu, kind, address, size, value, context):
            self.assertEqual(size, 4)
            if kind == UC_MEM_READ and address == UART and during_read:
                cpu.mem_write(UART + 0x3c, struct.pack("<I", during_read))
            events.append(address - UART if kind == UC_MEM_READ else ("write", address - UART, value))

        cpu.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, access,
                     begin=UART, end=UART + 4095)
        cpu.reg_write(UC_ARM64_REG_SP, 0x80000)
        cpu.reg_write(UC_ARM64_REG_LR, RETURN)
        cpu.reg_write(UC_ARM64_REG_X0, arg)
        cpu.reg_write(UC_ARM64_REG_X1, data)
        cpu.emu_start(self.entries[name], RETURN, count=2000)
        self.assertEqual(cpu.reg_read(UC_ARM64_REG_PC), RETURN)
        return cpu.reg_read(UC_ARM64_REG_X0), events

    def test_ready_check_leaves_pending_data_untouched(self):
        for control in (0, 1, 0x100, 0x101, 0x200, 0x201, 0x301, 0x281, 0x381, 0xc301):
            with self.subTest(control=control):
                enabled = int(control in (0x201, 0x301, 0xc301))
                self.assertEqual(self.invoke("pl011_external_rx_enabled", control, data=65),
                                 (enabled, [0x30]))

    def boot(self, control=0x301, hz=54000000, samples=(100, 101), dtb=0xdead0000, disable_after=None):
        cpu = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
        map_size = max(0x20000, (len(self.image) + 4095) & ~4095)
        cpu.mem_map(0x80000, map_size)
        cpu.mem_write(0x80000, self.image)
        cpu.mem_map(UART, 4096)
        cpu.mem_write(UART + 0x30, struct.pack("<I", control))
        ticks = iter(samples)
        output = bytearray()

        def counter(cpu, reg, cp, context):
            if cp.crn != 14 or cp.crm != 0:
                return False
            self.assertIn(cp.op2, (0, 2))
            cpu.reg_write(reg, hz if cp.op2 == 0 else next(ticks))
            return True

        def uart(cpu, kind, address, size, value, context):
            self.assertEqual(size, 4)
            if kind == UC_MEM_READ:
                self.assertIn(address - UART, (0x30, 0x18))
            else:
                self.assertEqual(address, UART)
                output.append(value)
                if len(output) == disable_after:
                    cpu.mem_write(UART + 0x30, bytes(4))

        cpu.hook_add(UC_HOOK_INSN, counter, None, 1, 0, UC_ARM64_INS_MRS)
        cpu.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, uart,
                     begin=UART, end=UART + 4095)
        cpu.reg_write(UC_ARM64_REG_X0, dtb)
        cpu.emu_start(0x80000, self.halt, count=1000000)
        self.assertEqual(cpu.reg_read(UC_ARM64_REG_PC), self.halt)
        reader = Pi5Boot()
        for line in bytes(output).splitlines(keepends=True):
            reader.observe(line)
        return reader, bytes(output)

    def test_boot_reports_receive_setting_without_reading_data(self):
        for control, expected in [(0x101, "unavailable"), (0x301, "enabled"), (0x381, "unavailable")]:
            with self.subTest(control=control):
                reader, _ = self.boot(control)
                self.assertEqual(reader.finish(), 0)
                self.assertEqual(reader.rx, expected)

    def test_boot_counter_boundaries(self):
        for hz in (1000, 62500000, 4294967295):
            with self.subTest(hz=hz):
                reader, _ = self.boot(hz=hz)
                self.assertEqual(reader.finish(), 0)
                self.assertEqual(reader.frequency, hz)

    def test_boot_failure_reaches_reader(self):
        for options, reason in [
            (dict(dtb=0), "missing device tree address"),
            (dict(hz=0), "counter frequency below 1000 Hz"),
            (dict(hz=999), "counter frequency below 1000 Hz"),
            (dict(samples=(100, 100)), "counter did not advance"),
            (dict(samples=(101, 100)), "counter did not advance"),
        ]:
            with self.subTest(options=options):
                reader, output = self.boot(**options)
                self.assertIn(b"HomeOS rpi5: " + reason.encode() + b"\r\n", output)
                self.assertEqual(reader.finish(), 5)
                self.assertEqual(reader.failure, reason)

    def test_boot_disabled_or_interrupted_transmitter(self):
        reader, output = self.boot(control=0x201)
        self.assertEqual(output, b"")
        self.assertEqual(reader.finish(), 5)
        _, complete = self.boot()
        for stop in (12, complete.index(b"counter Hz"), len(complete) - 1):
            with self.subTest(stop=stop):
                reader, output = self.boot(disable_after=stop)
                self.assertEqual(output, complete[:stop])
                self.assertEqual(reader.finish(), 5)

    def test_disabled(self):
        for control in (0, 1, 0x101, 0x200, 0x281, 0x381):
            self.assertEqual(self.invoke("pl011_try_getc", control), (0x2000, [0x30]))

    def test_fault_summary_excludes_received_octet(self):
        for word, code in [(0, 0), (255, 0), (0x1000, 0), (0x2000, 0x20)]:
            self.assertEqual(self.invoke("pl011_rx_fault", 0, arg=word), (code, []))
        for bits in range(1, 16):
            for byte in (0, 0x7f, 0xff):
                self.assertEqual(self.invoke("pl011_rx_fault", 0, arg=(bits << 8) | byte),
                                 (0x10 | bits, []))
            self.assertEqual(self.invoke("pl011_rx_fault", 0, arg=0x3000 | (bits << 7)),
                             (0x30 | bits, []))

    def test_pending_line_fault_precedes_empty_flag_and_data(self):
        for raw in (0x80, 0x100, 0x200, 0x400, 0x7ff):
            for flags in (0, 16):
                with self.subTest(raw=raw, flags=flags):
                    self.assertEqual(self.invoke("pl011_try_getc", 0x201, flags, 65, raw),
                                     (0x3000 | (raw & 0x780), [0x30, 0x3c]))

    def test_overrun_during_read_invalidates_byte(self):
        self.assertEqual(self.invoke("pl011_try_getc", 0x201, data=65, during_read=0x400),
                         (0x3400, [0x30, 0x3c, 0x18, 0, 0x3c]))

    def test_unrelated_raw_interrupts_do_not_hide_data(self):
        self.assertEqual(self.invoke("pl011_try_getc", 0x201, data=65, raw=0x7f),
                         (65, [0x30, 0x3c, 0x18, 0, 0x3c]))

    def test_empty(self):
        self.assertEqual(self.invoke("pl011_try_getc", 0x201, 16), (0x1000, [0x30, 0x3c, 0x18]))

    def test_byte_and_error_bits(self):
        for word in (0, 0x7f, 0xff, 0x101, 0x202, 0x404, 0x808, 0xfff):
            with self.subTest(word=word):
                self.assertEqual(self.invoke("pl011_try_getc", 0x301, 32, 0xfffff000 | word),
                                 (word, [0x30, 0x3c, 0x18, 0, 0x3c]))

    def test_transmit(self):
        for control in (0, 1, 0x100, 0x201):
            self.assertEqual(self.invoke("pl011_putc", control), (0, [0x30]))
        self.assertEqual(self.invoke("pl011_putc", 0x101, 16, 0x1ff),
                         (1, [0x30, 0x18, ("write", 0, 255)]))


if __name__ == "__main__":
    unittest.main()
