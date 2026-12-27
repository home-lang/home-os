/* S3 suspend and resume.
 *
 * Two pieces of code that cannot be written in Home, for the same reason the
 * boot path cannot: the machine comes back from S3 in *real mode*, sixteen
 * bits wide with paging off and no long-mode GDT, and has to climb back to
 * where it was. Nothing above the instruction level exists at that point.
 *
 * The firmware resumes by jumping to the physical address in the FACS waking
 * vector, so the trampoline has to live below 1 MB and be position-dependent
 * at the address it was copied to. It is assembled as if at S3_TRAMPOLINE
 * and every internal reference is written as an absolute address computed
 * from that base — which is why the base is a constant here and in the Home
 * side, rather than something chosen at run time.
 *
 * The save area is a separate fixed page so that both this file and the
 * kernel can address it without either needing the other's layout.
 */

.set S3_TRAMPOLINE, 0x8000
.set S3_SAVE,       0xA000

/* Save-area layout, shared with drivers/acpi.home. */
.set SAVE_CR3,  S3_SAVE + 0
.set SAVE_RSP,  S3_SAVE + 8
.set SAVE_RIP,  S3_SAVE + 16
.set SAVE_RBX,  S3_SAVE + 24
.set SAVE_RBP,  S3_SAVE + 32
.set SAVE_R12,  S3_SAVE + 40
.set SAVE_R13,  S3_SAVE + 48
.set SAVE_R14,  S3_SAVE + 56
.set SAVE_R15,  S3_SAVE + 64
.set SAVE_GDTR, S3_SAVE + 72
.set SAVE_IDTR, S3_SAVE + 88
.set SAVE_CR4,  S3_SAVE + 104
.set SAVE_EFER, S3_SAVE + 112
.set SAVE_TR,   S3_SAVE + 120
.set SAVE_STAR, S3_SAVE + 128
.set SAVE_LSTAR, S3_SAVE + 136
.set SAVE_CSTAR, S3_SAVE + 144
.set SAVE_SFMASK, S3_SAVE + 152
.set SAVE_FS_BASE, S3_SAVE + 160
.set SAVE_GS_BASE, S3_SAVE + 168
.set SAVE_KERNEL_GS_BASE, S3_SAVE + 176
.set SAVE_CR0, S3_SAVE + 184
.set SAVE_BOOT_CR3, S3_SAVE + 192
.set SAVE_RFLAGS, S3_SAVE + 200
.set SAVE_PAT, S3_SAVE + 208
.set SAVE_APIC_BASE, S3_SAVE + 216
.set SAVE_MXCSR, S3_SAVE + 224
.set SAVE_CS, S3_SAVE + 232
.set SAVE_DS, S3_SAVE + 240
.set SAVE_SS, S3_SAVE + 248

.section .text
.code64

/* asm_s3_suspend(pm1a_port, pm1a_value, pm1b_port, pm1b_value)
 *
 * Saves everything the resume path needs, writes the sleep registers, and
 * does not return until the machine has come back — at which point it returns
 * 1. If the write does not suspend the machine, the bounded wait below
 * expires and it returns 0 rather than spinning forever: a firmware that
 * ignores the write is a real outcome, and hanging is not a report.
 *
 * Only the callee-saved registers are preserved, because that is the contract
 * a call already has: everything else was the caller's to lose across
 * asm_s3_suspend() whether or not the machine slept in the middle.
 */
.global asm_s3_suspend
asm_s3_suspend:
    pushq %rbp
    movq %rsp, %rbp
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15

    /* Capture argument registers BEFORE any scratch uses %ecx/%edx below. */
    movq %rdi, %r10          /* pm1a port  */
    movq %rsi, %r11          /* pm1a value */
    movq %rdx, %r8           /* pm1b port  */
    movq %rcx, %r9           /* pm1b value */

    /* Save caller RFLAGS and mask interrupts before capturing state and writing PM1. */
    pushfq
    popq %rax
    movq %rax, SAVE_RFLAGS
    cli

    /* The state the trampoline restores. */
    movq %cr0, %rax
    movq %rax, SAVE_CR0
    movq %cr3, %rax
    movq %rax, SAVE_CR3
    /* 32-bit protected mode can only load a 32-bit CR3 on resume. If the
     * active PML4 lives at or above 4 GiB and no low-4 GiB bootstrap PML4
     * was registered in SAVE_BOOT_CR3, refuse to suspend rather than triple-
     * faulting on resume. */
    movl SAVE_CR3 + 4, %ecx
    testl %ecx, %ecx
    jz .Ls3_cr3_low_ok
    movq SAVE_BOOT_CR3, %rcx
    testq %rcx, %rcx
    jz .Ls3_cr3_too_high
    movl SAVE_BOOT_CR3 + 4, %edx
    testl %edx, %edx
    jnz .Ls3_cr3_too_high
.Ls3_cr3_low_ok:
    movq %cr4, %rax
    movq %rax, SAVE_CR4
    movq %rsp, SAVE_RSP
    movq %rbx, SAVE_RBX
    movq %rbp, SAVE_RBP
    movq %r12, SAVE_R12
    movq %r13, SAVE_R13
    movq %r14, SAVE_R14
    movq %r15, SAVE_R15
    sgdt SAVE_GDTR
    sidt SAVE_IDTR
    xorl %eax, %eax
    strw %ax
    movq %rax, SAVE_TR
    xorl %eax, %eax
    movw %cs, %ax
    movq %rax, SAVE_CS
    xorl %eax, %eax
    movw %ds, %ax
    movq %rax, SAVE_DS
    xorl %eax, %eax
    movw %ss, %ax
    movq %rax, SAVE_SS
    stmxcsr SAVE_MXCSR

    /* Save IA32_PAT and IA32_APIC_BASE MSRs */
    movl $0x00000277, %ecx   /* IA32_PAT */
    rdmsr
    movl %eax, SAVE_PAT
    movl %edx, SAVE_PAT + 4

    movl $0x0000001B, %ecx   /* IA32_APIC_BASE */
    rdmsr
    movl %eax, SAVE_APIC_BASE
    movl %edx, SAVE_APIC_BASE + 4

    /* Save EFER (including NXE/SCE) and SYSCALL/GS MSRs. */
    movl $0xC0000080, %ecx   /* IA32_EFER */
    rdmsr
    movl %eax, SAVE_EFER
    movl %edx, SAVE_EFER + 4

    movl $0xC0000081, %ecx   /* IA32_STAR */
    rdmsr
    movl %eax, SAVE_STAR
    movl %edx, SAVE_STAR + 4

    movl $0xC0000082, %ecx   /* IA32_LSTAR */
    rdmsr
    movl %eax, SAVE_LSTAR
    movl %edx, SAVE_LSTAR + 4

    movl $0xC0000083, %ecx   /* IA32_CSTAR */
    rdmsr
    movl %eax, SAVE_CSTAR
    movl %edx, SAVE_CSTAR + 4

    movl $0xC0000084, %ecx   /* IA32_FMASK */
    rdmsr
    movl %eax, SAVE_SFMASK
    movl %edx, SAVE_SFMASK + 4

    movl $0xC0000100, %ecx   /* IA32_FS_BASE */
    rdmsr
    movl %eax, SAVE_FS_BASE
    movl %edx, SAVE_FS_BASE + 4

    movl $0xC0000101, %ecx   /* IA32_GS_BASE */
    rdmsr
    movl %eax, SAVE_GS_BASE
    movl %edx, SAVE_GS_BASE + 4

    movl $0xC0000102, %ecx   /* IA32_KERNEL_GS_BASE */
    rdmsr
    movl %eax, SAVE_KERNEL_GS_BASE
    movl %edx, SAVE_KERNEL_GS_BASE + 4

    leaq .Ls3_resumed(%rip), %rax
    movq %rax, SAVE_RIP

    /* Write PM1a_CNT, and PM1b_CNT when there is one. */
    movq %r10, %rdx
    movq %r11, %rax
    outw %ax, %dx

    testq %r8, %r8
    jz .Ls3_wait
    movq %r8, %rdx
    movq %r9, %rax
    outw %ax, %dx

.Ls3_wait:
    /* The transition is not instantaneous. Use a bounded pause loop rather
     * than hlt so a firmware that ignores PM1a with IF=0 cannot hang forever. */
    movq $0x2000000, %rcx
.Ls3_spin:
    pause
    decq %rcx
    jnz .Ls3_spin

    /* Never suspended — restore caller RFLAGS (including IF) before returning 0. */
.Ls3_cr3_too_high:
    movq SAVE_RFLAGS, %rcx
    pushq %rcx
    popfq
    xorq %rax, %rax
    jmp .Ls3_return

.Ls3_resumed:
    /* Reached from the trampoline, in 64-bit mode with rsp, CR4, and CR3
     * restored. Keep CR0.WP clear until after clearing the TSS busy bit in the
     * GDT so a read-only GDT page never faults (#PF), then restore full CR0. */
    movq SAVE_RBX, %rbx
    movq SAVE_RBP, %rbp
    movq SAVE_R12, %r12
    movq SAVE_R13, %r13
    movq SAVE_R14, %r14
    movq SAVE_R15, %r15
    lgdt SAVE_GDTR
    lidt SAVE_IDTR

    /* Reload CS via far return and reload DS/ES/FS/GS/SS from the restored GDT
     * before restoring FS_BASE/GS_BASE MSRs (mov to %fs/%gs clears base). */
    movq SAVE_CS, %rax
    pushq %rax
    leaq .Ls3_cs_reloaded(%rip), %rax
    pushq %rax
    lretq
.Ls3_cs_reloaded:
    movq SAVE_DS, %rax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %fs
    movw %ax, %gs
    movq SAVE_SS, %rax
    movw %ax, %ss

    /* Reload Task Register (TSS) after clearing the busy bit (bit 1 of type)
     * in the GDT TSS descriptor; ltr faults (#GP) if busy bit is still set. */
    movq SAVE_TR, %rcx
    andq $0xFFF8, %rcx
    testq %rcx, %rcx
    jz .Ls3_skip_tr
    movq SAVE_GDTR + 2, %rax
    addq %rcx, %rax
    andb $0xFD, 5(%rax)
    ltr %cx
.Ls3_skip_tr:

    /* Restore CR0 (including CR0.WP and FPU/SSE MP/NE/EM bits) after TSS reload. */
    movq SAVE_CR0, %rax
    movq %rax, %cr0

    /* Restore IA32_PAT, IA32_APIC_BASE, and MXCSR. */
    movl $0x00000277, %ecx   /* IA32_PAT */
    movl SAVE_PAT, %eax
    movl SAVE_PAT + 4, %edx
    wrmsr

    movl $0x0000001B, %ecx   /* IA32_APIC_BASE */
    movl SAVE_APIC_BASE, %eax
    movl SAVE_APIC_BASE + 4, %edx
    wrmsr

    ldmxcsr SAVE_MXCSR

    /* Restore SYSCALL and FS/GS base MSRs. */
    movl $0xC0000081, %ecx
    movl SAVE_STAR, %eax
    movl SAVE_STAR + 4, %edx
    wrmsr

    movl $0xC0000082, %ecx
    movl SAVE_LSTAR, %eax
    movl SAVE_LSTAR + 4, %edx
    wrmsr

    movl $0xC0000083, %ecx
    movl SAVE_CSTAR, %eax
    movl SAVE_CSTAR + 4, %edx
    wrmsr

    movl $0xC0000084, %ecx
    movl SAVE_SFMASK, %eax
    movl SAVE_SFMASK + 4, %edx
    wrmsr

    movl $0xC0000100, %ecx
    movl SAVE_FS_BASE, %eax
    movl SAVE_FS_BASE + 4, %edx
    wrmsr

    movl $0xC0000101, %ecx
    movl SAVE_GS_BASE, %eax
    movl SAVE_GS_BASE + 4, %edx
    wrmsr

    movl $0xC0000102, %ecx
    movl SAVE_KERNEL_GS_BASE, %eax
    movl SAVE_KERNEL_GS_BASE + 4, %edx
    wrmsr

    movq SAVE_RFLAGS, %rax
    pushq %rax
    popfq

    movq $1, %rax

.Ls3_return:
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
    popq %rbp
    ret

/* The blob the kernel copies to S3_TRAMPOLINE. Assembled as 16-bit code that
 * climbs back to 64-bit: real mode, then protected, then long. */
.global s3_trampoline_start
.global s3_trampoline_end

.code16
s3_trampoline_start:
    cli
    cld
    xorw %ax, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss

    lgdtl S3_TRAMPOLINE + (.Lgdt32_ptr - s3_trampoline_start)

    movl %cr0, %eax
    orl $1, %eax
    movl %eax, %cr0

    ljmpl $0x08, $(S3_TRAMPOLINE + (.Lprot32 - s3_trampoline_start))

.code32
.Lprot32:
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %fs
    movw %ax, %gs
    movw %ax, %ss

    /* PAE, which long mode requires. */
    movl %cr4, %eax
    orl $0x20, %eax
    movl %eax, %cr4

    /* Load a <4 GiB page table for the 32-bit->64-bit paging transition.
     * If SAVE_CR3 >= 4 GiB, use the low-4 GiB bootstrap PML4 in SAVE_BOOT_CR3
     * and switch to the full 64-bit SAVE_CR3 immediately after entering long mode. */
    movl SAVE_CR3 + 4, %edx
    testl %edx, %edx
    jz .Lprot32_use_save_cr3
    movl SAVE_BOOT_CR3, %eax
    jmp .Lprot32_load_cr3
.Lprot32_use_save_cr3:
    movl SAVE_CR3, %eax
.Lprot32_load_cr3:
    /* Clear PCID bits [11:0] before CR4.PCIDE is enabled in .Llong64 (#GP otherwise). */
    andl $0xFFFFF000, %eax
    movl %eax, %cr3

    /* Restore full saved EFER (including NXE=0x800 and SCE=0x1, plus LME=0x100)
     * BEFORE enabling CR0.PG so NX-marked PTEs do not trigger reserved-bit #PF. */
    movl $0xC0000080, %ecx
    movl SAVE_EFER, %eax
    orl $0x100, %eax
    movl SAVE_EFER + 4, %edx
    wrmsr

    /* Paging on: this is the instruction that enters long mode. */
    movl %cr0, %eax
    orl $0x80000000, %eax
    movl %eax, %cr0

    lgdt S3_TRAMPOLINE + (.Lgdt64_ptr - s3_trampoline_start)
    ljmpl $0x08, $(S3_TRAMPOLINE + (.Llong64 - s3_trampoline_start))

.code64
.Llong64:
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %fs
    movw %ax, %gs
    movw %ax, %ss

    /* Restore CR4 BEFORE loading full 64-bit CR3 so CR4.PCIDE is active if
     * SAVE_CR3 carries a non-zero PCID, preventing a #GP fault. */
    movq SAVE_CR4, %rax
    movq %rax, %cr4

    /* Reload the full 64-bit CR3 (handles PML4 >= 4 GiB and full PCID bits). */
    movq SAVE_CR3, %rax
    movq %rax, %cr3

    movq SAVE_RSP, %rsp
    movq SAVE_RIP, %rax
    jmp *%rax

/* Two GDTs, because the climb passes through both widths. They live inside
 * the blob so they are addressable from the low copy. */
.align 8
.Lgdt32:
    .quad 0x0000000000000000
    .quad 0x00CF9A000000FFFF        /* 32-bit code */
    .quad 0x00CF92000000FFFF        /* 32-bit data */
.Lgdt32_ptr:
    .word 23
    .long S3_TRAMPOLINE + (.Lgdt32 - s3_trampoline_start)

.align 8
.Lgdt64:
    .quad 0x0000000000000000
    .quad 0x00AF9A000000FFFF        /* 64-bit code */
    .quad 0x00CF92000000FFFF        /* data */
.Lgdt64_ptr:
    .word 23
    .long S3_TRAMPOLINE + (.Lgdt64 - s3_trampoline_start)

s3_trampoline_end:
