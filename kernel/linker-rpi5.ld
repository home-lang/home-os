/* Linker script for HomeOS on Raspberry Pi 5 (ARM64) */

/* Entry point */
ENTRY(_start)

PHDRS
{
    text PT_LOAD FLAGS(5);   /* Read + Execute (.text.boot, .text, .vectors) */
    rodata PT_LOAD FLAGS(4); /* Read only (.rodata — W^X separation) */
    data PT_LOAD FLAGS(6);   /* Read + Write (.data, .bss, .stack, .page_tables) */
}

/* Memory layout for Raspberry Pi 5
 * The kernel is loaded at 0x80000 by the firmware
 */
MEMORY
{
    RAM (rwx) : ORIGIN = 0x80000, LENGTH = 32M
}

SECTIONS
{
    /* Kernel load address */
    . = 0x80000;

    /* Boot code section - must be first */
    .text.boot : {
        KEEP(*(.text.boot))
    } > RAM :text

    /* Code section */
    .text : ALIGN(4096) {
        *(.text)
        *(.text.*)
    } > RAM :text

    /* Exception vectors (executable, 2KB aligned) */
    .vectors : ALIGN(2048) {
        *(.vectors)
    } > RAM :text

    /* Read-only data */
    .rodata : ALIGN(4096) {
        *(.rodata)
        *(.rodata.*)
    } > RAM :rodata

    /* Data section */
    .data : ALIGN(4096) {
        *(.data)
        *(.data.*)
    } > RAM :data

    /* BSS section (uninitialized data) */
    .bss (NOLOAD) : ALIGN(4096) {
        __bss_start = .;
        *(.bss)
        *(.bss.*)
        *(COMMON)
        . = ALIGN(8);
        __bss_end = .;
    } > RAM :data

    /* Unmapped 4KB guard gap between .bss and .stack to trap stack overflow */
    . = ALIGN(4096);
    __stack_guard_start = .;
    . = . + 4096;
    __stack_guard_end = .;

    /* Stack (16KB per CPU core, 4 cores = 64KB total) */
    .stack (NOLOAD) : ALIGN(4096) {
        __stack_bottom = .;
        . = . + 0x10000; /* 64KB stack space */
        . = ALIGN(16);
        __stack_top = .;
    } > RAM :data

    /* Page tables (requires 16KB alignment for TTBR) */
    .page_tables (NOLOAD) : ALIGN(16384) {
        page_tables_start = .;
        . = . + 0x10000; /* 64KB for page tables */
        page_tables_end = .;
    } > RAM :data

    /* Kernel end marker */
    __kernel_start = 0x80000;
    __kernel_end = .;
    __kernel_size = __kernel_end - __kernel_start;

    /* Discard sections we don't need (preserve .gnu.build-id and similar) */
    /DISCARD/ : {
        *(.eh_frame*)
        *(.comment)
        *(.note.GNU-stack)
    }
}

ASSERT(_start == ORIGIN(RAM), "Pi 5 kernel must start at the firmware load address")
ASSERT(__stack_top % 16 == 0, "AArch64 requires a 16-byte-aligned stack")
