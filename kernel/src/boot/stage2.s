/* home-os Stage 2 Bootloader
 *
 * Loaded by MBR at 0x7E00. Responsible for:
 *   1. Enabling A20 line (access memory above 1MB)
 *   2. Loading the kernel from disk
 *   3. Getting memory map from BIOS (E820)
 *   4. Setting up GDT for protected mode
 *   5. Transitioning to 32-bit protected mode
 *   6. Then transitioning to 64-bit long mode
 *   7. Jumping to kernel entry point
 *
 * Memory Layout:
 *   0x0500-0x7BFF  - Free (used for stack, data)
 *   0x7C00-0x7DFF  - MBR (relocated to 0x0600)
 *   0x7E00-0xFFFF  - Stage 2 bootloader (this code)
 *   0x10000+       - Kernel load area
 */

.code16
.section .text
.global _start

/* Constants */
.set STAGE2_BASE,       0x7E00
.set KERNEL_LOAD_ADDR,  0x100000    /* 1MB - kernel load address */
.set KERNEL_LOW_ADDR,   0x10000     /* Temporary kernel buffer (physical 0x10000 = 1000:0000) */
.set KERNEL_LOW_SEG,    0x1000      /* Real-mode segment for KERNEL_LOW_ADDR */
.set KERNEL_SECTOR,          33      /* Kernel starts after Stage 2 (sector 33) */
.set KERNEL_SECTORS_DEFAULT, 256     /* Fallback sector count (128KB) if header has no size */
.set KERNEL_SECTORS_MAX,     1024    /* Cap at 512KB (0x10000..0x8FFFF, below EBDA 0x9FC00) */
.set KERNEL_HDR_SEG,         0x0600  /* Temporary 512B probe buffer at physical 0x6000 */
.set KERNEL_HDR_ADDR,        0x6000
.set KERNEL_CHUNK_SECS,      64      /* Max sectors per INT 13h AH=42h read (<= 127 BIOS limit) */
.set KERNEL_CHUNK_SEG,       0x0800  /* 64 * 512 = 32KB = 0x8000 bytes = 0x0800 paragraphs */
.set E820_BUFFER,            0x5000  /* Safe low-RAM buffer (0x5000..0x5304), clear of Stage 2 (0x7E00+) */
.set MAX_E820_ENTRIES,       32
.set BOOT_MAGIC_STAGE2,      0x4F4F4248  /* 'HBOO' LE, unified with bootloader.home */

_start:
    /* Set up segments */
    cli
    cld
    xor %ax, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %fs
    mov %ax, %gs
    mov $0x7C00, %sp    /* Stack below Stage 2 */
    mov %ax, %ss
    sti

    /* Save boot drive */
    mov %dl, boot_drive

    /* Print Stage 2 banner */
    mov $msg_stage2, %si
    call print_string

    /* Enable A20 line */
    call enable_a20
    jc a20_failed

    mov $msg_a20_ok, %si
    call print_string

    /* Get memory map from BIOS (E820) */
    call get_memory_map

    /* Load kernel into low memory first (below 1MB) */
    mov $msg_loading, %si
    call print_string

    call load_kernel

    mov $msg_kernel_ok, %si
    call print_string

    /* Switch to protected mode */
    mov $msg_pmode, %si
    call print_string

    call switch_to_protected_mode
    /* Never returns - jumps to 32-bit code */

a20_failed:
    mov $msg_a20_fail, %si
    call print_string
    jmp halt

/* ============================================================================
 * A20 Line Activation
 * Tries multiple methods to enable A20 gate:
 *   1. BIOS INT 15h, AX=2401h
 *   2. Keyboard controller (8042)
 *   3. Fast A20 (port 0x92)
 * ============================================================================
 */
enable_a20:
    /* First check if A20 is already enabled */
    call check_a20
    jnc .a20_done       /* A20 already enabled */

    /* Method 1: BIOS */
    mov $0x2401, %ax
    int $0x15
    call check_a20
    jnc .a20_done

    /* Method 2: Keyboard controller */
    call .a20_keyboard
    call check_a20
    jnc .a20_done

    /* Method 3: Fast A20 */
    in $0x92, %al
    test $0x02, %al
    jnz .a20_fast_done  /* Already set */
    or $0x02, %al
    and $0xFE, %al      /* Don't reset CPU! */
    out %al, $0x92
.a20_fast_done:
    call check_a20
    jnc .a20_done

    /* All methods failed */
    stc
    ret

.a20_done:
    clc
    ret

/* A20 via keyboard controller */
.a20_keyboard:
    call .wait_8042_input
    mov $0xAD, %al      /* Disable keyboard */
    out %al, $0x64

    call .wait_8042_input
    mov $0xD0, %al      /* Read output port */
    out %al, $0x64

    call .wait_8042_output
    in $0x60, %al
    push %ax

    call .wait_8042_input
    mov $0xD1, %al      /* Write output port */
    out %al, $0x64

    call .wait_8042_input
    pop %ax
    or $0x02, %al       /* Set A20 bit */
    out %al, $0x60

    call .wait_8042_input
    mov $0xAE, %al      /* Enable keyboard */
    out %al, $0x64

    call .wait_8042_input
    ret

.wait_8042_input:
    push %cx
    mov $0xFFFF, %cx
.wait_8042_input_loop:
    in $0x64, %al
    test $0x02, %al
    jz .wait_8042_input_done
    dec %cx
    jnz .wait_8042_input_loop
.wait_8042_input_done:
    pop %cx
    ret

.wait_8042_output:
    push %cx
    mov $0xFFFF, %cx
.wait_8042_output_loop:
    in $0x64, %al
    test $0x01, %al
    jnz .wait_8042_output_done
    dec %cx
    jnz .wait_8042_output_loop
.wait_8042_output_done:
    pop %cx
    ret

/* Check if A20 is enabled by comparing memory wrap-around */
check_a20:
    push %ds
    push %es
    push %di
    push %si

    xor %ax, %ax
    mov %ax, %es
    mov $0x0500, %di    /* ES:DI = 0000:0500 */

    mov $0xFFFF, %ax
    mov %ax, %ds
    mov $0x0510, %si    /* DS:SI = FFFF:0510 = 0x100500 (wraps to 0x0500 if A20 off) */

    /* Save original values */
    mov %es:(%di), %al
    push %ax
    mov %ds:(%si), %al
    push %ax

    /* Write different values */
    movb $0x00, %es:(%di)
    movb $0xFF, %ds:(%si)

    /* Check if they're the same (A20 disabled = wrap-around) */
    cmpb $0xFF, %es:(%di)

    /* Restore original values */
    pop %ax
    mov %al, %ds:(%si)
    pop %ax
    mov %al, %es:(%di)

    pop %si
    pop %di
    pop %es
    pop %ds

    /* If equal, A20 is disabled (carry set) */
    je .a20_disabled
    clc                 /* A20 enabled */
    ret
.a20_disabled:
    stc                 /* A20 disabled */
    ret

/* ============================================================================
 * Get Memory Map (E820)
 * Stores memory map at E820_BUFFER for kernel to use
 * ============================================================================
 */
get_memory_map:
    push %es
    push %di
    push %ebx
    push %ecx
    push %edx
    push %bp

    xor %ax, %ax
    mov %ax, %es
    mov $E820_BUFFER + 4, %di   /* Leave room for entry count */
    xor %ebx, %ebx              /* Continuation value */
    xor %bp, %bp                /* Entry counter */

.e820_loop:
    mov $0x0000E820, %eax
    mov $24, %ecx               /* Buffer size */
    mov $0x534D4150, %edx       /* 'SMAP' signature */
    int $0x15

    jc .e820_done               /* Carry = error or end */

    cmp $0x534D4150, %eax       /* Check signature */
    jne .e820_done

    /* Valid entry */
    inc %bp
    add $24, %di

    /* Check for more entries */
    test %ebx, %ebx
    jz .e820_done

    cmp $MAX_E820_ENTRIES, %bp
    jl .e820_loop

.e820_done:
    /* Store full 32-bit zero-extended entry count at start of buffer and in boot_info */
    movl $0, (E820_BUFFER)
    mov %bp, (E820_BUFFER)
    movzx %bp, %eax
    movl %eax, boot_info_mmap_entries

    pop %bp
    pop %edx
    pop %ecx
    pop %ebx
    pop %di
    pop %es
    ret

/* ============================================================================
 * Load Kernel from Disk
 * Probes sector KERNEL_SECTOR into 0x6000 to derive exact kernel size from
 * ELF64 section headers or Multiboot1 a.out header, then loads the full image
 * in <= 64-sector BIOS LBA chunks into physical 0x10000+.
 * ============================================================================
 */
load_kernel:
    /* Read first sector into scratch buffer 0x6000 to inspect ELF/MB1 metadata */
    movw $1, kernel_dap_count
    movw $0, kernel_dap_off
    movw $KERNEL_HDR_SEG, kernel_dap_seg
    movl $KERNEL_SECTOR, kernel_dap_lba
    movl $0, kernel_dap_lba_hi

    mov $kernel_dap, %si
    mov $0x42, %ah
    mov boot_drive, %dl
    int $0x13
    jc .load_error

    /* Default sector count if no recognizable header provides a size */
    movw $KERNEL_SECTORS_DEFAULT, %cx

    /* Check ELF64 header at 0x6000: magic 0x464C457F and EI_CLASS == 2 */
    cmpl $0x464C457F, (KERNEL_HDR_ADDR)
    jne .probe_mb1
    cmpb $2, (KERNEL_HDR_ADDR + 4)
    jne .probe_mb1
    movzwl (KERNEL_HDR_ADDR + 58), %eax     /* e_shentsize */
    movzwl (KERNEL_HDR_ADDR + 60), %edx     /* e_shnum */
    imul %edx, %eax
    addl (KERNEL_HDR_ADDR + 40), %eax       /* e_shoff (low 32) */
    test %eax, %eax
    jz .sectors_ready
    addl $511, %eax
    shrl $9, %eax
    jmp .clamp_sectors

.probe_mb1:
    /* Scan first 512 bytes for Multiboot1 header (0x1BADB002) with a.out kludge (bit 16) */
    movw $KERNEL_HDR_ADDR, %si
    movw $120, %di
.probe_mb1_loop:
    cmpl $0x1BADB002, (%si)
    jne .probe_mb1_next
    movl 4(%si), %eax                       /* flags */
    testl $0x00010000, %eax                 /* a.out kludge bit 16 */
    jz .probe_mb1_next
    /* Verify Multiboot1 checksum: magic + flags + checksum == 0 */
    addl (%si), %eax
    addl 8(%si), %eax
    jnz .probe_mb1_next
    /* Kernel size = load_end_addr (+24) - load_addr (+16) */
    movl 24(%si), %eax
    subl 16(%si), %eax
    jbe .sectors_ready
    addl $511, %eax
    shrl $9, %eax
    jmp .clamp_sectors
.probe_mb1_next:
    addw $4, %si
    decw %di
    jnz .probe_mb1_loop
    jmp .sectors_ready

.clamp_sectors:
    cmpl $1, %eax
    jae .clamp_max
    movl $1, %eax
.clamp_max:
    cmpl $KERNEL_SECTORS_MAX, %eax
    jbe .store_clamped
    movl $KERNEL_SECTORS_MAX, %eax
.store_clamped:
    movw %ax, %cx

.sectors_ready:
    movw %cx, loaded_kernel_sectors
    movzx %cx, %eax
    shll $9, %eax                           /* sectors * 512 */
    movl %eax, boot_info_kernel_size

    movw $KERNEL_LOW_SEG, %bx               /* Current destination segment */
    movl $KERNEL_SECTOR, %eax               /* Current starting LBA */

.load_chunk_loop:
    test %cx, %cx
    jz .load_done

    movw $KERNEL_CHUNK_SECS, %dx
    cmp %dx, %cx
    jae .chunk_ready
    movw %cx, %dx                   /* Final partial chunk */

.chunk_ready:
    movw %dx, kernel_dap_count
    movw $0, kernel_dap_off
    movw %bx, kernel_dap_seg
    movl %eax, kernel_dap_lba
    movl $0, kernel_dap_lba_hi

    push %cx
    push %bx
    push %eax
    push %dx

    mov $kernel_dap, %si
    mov $0x42, %ah
    mov boot_drive, %dl
    int $0x13
    jc .load_error

    pop %dx
    pop %eax
    pop %bx
    pop %cx

    movzx %dx, %edi
    add %edi, %eax                  /* Advance LBA by sectors read */
    add $KERNEL_CHUNK_SEG, %bx      /* Advance segment by 32KB (0x0800 paragraphs) */
    sub %dx, %cx
    jmp .load_chunk_loop

.load_done:
    ret

.load_error:
    mov $msg_load_err, %si
    call print_string
    jmp halt

/* ============================================================================
 * Switch to Protected Mode
 * ============================================================================
 */
switch_to_protected_mode:
    cli

    /* Load GDT */
    lgdt gdt32_ptr

    /* Set PE bit in CR0 */
    mov %cr0, %eax
    or $0x01, %eax
    mov %eax, %cr0

    /* Far jump to flush prefetch and enter 32-bit mode */
    ljmp $0x08, $protected_mode_entry

/* ============================================================================
 * 32-bit Protected Mode Code
 * ============================================================================
 */
.code32
protected_mode_entry:
    /* Set up data segments */
    cld
    mov $0x10, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %fs
    mov %ax, %gs
    mov %ax, %ss
    mov $0x7C00, %esp

    /* Print 'P' to show we're in protected mode (direct VGA write) */
    movl $0x0F500F50, 0xB8000   /* 'PP' in white on black */

    /* Copy loaded kernel from low memory to high memory (1MB) */
    mov $KERNEL_LOW_ADDR, %esi
    mov $KERNEL_LOAD_ADDR, %edi
    movzwl loaded_kernel_sectors, %ecx
    shll $7, %ecx                   /* sectors * (512 / 4) = sectors * 128 dwords */
    rep movsl

    /* Now set up for long mode */
    /* Check for long mode support */
    mov $0x80000000, %eax
    cpuid
    cmp $0x80000001, %eax
    jb no_long_mode_32

    mov $0x80000001, %eax
    cpuid
    test $(1 << 29), %edx   /* LM bit */
    jz no_long_mode_32
    /* Record NX capability (bit 20) in %esi before enabling EFER */
    xor %esi, %esi
    test $(1 << 20), %edx   /* NX bit */
    jz .no_nx_bit_32
    mov $(1 << 11), %esi    /* EFER.NXE */
.no_nx_bit_32:

    /* Set up page tables for long mode */
    call setup_page_tables

    /* Load page table address */
    mov $pml4_table, %eax
    mov %eax, %cr3

    /* Enable PAE */
    mov %cr4, %eax
    or $(1 << 5), %eax      /* PAE bit */
    mov %eax, %cr4

    /* Enable long mode (and NXE when CPU supports it) in EFER MSR */
    mov $0xC0000080, %ecx   /* EFER MSR */
    rdmsr
    or $(1 << 8), %eax      /* LME bit */
    or %esi, %eax           /* NXE bit when supported */
    wrmsr

    /* Enable paging (enters long mode) */
    mov %cr0, %eax
    or $(1 << 31), %eax     /* PG bit */
    mov %eax, %cr0

    /* Load 64-bit GDT */
    lgdt gdt64_ptr

    /* Far jump to 64-bit code */
    ljmp $0x08, $long_mode_entry

no_long_mode_32:
    /* Print error and halt */
    movl $0x4F4E4F4F, 0xB8000   /* 'NO' in red */
    movl $0x4F4D4F4C, 0xB8004   /* 'LM' in red */
    jmp halt32

halt32:
    cli
    hlt
    jmp halt32

/* Set up identity-mapped page tables for first 2GB */
setup_page_tables:
    /* Zero out page tables */
    mov $pml4_table, %edi
    mov $4096 * 3, %ecx     /* 3 pages */
    xor %eax, %eax
    rep stosb

    /* PML4[0] -> PDPT */
    mov $pdpt_table, %eax
    or $0x03, %eax          /* Present + Writable */
    mov %eax, pml4_table

    /* PDPT[0] -> PD */
    mov $pd_table, %eax
    or $0x03, %eax
    mov %eax, pdpt_table

    /* Fill PD with 2MB huge pages (map first 1GB) */
    mov $pd_table, %edi
    mov $0x00000083, %eax   /* Present + Writable + Huge */
    mov $512, %ecx          /* 512 entries * 2MB = 1GB */

.fill_pd_loop:
    mov %eax, (%edi)
    movl $0, 4(%edi)        /* Upper 32 bits = 0 */
    add $0x200000, %eax     /* Next 2MB */
    add $8, %edi
    loop .fill_pd_loop

    ret

/* ============================================================================
 * 64-bit Long Mode Code
 * ============================================================================
 */
.code64
long_mode_entry:
    /* Set up 64-bit segments */
    mov $0x10, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %fs
    mov %ax, %gs
    mov %ax, %ss

    /* Set up 64-bit stack (16-byte aligned before call; call pushes 8 bytes
     * so entry sees SysV ABI RSP % 16 == 8) */
    mov $0x7C00, %rsp

    /* Print 'L' to show we're in long mode */
    movl $0x0F4C0F4C, 0xB8004   /* 'LL' after 'PP' */

    /* Prepare arguments for kernel_main */
    /* RDI = BOOT_MAGIC_STAGE2 ('HBOO' = 0x4F4F4248, matching boot_info.magic) */
    /* RSI = pointer to 32-byte Stage2BootInfo structure */
    mov $BOOT_MAGIC_STAGE2, %edi
    mov $boot_info, %rsi

    /* Call kernel entry so SysV ABI stack alignment (RSP % 16 == 8) holds */
    mov $KERNEL_LOAD_ADDR, %rax
    call *%rax
    jmp .halt64

/* 64-bit halt loop */
.halt64:
    cli
    hlt
    jmp .halt64

/* ============================================================================
 * 16-bit Helper Functions
 * ============================================================================
 */
.code16

/* Print null-terminated string (SI = string pointer) */
print_string:
    pusha
.ps_loop:
    lodsb
    test %al, %al
    jz .ps_done
    mov $0x0E, %ah
    mov $0x07, %bx
    int $0x10
    jmp .ps_loop
.ps_done:
    popa
    ret

/* Halt */
halt:
    cli
    hlt
    jmp halt

/* ============================================================================
 * Data Section
 * ============================================================================
 */
.section .data

boot_drive:
    .byte 0
.align 2
loaded_kernel_sectors:
    .word KERNEL_SECTORS_DEFAULT

/* Messages */
msg_stage2:
    .asciz "home-os Stage2\r\n"
msg_a20_ok:
    .asciz "A20 enabled\r\n"
msg_a20_fail:
    .asciz "A20 FAILED!\r\n"
msg_loading:
    .asciz "Loading kernel...\r\n"
msg_kernel_ok:
    .asciz "Kernel loaded\r\n"
msg_pmode:
    .asciz "Entering protected mode...\r\n"
msg_load_err:
    .asciz "Kernel load error!\r\n"

/* Kernel load DAP */
.align 4
kernel_dap:
    .byte 16                    /* Size */
    .byte 0                     /* Reserved */
kernel_dap_count:
    .word 0                     /* Sectors to read */
kernel_dap_off:
    .word 0                     /* Offset (0x0000) */
kernel_dap_seg:
    .word KERNEL_LOW_SEG        /* Segment (0x1000 -> phys 0x10000) */
kernel_dap_lba:
    .long 0                     /* LBA low */
kernel_dap_lba_hi:
    .long 0                     /* LBA high */

/* Unified 32-byte Stage2BootInfo ABI (matches kernel/src/boot/bootloader.home) */
.align 8
boot_info:
    .long BOOT_MAGIC_STAGE2          /* +0:  Magic 'HBOO' (0x4F4F4248 LE) */
    .long boot_info_end - boot_info  /* +4:  Struct size (32 bytes) */
    .quad E820_BUFFER + 4            /* +8:  Physical address of E820 entries array */
boot_info_mmap_entries:
    .long 0                          /* +16: Actual E820 entry count */
boot_info_kernel_size:
    .long KERNEL_SECTORS_DEFAULT * 512 /* +20: Loaded kernel size in bytes */
    .quad KERNEL_LOAD_ADDR           /* +24: Kernel physical load address */
boot_info_end:

/* 32-bit GDT */
.align 16
gdt32:
    .quad 0                     /* Null descriptor */
    .quad 0x00CF9A000000FFFF    /* Code: base=0, limit=4GB, 32-bit */
    .quad 0x00CF92000000FFFF    /* Data: base=0, limit=4GB, 32-bit */
gdt32_end:

gdt32_ptr:
    .word gdt32_end - gdt32 - 1
    .long gdt32

/* 64-bit GDT */
.align 16
gdt64:
    .quad 0                     /* Null descriptor */
    .quad 0x00209A0000000000    /* Code: 64-bit */
    .quad 0x0000920000000000    /* Data */
gdt64_end:

gdt64_ptr:
    .word gdt64_end - gdt64 - 1
    .quad gdt64

/* ============================================================================
 * BSS Section - Page Tables
 * ============================================================================
 */
.section .bss
.align 4096

pml4_table:
    .skip 4096

pdpt_table:
    .skip 4096

pd_table:
    .skip 4096
