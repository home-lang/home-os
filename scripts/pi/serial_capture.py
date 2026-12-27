"""Host-side Debug Probe reader for pi-serial.sh. No writes to the UART."""
import argparse
import glob
import math
import os
import re
import select
import signal
import stat
import sys
import termios
import time
from pathlib import Path


class Pi5Boot:
    """One serial-profile startup, followed by the kernel halt loop."""

    def __init__(self):
        self.lines = 0
        self.frequency = None
        self.rx = None
        self.failure = None

    def observe(self, line):
        if self.failure:
            return
        if not line.endswith(b"\n"):
            self.failure = "unterminated console line"
            return
        body = line[:-2] if line.endswith(b"\r\n") else line[:-1]
        # Only diagnose exact kernel messages at their expected positions.
        # Never echo untrusted console text to the diagnostic stream.
        if self.lines == 1 and body == b"HomeOS rpi5: missing device tree address":
            self.failure = "missing device tree address"
            return
        if self.lines == 3 and re.fullmatch(rb"HomeOS rpi5: counter Hz (0|[1-9][0-9]{0,2})", body):
            self.failure = "counter frequency below 1000 Hz"
            return
        if self.lines == 4 and body == b"HomeOS rpi5: counter did not advance":
            self.failure = "counter did not advance"
            return
        if self.lines == 0:
            if b"HomeOS rpi5:" not in body:
                return  # EEPROM/firmware preamble
            valid = body == b"HomeOS rpi5: EL1 kernel_main reached"
        elif self.lines == 1:
            valid = body == b"HomeOS rpi5: device tree address received"
        elif self.lines == 2:
            valid = body in (b"HomeOS rpi5: debug RX enabled", b"HomeOS rpi5: debug RX unavailable")
            if valid:
                self.rx = body.split()[-1].decode("ascii")
        elif self.lines == 3:
            match = re.fullmatch(rb"HomeOS rpi5: counter Hz ([1-9][0-9]{3,9})", body)
            valid = match and int(match[1]) <= 0xffffffff
            if valid:
                self.frequency = int(match[1])
        elif self.lines == 4:
            valid = body == b"HomeOS rpi5: counter advanced"
        else:
            self.failure = "unexpected output after counter check"
            return
        if valid:
            self.lines += 1
        else:
            self.failure = f"unexpected Pi 5 startup line {self.lines + 1}"

    def finish(self):
        if self.failure or self.lines != 5:
            print(self.failure or f"incomplete Pi 5 startup ({self.lines}/5 lines)", file=sys.stderr)
            return 5
        print(f"Pi 5 serial text matched, reported counter {self.frequency} Hz, debug RX {self.rx}", file=sys.stderr)
        return 0


def capture(fd, log, timeout, pattern, boot):
    start = time.monotonic()
    pending = b""
    received = False

    def emit(line):
        log.write(f"[{time.monotonic() - start:07.3f}] ".encode() + line)
        log.flush()
        sys.stdout.buffer.write(line)
        sys.stdout.buffer.flush()
        if boot:
            boot.observe(line)
        return pattern is not None and pattern.search(line.rstrip(b"\r\n")) is not None

    while True:
        remaining = start + timeout - time.monotonic()
        if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
            break
        try:
            chunk = os.read(fd, 4096)
        except BlockingIOError:
            continue
        if not chunk:
            if pending:
                emit(pending)
            raise OSError("serial device disconnected")
        received = True
        pending += chunk
        while b"\n" in pending:
            line, pending = pending.split(b"\n", 1)
            if emit(line + b"\n"):
                return 0
        if len(pending) > 65536:
            emit(pending)
            raise OSError("serial line exceeds 64 KiB")
    if pending:
        emit(pending)  # Keep a truncated last line, never certify it as a banner.
    if boot:
        return boot.finish()
    if pattern is not None:
        print("serial expectation timed out", file=sys.stderr)
        return 5
    if not received:
        print("silent console", file=sys.stderr)
        return 1
    return 0


def main():
    parser = argparse.ArgumentParser(prog="pi-serial.sh", description=__doc__)
    parser.add_argument("--timeout", type=float, default=30)
    expectation = parser.add_mutually_exclusive_group()
    expectation.add_argument("--expect")
    expectation.add_argument("--check-pi5-boot", action="store_true",
                             help="check one complete Pi 5 serial startup over the full capture window")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--append", action="store_true")
    parser.add_argument("--device", default=os.getenv("PI_SERIAL_DEV"))
    parser.add_argument("--baud", default=os.getenv("PI_SERIAL_BAUD", "115200"))
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    if args.check_pi5_boot and (args.append or args.baud != "115200"):
        parser.error("--check-pi5-boot requires 115200 baud and a new log")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("expected a positive finite timeout")
    speed = getattr(termios, "B" + args.baud, None)
    if not args.baud.isdecimal() or not speed:
        parser.error("unsupported baud rate")
    try:
        pattern = re.compile(args.expect.encode()) if args.expect is not None else None
    except re.error as exc:
        parser.error(str(exc))
    if args.device is None:
        devices = sorted(glob.glob("/dev/tty.usbmodem*") + glob.glob("/dev/ttyACM*"))
        if len(devices) > 1:
            print("multiple probes, specify --device", file=sys.stderr)
            return 3
        args.device = devices[0] if devices else ""
    if not args.device:
        print("no serial device", file=sys.stderr)
        return 4
    path = args.out
    if path is None:
        directory = Path(os.getenv("PI_ARTIFACT_DIR", "./artifacts/pi"))
        directory.mkdir(parents=True, exist_ok=True)
        now = time.time()
        ms = int((now - int(now)) * 1000)
        stamp = time.strftime("serial-%Y%m%dT%H%M%SZ", time.gmtime(now))
        path = directory / f"{stamp}-{ms:03d}-{os.getpid()}.log"
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
    try:
        fd = os.open(args.device, os.O_RDONLY | os.O_NOCTTY | os.O_NONBLOCK)
    except OSError as exc:
        print(exc, file=sys.stderr)
        return 4
    try:
        if not os.isatty(fd):
            print("expected a serial terminal", file=sys.stderr)
            return 4
        saved = termios.tcgetattr(fd)
        mode = termios.tcgetattr(fd)
        mode[:6] = [0, 0, termios.CS8 | termios.CREAD | termios.CLOCAL, 0, speed, speed]
        mode[6][termios.VMIN] = 1
        mode[6][termios.VTIME] = 0
        flags = os.O_APPEND if args.append else os.O_EXCL
        output = os.open(path, flags | os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        with os.fdopen(output, "ab") as log:
            if not stat.S_ISREG(os.fstat(output).st_mode):
                raise OSError("expected a regular log file")
            try:
                termios.tcsetattr(fd, termios.TCSAFLUSH, mode)
                if args.verbose:
                    print(f"ready {args.device} baud={args.baud} log={path}", file=sys.stderr, flush=True)
                return capture(fd, log, args.timeout, pattern, Pi5Boot() if args.check_pi5_boot else None)
            finally:
                try:
                    termios.tcsetattr(fd, termios.TCSAFLUSH, saved)
                except termios.error:
                    pass
    finally:
        os.close(fd)


def interrupt(signum, frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupt)
    try:
        sys.exit(main())
    except (KeyboardInterrupt, OSError, termios.error, OverflowError) as exc:
        print("capture failed", exc, file=sys.stderr)
        sys.exit(1)
