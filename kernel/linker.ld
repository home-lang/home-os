/* Linker script for home-os kernel */
/* Based on Multiboot2 specification */

ENTRY(_start)

PHDRS
{
    boot PT_LOAD FLAGS(5);   /* Read + Execute (.multiboot, .text) */
    rodata PT_LOAD FLAGS(4); /* Read only (.rodata — W^X separation) */
    data PT_LOAD FLAGS(6);   /* Read + Write (.data, .idt, .tdata, .bss, .tbss) */
}

SECTIONS
{
    /* Kernel loaded at 1MB physical */
    . = 1M;

    /* Export kernel start before any sections */
    __kernel_start = .;

    /* Boot headers MUST be at the very start of the image: the Multiboot1
       header within the first 8KB, the Multiboot2 header within 32KB. */
    .multiboot ALIGN(8) : {
        KEEP(*(.multiboot))
    } :boot

    /* Text section immediately after, in same RX segment */
    .text ALIGN(16) : {
        *(.text)
        *(.text.*)
    } :boot

    .rodata ALIGN(4K) : {
        *(.rodata)
        *(.rodata.*)
    } :rodata

    .data ALIGN(4K) : {
        *(.data)
        *(.data.*)
    } :data

    /* IDT table (writable, must be page-aligned) */
    .idt ALIGN(4K) : {
        *(.idt)
    } :data

    /* Initialized TLS data must precede __load_end so Multiboot loads it */
    .tdata ALIGN(4K) : {
        *(.tdata)
        *(.tdata.*)
    } :data

    /* End of data with file contents. Everything from __kernel_start to
       __load_end is copied verbatim by a Multiboot a.out-kludge loader; the
       gap up to __bss_end is zeroed by it. Both are read by the Multiboot1
       header in boot.s, so they must bracket .bss + .tbss exactly. */
    __load_end = .;

    . = ALIGN(4K);
    __bss_start = .;
    .bss (NOLOAD) : ALIGN(4K) {
        *(COMMON)
        *(.bss)
        *(.bss.*)
    } :data

    /* Zero-initialized TLS data must precede __bss_end so Multiboot zeroes it */
    .tbss (NOLOAD) : ALIGN(4K) {
        *(.tbss)
        *(.tbss.*)
    } :data

    __bss_end = .;

    /* Export kernel end */
    __kernel_end = .;
    __kernel_size = __kernel_end - __kernel_start;

    /DISCARD/ : {
        *(.eh_frame*)
        *(.comment)
        *(.note*)
    }
}
