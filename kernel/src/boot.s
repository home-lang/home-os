/* Boot assembly for home-os kernel */
/* Multiboot2-compliant 32-bit -> 64-bit transition */

.set MAGIC,    0xe85250d6                # Multiboot2 magic number
.set ARCH,     0                         # Architecture: i386 (32-bit protected mode)
.set HEADER_LENGTH, multiboot_header_end - multiboot_header_start
.set CHECKSUM, -(MAGIC + ARCH + HEADER_LENGTH)

/* Multiboot1 header, for QEMU's built-in -kernel loader.
 *
 * GRUB2 boots the ELF via the Multiboot2 header below. QEMU's -kernel loader
 * only understands Multiboot1, and its ELF path refuses 64-bit images
 * ("Cannot load x86-64 image, give a 32bit one"). So we set the a.out kludge
 * bit (flag 16), which tells the loader to skip ELF parsing entirely and copy
 * a flat image to load_addr — and we feed QEMU the objcopy'd flat binary.
 * Both headers describe the same entry point; both must sit within the first
 * 8KB of the image, which the .multiboot section placement guarantees. */
.set MB1_MAGIC,    0x1BADB002
/* bit 2  (0x4):     ask the loader for a linear framebuffer and tell us where
 *                   it is. Without it the info structure's framebuffer fields
 *                   are absent and the console has nothing to draw on.
 * bit 16 (0x10000): a.out kludge — the load addresses are given explicitly
 *                   rather than read from an ELF header. */
.set MB1_FLAGS,    0x00010004
.set MB1_CHECKSUM, -(MB1_MAGIC + MB1_FLAGS)

/* Both boot headers live in .multiboot, which linker.ld KEEPs at the very
 * start of the image — so neither can drift past its offset limit no matter
 * how the rest of the objects are ordered. */
.section .multiboot, "a"
.code32

/* Multiboot1 header — 4-byte aligned, within the first 8KB. */
.align 4
multiboot1_header:
    .long MB1_MAGIC
    .long MB1_FLAGS
    .long MB1_CHECKSUM
    .long multiboot1_header  # header_addr
    .long __kernel_start     # load_addr:     start of the loaded image
    .long __load_end         # load_end_addr: end of data to copy
    .long __bss_end          # bss_end_addr:  zeroed by the loader
    .long _start             # entry_addr

    /* Video mode request, present because of flags bit 2.
     * mode_type 0 is linear graphics; 1 would be EGA text. Zero for width,
     * height and depth means "no preference": the loader picks, and the
     * kernel reads back what it got rather than assuming. */
    .long 0                  # mode_type: linear framebuffer
    .long 0                  # width
    .long 0                  # height
    .long 0                  # depth

/* Multiboot2 header MUST be within the first 32KB of the image */
.align 8
multiboot_header_start:
    .long MAGIC
    .long ARCH
    .long HEADER_LENGTH
    .long CHECKSUM

    /* Framebuffer request tag (type 5, optional flag 1 so headless GRUB2 still boots) */
    .align 8
    .short 5    # type: framebuffer
    .short 1    # flags: optional
    .long 20    # size
    .long 0     # width (0 = loader chooses)
    .long 0     # height (0 = loader chooses)
    .long 0     # depth (0 = loader chooses)

    /* End tag */
    .align 8
    .short 0    # type
    .short 0    # flags
    .long 8     # size
multiboot_header_end:

.section .text
.code32
.global _start
.type _start, @function

.align 16
_start:
    /* Set up stack */
    mov $stack_top, %esp
    mov %esp, %ebp

    /* Save Multiboot2 info */
    push %ebx  # Multiboot info address
    push %eax  # Multiboot magic

    /* Check for CPUID support */
    pushfd
    pop %eax
    mov %eax, %ecx
    xor $0x00200000, %eax
    push %eax
    popfd
    pushfd
    pop %eax
    push %ecx
    popfd
    xor %ecx, %eax
    jz no_cpuid

    /* Check for long mode support */
    mov $0x80000000, %eax
    cpuid
    cmp $0x80000001, %eax
    jb no_long_mode

    mov $0x80000001, %eax
    cpuid
    test $0x20000000, %edx  # LM bit
    jz no_long_mode

    /* Set up page tables (identity map first 2GB) */
    /* CRITICAL: Zero out all page tables first */
    mov $pml4, %edi
    mov $3072, %ecx        # 3 pages * 1024 dwords = 3072
    xor %eax, %eax
    rep stosl              # Zero PML4, PDPT, and PD

    /* PML4[0] -> PDPT (with Present + Writable flags) */
    mov $pdpt, %eax
    or $0x03, %eax         # Present + Writable
    mov %eax, pml4
    movl $0, pml4 + 4      # Clear upper 32 bits

    /* PDPT[0] -> PD (with Present + Writable flags) */
    mov $pd, %eax
    or $0x03, %eax         # Present + Writable
    mov %eax, pdpt
    movl $0, pdpt + 4      # Clear upper 32 bits

    /* PD entries: identity map the first 1GB using 512 * 2MB huge pages.
     *
     * 512, not 1024. A PD page holds 512 entries; the loop wrote 1024 of
     * them, so the second half ran 4KB past the end of `pd` and into
     * stack_bottom — which is what the "page tables MUST come first"
     * comment above is working around rather than fixing.
     *
     * Those 512 extra entries were never page tables in any case: they
     * would have had to hang off PDPT[1], and nothing points PDPT[1]
     * anywhere. The mapping this installs is and always was 1GB, so
     * writing only what fits changes no mapping — it just stops writing
     * into the stack. Anything above 1GB, including a user program at
     * 0x40000000 and a device BAR, is mapped by vmm at runtime with 4KB
     * pages and the right permissions.
     */
    mov $pd, %edi
    mov $0x00000083, %eax  # Present + Writable + Huge (2MB pages)
    xor %edx, %edx         # Upper 32 bits = 0
    mov $512, %ecx         # Map 512 * 2MB = 1GB, which is one PD page

.fill_pd:
    mov %eax, (%edi)       # Write lower 32 bits
    mov %edx, 4(%edi)      # Write upper 32 bits (0)
    add $0x200000, %eax    # Next 2MB physical address (lower)
    adc $0, %edx           # Add carry to upper 32 bits
    add $8, %edi           # Next PDE (8 bytes = 64 bits)
    loop .fill_pd

    /* Load PML4 into CR3 */
    mov $pml4, %eax
    mov %eax, %cr3

    /* Flush TLB by reloading CR3 */
    mov %cr3, %eax
    mov %eax, %cr3

    /* Enable PAE */
    mov %cr4, %eax
    or $0x20, %eax  # PAE bit
    mov %eax, %cr4

    /* Enable long mode */
    mov $0xC0000080, %ecx  # EFER MSR
    rdmsr
    or $0x00000100, %eax   # LM bit
    wrmsr

    /* Enable paging and Ring-0 Write-Protect (CR0.WP, bit 16) */
    mov %cr0, %eax
    or $0x80010000, %eax   # Set PG (bit 31) and WP (bit 16)
    mov %eax, %cr0

    /* Load 64-bit GDT */
    lgdt gdt64_pointer

    /* Far jump to 64-bit code */
    ljmp $0x08, $long_mode_start

no_cpuid:
    movl $0x4F524F45, 0xb8000  # 'E'
    movl $0x4F524F52, 0xb8002  # 'R'
    movl $0x4F524F52, 0xb8004  # 'R'
    hlt
    jmp no_cpuid

no_long_mode:
    movl $0x4F4E4F45, 0xb8000  # 'E'
    movl $0x4F364F52, 0xb8002  # 'R'
    movl $0x4F344F52, 0xb8004  # 'R'
    hlt
    jmp no_long_mode

/* 64-bit code */
.code64
long_mode_start:
    /* Clear segment registers */
    mov $0x10, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %fs
    mov %ax, %gs
    mov %ax, %ss

    /* Enforce Ring-0 Write-Protect (CR0.WP, bit 16) in 64-bit mode */
    mov %cr0, %rax
    or $0x0000000000010000, %rax
    mov %rax, %cr0

    /* Restore the bootloader handoff values before zeroing .bss.
     *
     * They were pushed in 32-bit protected mode, so they occupy four bytes
     * each and share a single eight-byte slot: magic at the lower address,
     * the info pointer above it. Popping twice with 64-bit operands — which
     * is what this did — recovers magic correctly by accident and reads
     * whatever lies further down the stack as the info pointer, which is why
     * the info address arrived as bytes of the command line.
     *
     * One 64-bit pop takes both: magic in the low half, info in the high.
     */
    pop %rax
    mov %eax, %r12d        # Preserve magic across .bss zeroing
    shr $32, %rax
    mov %eax, %r13d        # Preserve info address across .bss zeroing

    /* Zero .bss ([__bss_start, pml4) and [stack_top, __bss_end)), skipping
     * our active boot page tables (already zeroed above) and active stack. */
    cld
    xor %eax, %eax
    lea __bss_start(%rip), %rdi
    lea pml4(%rip), %rcx
    cmp %rdi, %rcx
    jbe .bss_after_boot
    sub %rdi, %rcx
    mov %rcx, %rdx
    shr $3, %rcx
    rep stosq
    mov %rdx, %rcx
    and $7, %rcx
    rep stosb
.bss_after_boot:
    lea stack_top(%rip), %rdi
    lea __bss_end(%rip), %rcx
    cmp %rdi, %rcx
    jbe .bss_done
    sub %rdi, %rcx
    mov %rcx, %rdx
    shr $3, %rcx
    rep stosq
    mov %rdx, %rcx
    and $7, %rcx
    rep stosb
.bss_done:

    mov %r12d, %edi        # First argument: magic (low 32 bits)
    mov %r13d, %esi        # Second argument: info address (high 32 bits)

    /* Call kernel main */
    call kernel_main

    /* Halt if kernel returns */
.hang:
    hlt
    jmp .hang

.size _start, . - _start

/* 64-bit GDT */
.section .rodata
.align 16
gdt64:
    .quad 0                         # Null descriptor
    .quad 0x00209A0000000000        # Code segment (64-bit)
    .quad 0x0000920000000000        # Data segment
gdt64_end:

gdt64_pointer:
    .word gdt64_end - gdt64 - 1
    .quad gdt64

/* Page tables MUST come first to avoid stack corruption */
.section .bss
.align 4096
pml4:
    .skip 4096
pdpt:
    .skip 4096
pd:
    .skip 4096

/* Stack comes after page tables */
.align 16
stack_bottom:
    .skip 16384  # 16KB stack
stack_top:
