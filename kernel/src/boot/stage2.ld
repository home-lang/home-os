/* home-os Stage 2 Bootloader Linker Script
 *
 * Stage 2 is loaded by MBR at 0x7E00 (right after MBR at 0x7C00).
 * Maximum size: 32 sectors = 16KB = 0x4000 bytes
 * Address range: 0x7E00 - 0xBDFF
 */

OUTPUT_FORMAT("binary")
OUTPUT_ARCH(i386)
ENTRY(_start)

SECTIONS
{
    . = 0x7E00;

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

    __stage2_loaded_end = .;

    /* Ensure the disk-loaded Stage 2 binary does not exceed 16KB (32 sectors) */
    ASSERT(__stage2_loaded_end <= 0x7E00 + 0x4000, "Stage 2 bootloader exceeds 16KB!")

    /* BSS section for page tables - page aligned at 0x10000 (NOLOAD, outside 16KB image) */
    . = 0x10000;
    .bss (NOLOAD) : ALIGN(4096) {
        __bss_start = .;
        *(.bss)
        *(.bss.*)
        *(COMMON)
        __bss_end = .;
    }

    /DISCARD/ : {
        *(.eh_frame)
        *(.comment)
        *(.note*)
    }
}
