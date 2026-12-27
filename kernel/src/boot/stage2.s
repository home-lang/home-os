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

/* Check if A20 is enabled by comparing memory wrap-around.
 * Runs with IF=0 so no interrupt handler observes the temporarily modified
 * bytes at 0x0500 / 0x100500. */
check_a20:
    pushf
    cli
    push %ds
    push %es
    push %di
    push %si
    push %bx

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
    xor %bx, %bx
    cmpb $0xFF, %es:(%di)
    jne .a20_not_wrapped
    mov $1, %bx
.a20_not_wrapped:

    /* Restore original values */
    pop %ax
    mov %al, %ds:(%si)
    pop %ax
    mov %al, %es:(%di)

    test %bx, %bx
    pop %bx
    pop %si
    pop %di
    pop %es
    pop %ds
    popf

    /* If wrapped (ZF=0), A20 is disabled (carry set) */
    jnz .a20_disabled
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
    /* Pre-initialize ACPI 3.0 extended attributes dword (bit 0 = 1 = valid)
     * so 20-byte BIOS responses never leave uninitialized garbage at +20. */
    movl $1, %es:20(%di)
    mov $0x0000E820, %eax
    mov $24, %ecx               /* Buffer size */
    mov $0x534D4150, %edx       /* 'SMAP' signature */
    int $0x15

    jc .e820_done               /* Carry = error or end */

    cmp $0x534D4150, %eax       /* Check signature */
    jne .e820_done

    /* Validate returned byte count (must be >= 20) */
    cmp $20, %ecx
    jb .e820_skip
    /* For 24-byte ACPI 3.0 entries, skip if ignore bit (bit 0) is clear */
    cmp $20, %ecx
    jbe .e820_check_len
    testl $1, %es:20(%di)
    jz .e820_skip
.e820_check_len:
    /* Skip zero-length entries */
    movl %es:8(%di), %eax
    orl %es:12(%di), %eax
    jz .e820_skip

    /* Valid entry */
    inc %bp
    add $24, %di

.e820_skip:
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
 * ELF64 program/section headers or Multiboot1 a.out header, then loads the full
 * image in <= 64-sector BIOS LBA chunks (with CHS fallback) into 0x10000+.
 * Refuses to silently truncate images larger than KERNEL_SECTORS_MAX.
 * ============================================================================
 */
load_kernel:
    /* Check if BIOS LBA extensions (INT 13h AH=41h) are available */
    movb $0, use_lba
    mov $0x41, %ah
    mov $0x55AA, %bx
    mov boot_drive, %dl
    int $0x13
    jc .probe_read
    cmp $0xAA55, %bx
    jne .probe_read
    movb $1, use_lba

.probe_read:
    /* Read first sector into scratch buffer 0x6000 to inspect ELF/MB1 metadata */
    movw $1, %dx
    movw $KERNEL_HDR_SEG, %bx
    movl $KERNEL_SECTOR, %eax
    call read_disk_sectors
    jc .load_error

    /* Default sector count and entry/BSS metadata */
    movw $KERNEL_SECTORS_DEFAULT, %cx
    movl $KERNEL_LOAD_ADDR, kernel_entry_addr
    movl $0, kernel_entry_addr + 4
    movl $0, mb1_load_end
    movl $0, mb1_bss_end

    /* Check ELF64 header at 0x6000: magic 0x464C457F and EI_CLASS == 2 */
    cmpl $0x464C457F, (KERNEL_HDR_ADDR)
    jne .probe_mb1
    cmpb $2, (KERNEL_HDR_ADDR + 4)
    jne .probe_mb1

    /* Derive ELF64 file size from PT_LOAD program headers (works on stripped
     * ELFs where e_shnum == 0), and take max with section header table end. */
    xorl %ebx, %ebx                         /* EBX = max file end */
    movl (KERNEL_HDR_ADDR + 32), %esi       /* e_phoff (low 32) */
    movzwl (KERNEL_HDR_ADDR + 54), %edi     /* e_phentsize */
    movzwl (KERNEL_HDR_ADDR + 56), %edx     /* e_phnum */
    testl %edx, %edx
    jz .elf_check_shdr
    testl %edi, %edi
    jz .elf_check_shdr
    cmpl $512, %esi
    jae .elf_check_shdr
.elf_ph_loop:
    movl %esi, %eax
    addl %edi, %eax
    cmpl $512, %eax
    ja .elf_check_shdr
    /* p_type == PT_LOAD (1) */
    cmpl $1, KERNEL_HDR_ADDR(%esi)
    jne .elf_ph_next
    movl KERNEL_HDR_ADDR + 8(%esi), %eax    /* p_offset (low 32) */
    addl KERNEL_HDR_ADDR + 32(%esi), %eax   /* + p_filesz (low 32) */
    cmpl %ebx, %eax
    jbe .elf_ph_next
    movl %eax, %ebx
.elf_ph_next:
    addl %edi, %esi
    decl %edx
    jnz .elf_ph_loop

.elf_check_shdr:
    movzwl (KERNEL_HDR_ADDR + 58), %eax     /* e_shentsize */
    movzwl (KERNEL_HDR_ADDR + 60), %edx     /* e_shnum */
    imul %edx, %eax
    testl %eax, %eax
    jz .elf_size_done
    addl (KERNEL_HDR_ADDR + 40), %eax       /* e_shoff (low 32) */
    cmpl %ebx, %eax
    jbe .elf_size_done
    movl %eax, %ebx
.elf_size_done:
    movl %ebx, %eax
    testl %eax, %eax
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
    /* Record load_end, bss_end, and entry_addr for flat-binary load + BSS zeroing */
    movl 24(%si), %eax                      /* load_end_addr */
    movl %eax, mb1_load_end
    movl 28(%si), %edx                      /* bss_end_addr */
    movl %edx, mb1_bss_end
    movl 32(%si), %edx                      /* entry_addr */
    testl %edx, %edx
    jz .mb1_calc_size
    movl %edx, kernel_entry_addr
.mb1_calc_size:
    /* Kernel size = load_end_addr (+24) - load_addr (+16) */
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
    jae .check_max_sectors
    movl $1, %eax
.check_max_sectors:
    /* Refuse to silently truncate kernels exceeding the 512 KB low-RAM buffer */
    cmpl $KERNEL_SECTORS_MAX, %eax
    ja .load_error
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
    push %cx
    push %bx
    push %eax
    push %dx

    call read_disk_sectors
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

/* Read DX sectors starting at LBA EAX into segment BX:0000 (LBA with CHS fallback) */
read_disk_sectors:
    cmpb $0, use_lba
    je .read_chs_fallback
    movw %dx, kernel_dap_count
    movw $0, kernel_dap_off
    movw %bx, kernel_dap_seg
    movl %eax, kernel_dap_lba
    movl $0, kernel_dap_lba_hi
    mov $kernel_dap, %si
    mov $0x42, %ah
    mov boot_drive, %dl
    int $0x13
    ret

.read_chs_fallback:
    /* Query CHS geometry with ES and DI preserved */
    push %es
    push %bp
    push %si
    push %di
    movw %dx, %cx                   /* sector count */
    movw %bx, %es                   /* destination segment */
    xorw %bx, %bx                   /* destination offset */
    movl %eax, %esi                 /* current LBA */
    push %cx
    push %es
    push %bx
    mov $18, %bp                    /* fallback SPT */
    mov $2, %di                     /* fallback heads */
    push %es
    push %di
    mov $0x08, %ah
    mov boot_drive, %dl
    int $0x13
    pop %di
    pop %es
    jc .s2_chs_geom_done
    and $0x3F, %cx
    test %cx, %cx
    jz .s2_chs_geom_done
    mov %cx, %bp                    /* SPT */
    movzx %dh, %di
    inc %di                         /* heads */
.s2_chs_geom_done:
    test %di, %di
    jnz .s2_chs_geom_ok
    mov $2, %di
.s2_chs_geom_ok:
    pop %bx
    pop %es
    pop %cx
.s2_chs_loop:
    push %cx
    mov %si, %ax
    xor %dx, %dx
    div %bp                         /* AX = temp, DX = LBA % SPT */
    inc %dx
    mov %dl, %cl                    /* sector */
    xor %dx, %dx
    div %di                         /* AX = cyl, DX = head */
    mov %al, %ch
    shl $6, %ah
    or %ah, %cl
    mov %dl, %dh
    mov boot_drive, %dl
    mov $0x0201, %ax
    int $0x13
    pop %cx
    jc .s2_chs_err
    inc %si
    add $512, %bx
    loop .s2_chs_loop
    clc
    jmp .s2_chs_ret
.s2_chs_err:
    stc
.s2_chs_ret:
    pop %di
    pop %si
    pop %bp
    pop %es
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

    /* If the loaded image is an ELF64 executable, load its PT_LOAD segments
     * to their p_paddr, zero [p_filesz, p_memsz) (.bss), and record e_entry.
     * Otherwise copy the flat binary to KERNEL_LOAD_ADDR and zero any MB1 BSS. */
    cmpl $0x464C457F, (KERNEL_LOW_ADDR)
    jne .copy_flat_kernel
    cmpb $2, (KERNEL_LOW_ADDR + 4)
    jne .copy_flat_kernel

    /* Record 64-bit e_entry (+24) */
    movl (KERNEL_LOW_ADDR + 24), %eax
    movl %eax, kernel_entry_addr
    movl (KERNEL_LOW_ADDR + 28), %eax
    movl %eax, kernel_entry_addr + 4

    /* Walk ELF64 program headers: e_phoff (+32), e_phentsize (+54), e_phnum (+56) */
    movl (KERNEL_LOW_ADDR + 32), %ebx
    addl $KERNEL_LOW_ADDR, %ebx      /* EBX = current Elf64_Phdr* */
    movzwl (KERNEL_LOW_ADDR + 54), %ebp /* EBP = phentsize */
    movzwl (KERNEL_LOW_ADDR + 56), %edx /* EDX = phnum */
.elf64_load_phdr:
    testl %edx, %edx
    jz .kernel_reloc_done
    /* Check p_type == PT_LOAD (1) */
    cmpl $1, (%ebx)
    jne .elf64_next_phdr

    /* Destination = p_paddr (+24), falling back to p_vaddr (+16) if 0 */
    movl 24(%ebx), %edi
    testl %edi, %edi
    jnz .elf64_have_dst
    movl 16(%ebx), %edi
.elf64_have_dst:
    /* Source = KERNEL_LOW_ADDR + p_offset (+8) */
    movl 8(%ebx), %esi
    addl $KERNEL_LOW_ADDR, %esi
    /* Copy p_filesz (+32) bytes */
    movl 32(%ebx), %ecx
    rep movsb
    /* Zero [p_filesz, p_memsz) (+40 - +32) bytes (.bss) */
    movl 40(%ebx), %ecx
    subl 32(%ebx), %ecx
    jbe .elf64_next_phdr
    xorl %eax, %eax
    rep stosb

.elf64_next_phdr:
    addl %ebp, %ebx
    decl %edx
    jmp .elf64_load_phdr

.copy_flat_kernel:
    /* Copy loaded flat kernel from low memory to high memory (1MB) */
    mov $KERNEL_LOW_ADDR, %esi
    mov $KERNEL_LOAD_ADDR, %edi
    movzwl loaded_kernel_sectors, %ecx
    shll $7, %ecx                   /* sectors * (512 / 4) = sectors * 128 dwords */
    rep movsl

    /* Zero Multiboot1 [load_end_addr, bss_end_addr) if present */
    movl mb1_load_end, %edi
    movl mb1_bss_end, %ecx
    testl %edi, %edi
    jz .kernel_reloc_done
    cmpl %edi, %ecx
    jbe .kernel_reloc_done
    subl %edi, %ecx
    xorl %eax, %eax
    rep stosb

.kernel_reloc_done:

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

    /* Call parsed ELF64 e_entry (or flat KERNEL_LOAD_ADDR) so SysV ABI stack
     * alignment (RSP % 16 == 8) holds */
    mov kernel_entry_addr(%rip), %rax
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
use_lba:
    .byte 0
.align 2
loaded_kernel_sectors:
    .word KERNEL_SECTORS_DEFAULT
.align 4
mb1_load_end:
    .long 0
mb1_bss_end:
    .long 0
.align 8
kernel_entry_addr:
    .quad KERNEL_LOAD_ADDR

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
