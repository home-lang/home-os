/* ELF layout for home-os userspace.
 *
 * Unlike userland/flat.ld this keeps the ELF headers: the kernel's loader
 * (kernel/src/loader/elf.home) reads them to find out where each segment
 * wants to live, so the addresses here are the ones it will map.
 *
 * 0x40200000 sits above the flat loader's fixed window at 0x40000000 and
 * below the user stack at 0x40100000..., so a session can exercise both
 * loaders without one landing on the other.
 */
ENTRY(_start)
PHDRS {
    text   PT_LOAD FLAGS(5); /* R | X */
    rodata PT_LOAD FLAGS(4); /* R */
    data   PT_LOAD FLAGS(6); /* R | W */
}
SECTIONS {
    . = 0x40200000;
    .text : { *(.text*) } :text
    . = ALIGN(0x1000);
    .rodata : { *(.rodata*) } :rodata
    . = ALIGN(0x1000);
    .data : { *(.data*) } :data
    .bss : { *(.bss*) *(COMMON) } :data
    /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
