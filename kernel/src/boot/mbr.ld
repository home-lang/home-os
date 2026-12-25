/* home-os MBR Linker Script
 *
 * BIOS loads MBR at 0x7C00, and _start immediately relocates the 512-byte
 * sector to 0x0600 before jumping to `relocated`. Link at VMA 0x0600 so
 * absolute symbols (`relocated`, `boot_drive`, `dap`, strings) resolve in
 * the relocated image; mbr.s emits the 64-byte partition table at offset 446
 * and the 0xAA55 signature at offset 510.
 */

OUTPUT_FORMAT("binary")
OUTPUT_ARCH(i386)
ENTRY(_start)

SECTIONS
{
    . = 0x0600;

    .text : {
        *(.text)
        *(.text.*)
    }

    .rodata : {
        *(.rodata)
        *(.rodata.*)
    }

    .data : {
        *(.data)
        *(.data.*)
    }

    ASSERT(. == 0x0600 + 512, "MBR must be exactly 512 bytes")

    /DISCARD/ : {
        *(.eh_frame)
        *(.comment)
        *(.note*)
        *(.bss)
    }
}
