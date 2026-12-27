"""Exercise the host CLI against a real pseudo-terminal, without a Pi."""
import os
import pty
import select
import signal
import subprocess
import tempfile
import termios
import unittest
from pathlib import Path

CLI = Path(__file__).resolve().with_name("pi-serial.sh")
ENTRY = b"HomeOS rpi5: EL1 kernel_main reached\r\n"
TREE = b"HomeOS rpi5: device tree address received\r\n"
RATE = b"HomeOS rpi5: counter Hz 54000000\r\n"
ADVANCED = b"HomeOS rpi5: counter advanced\r\n"
RX = b"HomeOS rpi5: debug RX enabled\r\n"
BOOT = ENTRY + TREE + RX + RATE + ADVANCED


class Probe(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.log = self.root / "console.log"
        self.master, self.slave = pty.openpty()
        self.addCleanup(os.close, self.master)
        self.addCleanup(os.close, self.slave)
        self.original = termios.tcgetattr(self.slave)
        self.env = dict(HOME=tmp.name, PATH=os.environ["PATH"], PI_SERIAL_DEV=os.ttyname(self.slave))
        config = self.root / ".config/homeos/pi.env"
        config.parent.mkdir(parents=True)
        config.write_text('PI_SERIAL_DEV=/missing\nPI_ARTIFACT_DIR="$HOME/logs"\nPI_SERIAL_BAUD=9600\n')

    def run_capture(self, expected, *args, data=(), stop=False, diagnostic=None):
        with subprocess.Popen([CLI, "-v", "--timeout=.25", f"--out={self.log}", *args],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env, start_new_session=True) as proc:
            try:
                if data or stop:
                    self.assertTrue(select.select([proc.stderr], [], [], 3)[0])
                    line = proc.stderr.readline()
                    self.assertTrue(line.startswith(b"ready "), line)
                    baud = self.env.get("PI_SERIAL_BAUD", "9600")
                    self.assertIn(f"baud={baud} ".encode(), line)
                    for chunk in data:
                        os.write(self.master, chunk)
                    if stop:
                        proc.terminate()
                stdout, stderr = proc.communicate(timeout=4)
                self.assertEqual(proc.returncode, expected, stderr)
                if diagnostic is not None:
                    self.assertEqual(stderr.splitlines()[-1], diagnostic)
                self.assertEqual(termios.tcgetattr(self.slave), self.original)
                self.assertFalse(select.select([self.master], [], [], 0)[0], "unexpected UART output")
                return stdout
            finally:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError, OSError):
                    pass
                if proc.poll() is None:
                    proc.wait()

    def test_banner(self):
        chunks = [b"EEPROM\r\nHome", b"OS 5\r\n"]
        self.assertEqual(self.run_capture(0, "--expect=^HomeOS [0-9]$", data=chunks), b"".join(chunks))
        self.assertRegex(self.log.read_bytes(), rb"^\[\d{3}\.\d{3}\] EEPROM\r\n\[\d{3}\.\d{3}\] HomeOS 5\r\n$")
        self.assertEqual(self.log.stat().st_mode & 0o777, 0o600)
        self.run_capture(1)
        self.run_capture(5, "--append", "--expect=HomeOS", data=[b"other\n"])
        self.assertIn(b"HomeOS 5", self.log.read_bytes())

    def test_pi5_boot(self):
        self.env["PI_SERIAL_BAUD"] = "115200"
        for hz in (1000, 54000000, 4294967295):
            data = b"EEPROM\r\n\r\n" + BOOT.replace(b"54000000", str(hz).encode())
            with self.subTest(hz=hz):
                self.assertEqual(self.run_capture(0, "--check-pi5-boot", data=[data[:17], data[17:]]), data)
                self.assertTrue(self.log.read_bytes().endswith(ADVANCED))
                self.log.unlink()

    def test_pi5_transmit_only_boot(self):
        self.env["PI_SERIAL_BAUD"] = "115200"
        data = BOOT.replace(RX, b"HomeOS rpi5: debug RX unavailable\r\n")
        self.assertEqual(self.run_capture(0, "--check-pi5-boot", data=[data]), data)

    def test_pi5_failed_boot_retains_the_full_window(self):
        self.env["PI_SERIAL_BAUD"] = "115200"
        for data in (b"EEPROM\n", ADVANCED, ENTRY, BOOT[:-1], ENTRY + RATE + TREE + RX + ADVANCED,
                     BOOT.replace(RX, b""), BOOT.replace(RX, RX + RX),
                     BOOT.replace(RX, b"HomeOS rpi5: debug RX unknown\r\n"),
                     BOOT.replace(TREE, b"HomeOS rpi5: missing device tree address\r\n"),
                     BOOT.replace(ADVANCED, b"HomeOS rpi5: counter did not advance\r\n"),
                     BOOT.replace(TREE, TREE + b"reset\n"), b"prefix " + BOOT, BOOT + BOOT,
                     BOOT + b"partial", BOOT.replace(b"54000000", b"999"),
                     BOOT.replace(b"54000000", b"01000"), BOOT.replace(b"54000000", b"4294967296")):
            with self.subTest(data=data):
                self.assertEqual(self.run_capture(5, "--check-pi5-boot", data=[data]), data)
                self.assertTrue(self.log.read_bytes().endswith(data.splitlines(keepends=True)[-1]))
                self.log.unlink()

    def test_pi5_first_failure_survives_later_output(self):
        self.env["PI_SERIAL_BAUD"] = "115200"
        for data, reason in (
            (BOOT.replace(TREE, b"HomeOS rpi5: missing device tree address\r\n"), b"missing device tree address"),
            (BOOT.replace(b"54000000", b"999"), b"counter frequency below 1000 Hz"),
            (BOOT.replace(ADVANCED, b"HomeOS rpi5: counter did not advance\r\n"), b"counter did not advance"),
            (BOOT.replace(b"54000000", b"099"), b"unexpected Pi 5 startup line 4"),
            (BOOT.replace(TREE, RATE), b"unexpected Pi 5 startup line 2"),
        ):
            with self.subTest(reason=reason):
                self.assertEqual(self.run_capture(5, "--check-pi5-boot", data=[data, BOOT],
                                                  diagnostic=reason), data + BOOT)
                self.assertTrue(self.log.read_bytes().endswith(ADVANCED))
                self.log.unlink()

    def test_pi5_requires_fresh_capture(self):
        self.run_capture(2, "--check-pi5-boot")
        self.env["PI_SERIAL_BAUD"] = "115200"
        self.run_capture(2, "--check-pi5-boot", "--expect=HomeOS")
        self.run_capture(2, "--check-pi5-boot", "--append")
        # Queue an entire previous banner before the reader configures the tty.
        quiet = termios.tcgetattr(self.slave)
        quiet[3] &= ~termios.ECHO
        termios.tcsetattr(self.slave, termios.TCSANOW, quiet)
        self.original = termios.tcgetattr(self.slave)
        os.write(self.master, BOOT)
        self.assertTrue(select.select([self.slave], [], [], 1)[0])
        self.assertEqual(self.run_capture(5, "--check-pi5-boot"), b"")
        self.assertEqual(self.log.read_bytes(), b"")

    def test_default_output(self):
        (self.root / ".config/homeos/pi.env").unlink()
        with subprocess.Popen([CLI, "-v", "--timeout=2", "--expect=^OK$"], cwd=self.root,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env, start_new_session=True) as proc:
            try:
                self.assertTrue(select.select([proc.stderr], [], [], 3)[0])
                self.assertIn(b"baud=115200 ", proc.stderr.readline())
                self.assertEqual(termios.tcgetattr(self.slave)[5], termios.B115200)
                os.write(self.master, b"OK\n")
                self.assertEqual(proc.communicate(timeout=3)[0], b"OK\n")
                self.assertEqual(proc.returncode, 0)
            finally:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError, OSError):
                    pass
                if proc.poll() is None:
                    proc.wait()
        log, = (self.root / "artifacts/pi").glob("serial-*.log")
        self.assertTrue(log.read_bytes().endswith(b"] OK\n"))

    def test_pi_env_expands_artifact_dir_home(self):
        with subprocess.Popen([CLI, "-v", "--timeout=2", "--expect=^OK$"], cwd=self.root,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env, start_new_session=True) as proc:
            try:
                self.assertTrue(select.select([proc.stderr], [], [], 3)[0])
                proc.stderr.readline()
                os.write(self.master, b"OK\n")
                self.assertEqual(proc.communicate(timeout=3)[0], b"OK\n")
                self.assertEqual(proc.returncode, 0)
            finally:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError, OSError):
                    pass
                if proc.poll() is None:
                    proc.wait()
        log, = (self.root / "logs").glob("serial-*.log")
        self.assertTrue(log.read_bytes().endswith(b"] OK\n"))
        self.assertFalse((self.root / "$HOME").exists())

    def test_silent(self):
        self.run_capture(1)
        self.run_capture(5, "--expect=HomeOS", "--append")

    def test_partial(self):
        self.assertEqual(self.run_capture(5, "--expect=HomeOS", data=[b"HomeOS"]), b"HomeOS")
        self.assertEqual(self.run_capture(0, "--append", data=[b"\xff"]), b"\xff")

    def test_interrupted(self):
        self.run_capture(1, stop=True)

    def test_rejections(self):
        self.run_capture(2, "--timeout=nan")
        self.run_capture(2, "--expect=[")
        self.run_capture(2, "--baud=0")
        self.run_capture(4, "--device=/missing")
        self.run_capture(4, f"--device={CLI}")
        self.log.symlink_to(CLI)
        self.run_capture(1, "--append")


if __name__ == "__main__":
    unittest.main()
