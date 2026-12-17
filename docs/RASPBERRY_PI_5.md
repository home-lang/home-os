# HomeOS on Raspberry Pi 5

The serial profile builds a native Home kernel and stages the files for a
Raspberry Pi 5 Model B boot partition. It uses the dedicated debug UART for an
early banner and reports whether x0 is nonzero. It never reads memory through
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

The test page starts at 0x41000000. Offset 8 counts consumed bytes.
Offsets 160, 168, 176, 184 and 192 hold little-endian 64-bit counts of
decoded frames, heartbeats from other sources, other autopilots, generic
vehicles and other vehicle types. Only checksum-valid unsigned frames
of the three supported message types enter the decoded count. Each
mismatched heartbeat enters one category, in that order. The selected
source is system 1 and component 1. It must report PX4 and a quadrotor.
An identity change on that source after matching ends the session.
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
in Debug mode and Zig `0.17.0-dev.2163+89ff10d56`. This compiler is specific to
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

## Capture the first physical boot

1. Copy the contents of `build/rpi5/boot/` to the root of a FAT32 partition on
   a spare microSD card. Eject the card and insert it in the Pi 5.
2. Connect a Raspberry Pi Debug Probe or a compatible 3.3 V UART adapter
   with the correct cable to the Pi 5's dedicated three-pin debug connector.
   Open the serial port at 115200 baud, 8 data bits, no parity, one stop bit
   and no flow control.
3. Start a serial capture before powering on the board. Look for both candidate HomeOS lines below. Firmware text alone
   cannot demonstrate kernel entry. The code assumes the firmware has already
   enabled UART10 transmit at the Model B debug UART address.

   ```text
   HomeOS rpi5: EL1 kernel_main reached
   HomeOS rpi5: device tree address received
   ```

4. Record the Pi board revision, EEPROM version and kernel image digest with the
   serial capture in [#57](https://github.com/home-lang/home-os/issues/57).
   Include the last firmware output if either line is missing.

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
