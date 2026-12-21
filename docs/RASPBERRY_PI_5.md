# HomeOS on Raspberry Pi 5

The serial profile builds a native Home kernel and stages the files for a
Raspberry Pi 5 Model B boot partition. It uses the dedicated debug UART for an
early banner and reports whether x0 is nonzero, the debug receive setting, the counter frequency
and a counter progress check. It never reads memory through
that unbounded address. The serial profile has no Linux or Bun runtime. Physical boot and the serial
shell are tracked in [#57](https://github.com/home-lang/home-os/issues/57) and
[#63](https://github.com/home-lang/home-os/issues/63).
Build profiles and CI are tracked in [#54](https://github.com/home-lang/home-os/issues/54).
The first boot capture on a Raspberry Pi 5 Model B is still pending.

## Separate receive-only emulator test

The [virt telemetry entry](../kernel/src/virt_heartbeat.home) runs on QEMU
AArch64 virt only. It reserves the emulated PL011 for reception and reports
to guest RAM. It is separate from the Pi debug console and the serial media
below. The [Drone harness](https://github.com/stacksjs/drone/blob/main/docs/raspberry-pi.md#test-the-homeos-heartbeat-receiver-in-qemu)
checks the guest against a second receiver and rejects any serial output.

The guest links only the [receive module](../kernel/src/drivers/serial/pl011_rx.home)
of the polling driver. The virt entry sets up its own emulated UART with
transmit disabled. An empty FIFO preserves partial input. A disabled
receiver, internal loopback or any data register error ends the session in state 5, clears
the freshness mask and invalidates the monitor sample. The host exercises
a serial break inside a frame after establishing all three fresh readings.

The Pi serial image includes the same receive module for the
[register tests](testing/PI5_E2E.md#check-the-polling-driver-without-a-board).
Its startup path only prints diagnostics. Keep UART10 dedicated to the
debug console. This check establishes no physical telemetry link.

The [linked monitor](../apps/telemetry_monitor.home) runs at kernel privilege
on the same core. This interface provides no process isolation. Its v1 call
takes eight unsigned 64-bit scalars in x0 through x7 in order, with no device
handles or pointers. Link 1 means the emulated PL011 and fixed PX4 quadrotor
profile (system 1, component 1). It is followed by receiver state, local
counter, frequency in Hz, heartbeat, battery and position receipt ticks,
then battery percentage. Receipts use the same counter. Zero means unseen.
Future receipts and ages over one second are unavailable.

The kernel copies the x0 result to offset 200 as a little-endian u64.
Bits 24 through 31 hold version 1, bits 16 through 23 repeat receiver state,
bits 8 through 15 flag missing heartbeat (1), battery (2) and position (4).
The low byte is 0 to 100 only for a matched receiver with all three fresh
samples and a valid percentage. Otherwise it is 255. Upper bits are zero.
Unknown links or states and matched frequencies outside 1000 to 4294967295 Hz
return a zero word. Freshness alone cannot establish a valid navigation fix.

The [isolated test entry](../kernel/src/virt_monitor.home) reads a count
from 0x42000000 followed by up to 24 rows of eight u64 arguments. It
writes results at 0x41000008 and publishes the count at 0x41000000 last.
It boots separately from the serial receiver.

The test page starts at 0x41000000. Offset 8 counts consumed bytes.
Offsets 160, 168, 176, 184 and 192 hold little-endian 64-bit counts of
decoded frames, heartbeats from other sources, other autopilots, generic
vehicles and other vehicle types. Only checksum-valid unsigned frames
of the three supported message types enter the decoded count. Each
mismatched heartbeat enters one category, in that order. The selected
source is system 1 and component 1. It must report PX4 and a quadrotor.
An identity change on that source after matching ends the session.
Six 64-bit words at offsets 208 through 248 measure coverage on
the guest clock. Offsets 208 and 216 hold the first fully fresh tick
and the sum of closed fresh intervals. Offsets 224 and 232 hold the
number and longest duration of recovered gaps. Offset 240 holds the
open gap start or zero. Offset 248 sums recovered gap ticks. Changing
between incomplete masks does not split a gap. Startup contributes
nothing. Once coverage has begun and the receiver terminates, subtract
240 from 144 (using their stored values) to get terminal gap ticks.
A stop while fresh produces a zero terminal gap. All three durations
must sum to the elapsed ticks since first coverage. Read after the
terminal state is published. These counts time observed transitions,
including any delay while the virtual CPU is paused.

### Which readings were missing?

After first full coverage, each incomplete interval contributes ticks
to exactly one group based on the prior freshness bits. Changes between
incomplete combinations keep the same gap open. The receiver moves the
open counts to recovered counts and clears them only when all readings
are fresh again. On termination the open counts describe the final gap.

| Missing readings | Recovered offset | Open offset |
| --- | ---: | ---: |
| Heartbeat | 296 | 352 |
| Battery | 304 | 360 |
| Heartbeat and battery | 312 | 368 |
| Position | 320 | 376 |
| Heartbeat and position | 328 | 384 |
| Battery and position | 336 | 392 |
| All three | 344 | 400 |

Read these little-endian u64 words after termination. The recovered
column must sum to the ticks at 248. After first full coverage, the
open column must sum to the end tick at 144 minus the gap start at 240.
A stop while fully fresh leaves all open counts zero. Older guests used
these addresses for frame bytes. Always pair the guest and host revisions.
These groups explain local availability only. Buffered readings can
still be old at their source.

### Position timing in the emulator

Only accepted LOCAL_POSITION_NED fixes update these additional little-endian
u64 words. The receiver compares elapsed guest ticks with the controller's
unsigned 32-bit boot milliseconds. It accepts forward wrap and excludes
duplicates, ambiguous or backward changes and nonfinite vectors.

| Offset | Meaning |
| --- | --- |
| 256 | 0 until two valid positions, 1 for measured changes, 2 for a timing range error |
| 264 | Current rise above the lowest earlier or current offset |
| 272 | Current drop below the highest earlier or current offset |
| 280 | Largest observed rise, indicating relative lag growth |
| 288 | Largest observed drop, indicating catch-up |

Read the position timing values only when
status is 1, after input has settled or the guest has stopped. Divide each
value by the counter frequency at 152 for milliseconds. The receiver uses
integer thousandths of a tick. Each change is 1000 times the local tick
advance minus the frequency times the source millisecond advance. No
per-frame time rounding is needed. A regressing counter, a scaled local
interval or an accumulated rise or drop above 2^63 − 1 invalidates timing
for the rest of the boot. Reception and heartbeat expiry continue.

A fixed delay present from the first fix cancels out. Clock drift, host
scheduling and buffering can all change these measurements. They cannot
establish sample age or identify where a queue formed.

### Check time spent assembling a frame

In the virt guest, offset 416 stores the longest local frame span in raw
counter ticks. Divide by the frequency at 152 for seconds. Zero can mean
no eligible frame. Earlier builds used this offset for frame bytes. Pair
the reader with the matching guest. The 280-byte buffer now starts at 424
and its 280 first-read timestamps start at 704 within the 4 KiB test page.

The receiver measures from the start of the poll for a candidate's
first byte through the return of the final poll that enables decoding.
The span includes a stall inside either poll. It checks valid checksums for system 1,
component 1 heartbeats and, after a match, battery and local position
messages. When resynchronizing after a damaged envelope, the retained
bytes keep their own timestamps. A span greater than one counter second
ends reception in state 5, with the span at 416 and zero UART error at
408. The delayed frame cannot refresh the monitor. The independent
heartbeat deadline still applies. The test cannot bound time before a
byte was read, including any complete frame waiting in the UART.

A valid data read gets a second counter sample after the poll. The receiver
uses that tick for the receipt and checks the previous heartbeat deadline
again before decoding. If the gap exceeds 1.5 seconds the session expires
in state 3. The consumed byte at offset 8 counts toward the total, but the
previous receipt, sequence and accepted count stay unchanged. A UART fault
reported by the poll still takes precedence and ends reception in state 5.

Run `python3 -B scripts/pi/test-virt-receipts.py path/to/kernel.elf`
against the linked virt heartbeat image using Unicorn 2.1.4, LLVM nm and
objcopy. The Drone harness can run this on its guest ELF when
`HOMEOS_TEST_PYTHON` names that interpreter. The test advances the emulated
counter during the final data read at 54 MHz, 62.5 MHz and 1,000,000,001 Hz.
It checks equality and one tick past the frame and session limits. These
are instruction-level tests. They cannot measure physical UART latency,
CPU ordering on a board or the upstream age of a queued frame.

### Distinguish a receive error from silence

In the virt guest, read the 64-bit word at offset 408 after terminal
state 5. Zero means no UART fault was recorded. The upper nibble of
the code identifies its source. The lower nibble uses bits 3 through
0 for overrun, break, parity and framing errors respectively.

| Code | Observation |
| --- | --- |
| 0x11 to 0x1f | UARTDR error flags, excluding the received octet |
| 0x20 | Receiver disabled or internal loopback selected |
| 0x31 to 0x3f | UARTRIS line error flags |

The poll checks [raw status bits 10 through 7](https://github.com/torvalds/linux/blob/master/include/linux/amba/serial.h)
before testing the empty flag and again after reading data. Pending
errors stop the poll before the data read. Errors observed on the
second check discard the word, even when its own flags were clear.
Neither check acknowledges interrupts or clears errors. A raw fault
describes the link and cannot identify the affected byte. A fault
after the final check can only be observed on a subsequent poll.

Run `python3 -B scripts/pi/test-pl011.py` with Unicorn 2.1.4, LLVM tools
and the same PROJECT_BUILD_DIR as the serial build. The test instruments
the compiled driver at the Pi debug address. It also runs the staged kernel
from its load address to the halt loop with emulated registers and checks
the emitted bytes with the host boot reader. Cases include a missing device
tree, a stopped or regressing counter and interrupted transmission. This
does not exercise the EEPROM, the physical UART or a real Pi. The serial boot entry only
reports control state. It never polls for aircraft data.

### Counter frequency on QEMU 10.2.2

The TCG emulator [computes a whole-nanosecond period](https://github.com/qemu/qemu/blob/v10.2.2/target/arm/cpu.c#L1164-L1186)
and [divides the virtual clock by that period](https://github.com/qemu/qemu/blob/v10.2.2/target/arm/helper.c#L1258-L1262).
The declared counter frequency alone cannot establish the correspondence
between guest milliseconds and virtual time.

| Declared frequency | Period used by QEMU | Virtual time for 1,500 guest ms |
| --- | --- | --- |
| 54 MHz | 18 ns | 1,458 ms |
| 62.5 MHz | 16 ns | 1,500 ms |
| 1 GHz | 1 ns | 1,500 ms |

At 54 MHz the counter therefore advances about 2.88% faster than the
declaration implies. A gap near the deadline can expire on that guest
and renew at 62.5 MHz. The receiver expires only after the threshold,
on its next check. Host writes and guest consumption also differ in time.
Keep the measured ticks, declared frequencies and deadlines intact in
replay reports. The table describes this emulator, not a physical Pi clock.

Diagnostics cannot renew a receipt. These offsets are for host tests
only. No application ABI or board telemetry port has been qualified.

The receiver retains up to 280 bytes. After a length or checksum failure
on one of the three known unsigned messages, it scans the retained suffix
for a following frame. A dropped byte can otherwise hide a valid change of
autopilot. Every scan consumes at least one byte or waits for more input.
Unknown message IDs and signed envelopes are skipped as units. An
incomplete declared envelope can still delay reception until more bytes
arrive. The heartbeat timeout remains independent of that buffer.

Run the linked Drone harness with this checkout. Its recovery cases split
the next start marker across writes and check that a changed autopilot
ends the session even after a damaged length. The checks cover both
MAVLink versions on the emulator. They do not qualify a physical UART.

## Build serial media

The tested Apple silicon build uses [Home 9724bc1](https://github.com/home-lang/home/commit/9724bc1f23430c0593c7ea9e039de6f94bda6d83)
in Debug mode and Zig `0.17.0-dev.2163+89ff10d56`. The debug RX build also passed with Zig `0.17.1`. This compiler is specific to
the test below. Qualification for the shared HomeOS toolchain is still
[open](https://github.com/home-lang/home-os/issues/115). The separate
AArch64 QEMU gate runs on the generic virt machine.

Set `HOME_COMPILER` and `ZIG` to absolute paths to those executables.
Install curl and shasum. The build downloads the pinned device trees over HTTPS.
Run from a clean HomeOS checkout with a private output directory. The build
refuses to replace an existing `rpi5` directory. For a repeat build, set
`PROJECT_BUILD_DIR` to a fresh directory. The default is `build`.

```sh
./scripts/build.sh rpi5 --profile=serial
```

For a reproducibility check, add LLVM tools to PATH and run
`./scripts/pi/test-serial-build.sh`. It compares the direct build with
`unified arm64 --profile=serial`, checks the ELF entry, independently extracts
the image, and exercises failed builds and overwrite refusal. On macOS, Homebrew
provides LLVM and QEMU via `brew install llvm qemu`. The generic `all`
command is still pending under #54. Do not use it as evidence of a Pi build.

`build/rpi5/boot/` contains:

- `kernel_2712.img`, a raw AArch64 image linked at `0x80000`.
- `config.txt`, which sets the load address and enables firmware serial output.
- The Raspberry Pi 5 Model B device trees `bcm2712-rpi-5-b.dtb`,
  `bcm2712-d-rpi-5-b.dtb` and `bcm2712d0-rpi-5-b.dtb`. The EEPROM selects
  the file that matches the board.

The ELF with symbols is at `build/rpi5/bin/home-kernel.elf`. The
[firmware fetcher](../scripts/pi/fetch-firmware-dtb.sh) checks each device tree
against the SHA-256 digest from the pinned Raspberry Pi firmware revision.
Raspberry Pi 5 loads its firmware from the board's EEPROM.
[Raspberry Pi firmware documentation](https://www.raspberrypi.com/documentation/computers/config_txt.html#boot-options)

## Build a serial disk image

Use the compiler paths and tools above, Python 3.9 or later and a private
host filesystem supporting hard links. This command includes the serial
build. Start with an empty directory even if you already staged the files.

```sh
PROJECT_BUILD_DIR=$(mktemp -d) || exit 1
export PROJECT_BUILD_DIR
./scripts/build.sh pi-image --target=rpi5 --profile=serial
shasum -a 256 "$PROJECT_BUILD_DIR/rpi5/home-os-rpi5-serial.img"
```

The 513 MiB raw image has an MBR and one 512 MiB [FAT32](https://www.pcjs.org/documents/papers/microsoft/MS_FAT_OVERVIEW_103-2000-12-06.pdf)
boot partition starting at sector 2048. The host writer checks all five files
and reads back the entire image before publishing it. It opens no drive.
FAT timestamps default to 2000-01-01 UTC. An explicit `SOURCE_DATE_EPOCH`
must fall in 1980 through 2107 and rounds down to two-second resolution.
The serial profile has fixed sizes. A/B root filesystems, data storage and
TV setup remain open under [#108](https://github.com/home-lang/home-os/issues/108).

With 7-Zip (`7z`), LLVM and Python Unicorn 2.1.4 installed, run
`./scripts/pi/test-serial-image.sh`. It compares two builds, extracts
the files independently, runs the emulated register checks on the recovered
kernel and exercises rejection of damaged inputs. These tests cannot verify
EEPROM startup, board timing or electrical connections.

## Capture the first physical boot

1. Use a blank spare microSD. **Writing the disk image erases the selected
   drive.** In [Raspberry Pi Imager](https://www.raspberrypi.com/software/),
   select the extracted `home-os-rpi5-serial.img` as a custom image, confirm
   the spare card by name and capacity, skip OS customisation and let
   verification finish. Eject the card and insert it in the unpowered Pi 5.
   If using only the staged files instead, copy the five files inside
   `boot/` to the root of an existing empty FAT32 boot partition.
2. Connect a Raspberry Pi Debug Probe or a compatible 3.3 V UART adapter
   with the correct cable to the Pi 5's dedicated three-pin debug connector.
   Open the serial port at 115200 baud, 8 data bits, no parity, one stop bit
   and no flow control.
3. Start a serial capture before powering on the board. Look for the five
   lines below. The frequency is an example. Firmware text alone
   cannot demonstrate kernel entry. The code assumes the firmware has already
   enabled UART10 transmit at the Model B debug UART address.

   ```text
   HomeOS rpi5: EL1 kernel_main reached
   HomeOS rpi5: device tree address received
   HomeOS rpi5: debug RX enabled
   HomeOS rpi5: counter Hz 54000000
   HomeOS rpi5: counter advanced
   ```

   The third line can also read `HomeOS rpi5: debug RX unavailable`.
   Both values are valid boot evidence. Use the reader shipped with the
   image. The five-line checker rejects older four-line captures.
   Firmware may enable transmit alone. The kernel reads UART10 control
   once for this check, leaves queued data untouched and does not change
   the port configuration. Enabled requires UARTEN and RXE set and LBE
   clear in the [PL011 control register](https://github.com/torvalds/linux/blob/master/include/linux/amba/serial.h).
   This says nothing about pin routing, baud accuracy or received bytes.
   Keep the [dedicated debug port](https://www.raspberrypi.com/documentation/computers/configuration.html#configure-uarts)
   separate from the aircraft link. In the virt receiver, disabled RX or
   internal loopback ends the session before consuming a data byte.

   From the HomeOS checkout, select the verified probe and use a fresh log.
   Wait for the reader to print `ready` before applying power. Keep the
   console connected for the full window.

   ```sh
   umask 077
   session=$(mktemp -d) || exit 1
   echo "$session"
   scripts/pi/pi-serial.sh --check-pi5-boot --baud 115200 -v --timeout 60 \
     --device /dev/cu.usbmodemYOURPROBE --out "$session/console.log"
   ```

   Exit 0 confirms only the expected text in this capture. Exit 5 means
   missing, invalid or extra output. Other nonzero results indicate a
   setup or capture failure. Keep the log private. The input queue is
   flushed before readiness, but a replay after that point can still
   produce matching text.

4. Record the Pi board revision, EEPROM version and kernel image digest with the
   serial capture in [#57](https://github.com/home-lang/home-os/issues/57).
   Include the last firmware output if any line is missing or unexpected.
   The reader retains the first failure through the capture window. It
   identifies a missing device tree address, a reported frequency below
   1000 Hz or a counter that failed to advance. Other malformed messages
   retain the line number. A later valid banner cannot clear the failure.

The decimal frequency comes from CNTFRQ_EL0. Record the actual value.
The kernel samples CNTVCT_EL0 before and after printing that frequency.
A value below 1000 Hz falls outside the emulator receiver range. An equal
or decreasing sample pair reports `counter did not advance` for an in-range
frequency. Neither test calibrates elapsed time against a reference clock.
A full UART FIFO for a million consecutive polls ends output immediately.
The kernel returns to the boot halt loop without enabling telemetry.

Use a suitable power supply and keep a known-good Raspberry Pi OS card
available to check the board, power and serial connection independently.
[Raspberry Pi serial configuration](https://www.raspberrypi.com/documentation/computers/configuration.html#enable-early-console-for-linux)
and [Raspberry Pi Debug Probe](https://www.raspberrypi.com/documentation/microcontrollers/debug-probe.html).

## Check the shared boot code on a development machine

Use the same Home and Zig versions as the serial build above. The
[CI pin c1818b32](https://github.com/home-lang/home/blob/c1818b32ac776b35ccb31a27cedd3400ffbbac12/src/main.zig#L3303-L3340)
predates the [AArch64 kernel backend](https://github.com/home-lang/home/commit/29b9eb740).
The native application backend in that revision does not handle freestanding
kernel builds. Keep the shared pin migration gated on the full Appendix A checks.

With QEMU and LLVM tools on PATH, run from the HomeOS checkout.

```sh
./scripts/boot-gate-aarch64.sh
./scripts/build.sh mvk
./scripts/boot-test.sh
```

The first command checks the generic ARM64 guest at direct ELF entry and raw
EL2 entry. Both paths must print the unsigned decimal limits and verify
unaligned byte fills and copies, zero lengths and untouched guard bytes.
The other commands build and boot a separate x86 proof of life. These tests
do not execute the Pi UART driver or establish physical boot.

## Drone companion target

The first integration milestone is a native Pi 5 telemetry receiver. It needs a
measured boot, a verified link, a monotonic receive clock and evidence that
disconnect produces stale or unavailable telemetry. The flight controller and
independent pilot link retain authority during companion bring-up. Running the
existing Drone app also requires a qualified native runtime contract.
[Drone companion qualification](https://github.com/stacksjs/drone/issues/114)

GPIO, interrupt handling, timers, memory discovery, SMP, USB, Ethernet,
storage, graphics and a serial shell have separate board milestones.
[Pi 5 bring-up issues](https://github.com/home-lang/home-os/issues/113)
