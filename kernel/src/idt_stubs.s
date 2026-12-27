/* ISR (Interrupt Service Routine) stubs for home-os */
/* Handles CPU exceptions and passes control to Zig handler */

.section .text
.code64

/* Macro for exceptions WITHOUT error code */
.macro ISR_NOERRCODE num
.global isr\num
isr\num:
    push $0              /* Push dummy error code */
    push $\num           /* Push interrupt number */
    jmp isr_common_stub
.endm

/* Macro for exceptions WITH error code */
.macro ISR_ERRCODE num
.global isr\num
isr\num:
    push $\num           /* Push interrupt number (error code already pushed by CPU) */
    jmp isr_common_stub
.endm

/* CPU Exception ISRs (0-31) */
ISR_NOERRCODE 0   /* Division By Zero */
ISR_NOERRCODE 1   /* Debug */
ISR_NOERRCODE 2   /* Non-Maskable Interrupt */
ISR_NOERRCODE 3   /* Breakpoint */
ISR_NOERRCODE 4   /* Overflow */
ISR_NOERRCODE 5   /* Bound Range Exceeded */
ISR_NOERRCODE 6   /* Invalid Opcode */
ISR_NOERRCODE 7   /* Device Not Available */
ISR_ERRCODE   8   /* Double Fault */
ISR_NOERRCODE 9   /* Coprocessor Segment Overrun */
ISR_ERRCODE   10  /* Invalid TSS */
ISR_ERRCODE   11  /* Segment Not Present */
ISR_ERRCODE   12  /* Stack-Segment Fault */
ISR_ERRCODE   13  /* General Protection Fault */
ISR_ERRCODE   14  /* Page Fault */
ISR_NOERRCODE 15  /* Reserved */
ISR_NOERRCODE 16  /* x87 Floating-Point Exception */
ISR_ERRCODE   17  /* Alignment Check */
ISR_NOERRCODE 18  /* Machine Check */
ISR_NOERRCODE 19  /* SIMD Floating-Point Exception */
ISR_NOERRCODE 20  /* Virtualization Exception */
ISR_ERRCODE   21  /* Control Protection Exception */
ISR_ERRCODE   30  /* Security Exception (#SX pushes an error code on AMD64) */
ISR_NOERRCODE 31  /* Reserved */

/* Hardware IRQ stubs.
 *
 * The PIC is remapped to vectors 32-47 (see interrupts.home), so IRQ n
 * arrives as vector 32+n. These push a dummy error code for a uniform frame
 * and route to the same common stub as the exceptions; the Home dispatcher
 * tells the two apart by vector number.
 */
.macro IRQ_STUB num
.global isr\num
isr\num:
    push $0
    push $\num
    jmp isr_common_stub
.endm

IRQ_STUB 32   /* timer     */
IRQ_STUB 33   /* keyboard  */
IRQ_STUB 34
IRQ_STUB 35
IRQ_STUB 36
IRQ_STUB 37
IRQ_STUB 38
IRQ_STUB 39
IRQ_STUB 40
IRQ_STUB 41
IRQ_STUB 42
IRQ_STUB 43
IRQ_STUB 44
IRQ_STUB 45
IRQ_STUB 46
IRQ_STUB 47

/* Every vector without a stub of its own. Leaving them absent from the IDT
 * turns a stray interrupt into a triple fault with nothing on the console;
 * routing them here makes it a message.
 */
.global isr_unhandled
isr_unhandled:
    push $0
    push $255
    jmp isr_common_stub

/* Address lookup, so the IDT can be filled by index from Home rather than by
 * 256 hand-written references. Home cannot name a linker symbol directly, so
 * this is reached through the extern function below.
 */
.section .rodata
.align 8
isr_stub_table:
    .quad isr0,  isr1,  isr2,  isr3,  isr4,  isr5,  isr6,  isr7
    .quad isr8,  isr9,  isr10, isr11, isr12, isr13, isr14, isr15
    .quad isr16, isr17, isr18, isr19, isr20, isr21
    .quad isr_unhandled, isr_unhandled, isr_unhandled, isr_unhandled
    .quad isr_unhandled, isr_unhandled, isr_unhandled, isr_unhandled
    .quad isr30, isr31
    .quad isr32, isr33, isr34, isr35, isr36, isr37, isr38, isr39
    .quad isr40, isr41, isr42, isr43, isr44, isr45, isr46, isr47
isr_stub_table_end:

.section .text

/* u64 isr_stub_addr(u64 vector) — the stub for a vector, or the catch-all. */
.global isr_stub_addr
isr_stub_addr:
    lea isr_stub_table(%rip), %rax
    cmp $48, %rdi
    jae 1f
    mov (%rax,%rdi,8), %rax
    ret
1:  lea isr_unhandled(%rip), %rax
    ret

/* Common ISR stub - saves state and calls the Home interrupt dispatcher */
isr_common_stub:
    /* Clear DF per System V ABI so ring-3 DF=1 cannot reverse kernel string ops */
    cld
    /* If interrupted from Ring 3 (saved CS & 3 != 0), swap to kernel GS base.
     * Stack at entry: 0(%rsp)=vector, 8(%rsp)=err, 16(%rsp)=RIP, 24(%rsp)=CS. */
    testq $3, 24(%rsp)
    jz .Lisr_no_swapgs_in
    swapgs
.Lisr_no_swapgs_in:
    /* Save all registers */
    push %rax
    push %rbx
    push %rcx
    push %rdx
    push %rsi
    push %rdi
    push %rbp
    push %r8
    push %r9
    push %r10
    push %r11
    push %r12
    push %r13
    push %r14
    push %r15

    /* Call Zig exception handler */
    /* Stack layout (from top):
       - Saved registers (15 * 8 bytes)
       - Interrupt number (8 bytes)
       - Error code (8 bytes)
       - RIP (8 bytes) - pushed by CPU
       - CS (8 bytes) - pushed by CPU
       - RFLAGS (8 bytes) - pushed by CPU
       - RSP (8 bytes) - pushed by CPU
       - SS (8 bytes) - pushed by CPU
    */

    /* Three arguments, all in registers. The frame also holds CS, RFLAGS,
     * RSP and SS, but passing them would put the seventh on the stack, and a
     * stack-passed argument across the assembly/Home boundary is a needless
     * place for the two calling conventions to disagree. A handler that wants
     * them can walk the frame.
     *
     * Offsets from %rsp, after 15 register pushes (120 bytes):
     *   120 vector, 128 error code, 136 RIP, 144 CS, 152 RFLAGS, 160 RSP,
     *   168 SS
     *
     * CS is the fourth, and it is here because preemption needs it: a timer
     * interrupt may switch tasks only when it interrupted ring 3. Interrupt
     * a task inside a syscall and switching away leaves kernel state half
     * changed with no lock to say so, and this kernel has no locks.
     */
    mov 120(%rsp), %rdi  /* vector */
    mov 128(%rsp), %rsi  /* error code */
    mov 136(%rsp), %rdx  /* RIP */
    mov 144(%rsp), %rcx  /* CS — which ring was interrupted */

    /* Align to 16 bytes for the System V ABI, keeping the old %rsp to
     * restore from — `and` cannot be undone. */
    mov %rsp, %rbp
    and $-16, %rsp

    call interrupt_dispatch

    mov %rbp, %rsp

    /* Restore all registers */
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %r11
    pop %r10
    pop %r9
    pop %r8
    pop %rbp
    pop %rdi
    pop %rsi
    pop %rdx
    pop %rcx
    pop %rbx
    pop %rax

    /* If returning to Ring 3 (saved CS & 3 != 0), swap back to user GS base
     * before iretq. Stack still has vector at 0(%rsp), err at 8(%rsp),
     * RIP at 16(%rsp), CS at 24(%rsp). */
    testq $3, 24(%rsp)
    jz .Lisr_no_swapgs_out
    swapgs
.Lisr_no_swapgs_out:

    /* Remove error code and interrupt number from stack */
    add $16, %rsp

    /* Return from interrupt */
    iretq

/* ---------------------------------------------------------------------------
 * System call entry — int $0x80
 *
 * A separate stub from the interrupt path: the interrupt path saves fifteen
 * registers so a handler can inspect the interrupted state, which a syscall
 * does not need, and it has no way to put a return value back in %rax.
 *
 * Arguments arrive as they do on Linux: %rax the call number, then %rdi,
 * %rsi, %rdx. The handler is called with them shifted along, and its return
 * value goes back to the caller in %rax.
 * ------------------------------------------------------------------------ */
/* u64 syscall_entry_addr(void) — the address of the entry below, so the IDT
 * can be built from Home. */
.set KERNEL_CONTEXT_MAX, 8
/* Offsets inside PerCPUSyscall (arch/x86_64/syscall_fast.home) and boot_percpu_gs */
.set PERCPU_SAVED_DEPTH, 32
.set PERCPU_SAVED_RSP,   40

/* Ensure Ring-0 IA32_GS_BASE points to this CPU's kernel per-CPU storage.
 * Because every Ring-3 <-> Ring-0 transition unconditionally executes swapgs
 * (checked via saved CS & 3), IA32_GS_BASE in Ring 0 is always kernel-owned;
 * IA32_KERNEL_GS_BASE holds user GS while in Ring 0 and must NEVER be loaded
 * into IA32_GS_BASE here. On early boot before setup_cpu_gs_base runs,
 * IA32_GS_BASE is 0 and we initialize it to boot_percpu_gs (and user GS to 0).
 * Clobbers %rax, %rcx, %rdx only. */
.Lensure_kernel_gs:
    movl $0xC0000101, %ecx      /* IA32_GS_BASE */
    rdmsr
    orl %edx, %eax
    jnz .Lgs_base_ready
    lea boot_percpu_gs(%rip), %rax
    movq %rax, %rdx
    shrq $32, %rdx
    movl $0xC0000101, %ecx      /* IA32_GS_BASE = &boot_percpu_gs */
    wrmsr
    xorl %eax, %eax
    xorl %edx, %edx
    movl $0xC0000102, %ecx      /* IA32_KERNEL_GS_BASE = 0 (user GS) */
    wrmsr
.Lgs_base_ready:
    ret

.global syscall_entry_addr
syscall_entry_addr:
    lea syscall_entry(%rip), %rax
    ret

.global syscall_entry
syscall_entry:
    /* Clear DF per System V ABI so ring-3 DF=1 cannot reverse kernel string ops */
    cld
    /* If invoked from Ring 3 (saved CS & 3 != 0 at 8(%rsp)), swap to kernel GS */
    testq $3, 8(%rsp)
    jz .Lsyscall_no_swapgs_in
    swapgs
.Lsyscall_no_swapgs_in:
    /* Save all SysV callee-saved registers so fork() captures the complete
     * user register file and child tasks resume with intact rbx/r12-r15. */
    push %r15
    push %r14
    push %r13
    push %r12
    push %rbx
    push %rbp

    /* Save caller-saved registers that userspace expects to survive int $0x80.
     * %rax is pushed last so frame+0 holds the return value slot. */
    push %rcx
    push %r11
    push %rdi
    push %rsi
    push %rdx
    push %r8
    push %r9
    push %r10

    /* syscall_entry_dispatch(nr, a1, a2, a3, frame)
     *
     * Frame layout (20 qwords = 160 bytes, 16-byte aligned):
     *   frame+0   rax     frame+40  rsi     frame+80  rbx     frame+120 rip
     *   frame+8   r10     frame+48  rdi     frame+88  r12     frame+128 cs
     *   frame+16  r9      frame+56  r11     frame+96  r13     frame+136 rflags
     *   frame+24  r8      frame+64  rcx     frame+104 r14     frame+144 rsp
     *   frame+32  rdx     frame+72  rbp     frame+112 r15     frame+152 ss
     */
    push %rax
    mov %rsp, %r9       /* frame -> 5th argument, before %rax is reused */

    mov %rdx, %rcx      /* a3 -> 4th argument */
    mov %rsi, %rdx      /* a2 -> 3rd */
    mov %rdi, %rsi      /* a1 -> 2nd */
    mov %rax, %rdi      /* nr -> 1st */
    mov %r9, %r8        /* frame -> 5th */

    mov %rsp, %rbp
    and $-16, %rsp
    call syscall_entry_dispatch
    mov %rbp, %rsp

    add $8, %rsp        /* drop the saved rax slot (return value is in %rax) */

    pop %r10
    pop %r9
    pop %r8
    pop %rdx
    pop %rsi
    pop %rdi
    pop %r11
    pop %rcx
    pop %rbp
    pop %rbx
    pop %r12
    pop %r13
    pop %r14
    pop %r15
    /* Swap back to user GS base before returning to Ring 3 */
    testq $3, 8(%rsp)
    jz .Lsyscall_no_swapgs_out
    swapgs
.Lsyscall_no_swapgs_out:
    iretq

/* ---------------------------------------------------------------------------
 * enter_usermode(rip, rsp) — drop to ring 3 and never come back.
 *
 * There is no instruction that lowers privilege directly; the way down is to
 * build the frame an interrupt from ring 3 would have pushed and execute the
 * return. RFLAGS is set to 0x202 — reserved bit 1, plus IF, so the timer
 * keeps running once userspace is live.
 * ------------------------------------------------------------------------ */
/* enter_usermode(rip, rsp, argc, argv) — rdi, rsi, rdx, rcx.
 *
 * argc and argv reach the program in %rdi and %rsi, which is home-os's
 * process ABI. SysV puts them on the stack above the initial %rsp; this does
 * not, because every program here is compiled by the Home compiler and a
 * function's first two parameters already arrive in those registers — so
 * `_start(argc, argv)` is an ordinary function rather than something that has
 * to read its own stack before its prologue has run. A binary built by
 * another toolchain would need the stack form; nothing builds one today, and
 * that is the trade being made rather than an oversight.
 */
.global enter_usermode
enter_usermode:
    /* Save the kernel context so exit() can come back to it. Without this a
     * program that exits has nowhere to return: iretq is one-way, and the
     * kernel stack it left behind is the only way to resume the caller. */
    push %rbx
    push %rbp
    push %r12
    push %r13
    push %r14
    push %r15
    pushfq
    cli
    /* Out of the argument registers first, before anything below uses one as
     * scratch. The context save that follows needs %rax and %rcx, and %rcx is
     * carrying argv: saving the context before this move handed every program
     * an argv pointing at saved_kernel_rsp, and the first program to read its
     * arguments took a page fault on a kernel address. */
    mov %rdi, %r8           /* rip  */
    mov %rsi, %r9           /* rsp  */
    mov %rdx, %r10          /* argc */
    mov %rcx, %r11          /* argv */

    /* Save the kernel context in per-CPU %gs storage so concurrent SMP cores
     * never race on a single global stack/depth pair. */
    call .Lensure_kernel_gs
    mov %gs:PERCPU_SAVED_DEPTH, %rax
    cmp $KERNEL_CONTEXT_MAX, %rax
    jge enter_usermode_too_deep
    mov %rsp, %gs:PERCPU_SAVED_RSP(,%rax,8)
    inc %rax
    mov %rax, %gs:PERCPU_SAVED_DEPTH

    mov $0x23, %ax          /* user data selector, RPL 3 */
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %fs
    /* Do NOT execute `mov %ax, %gs` — that zeroes IA32_GS_BASE instead of
     * preserving kernel GS in IA32_KERNEL_GS_BASE via swapgs. */

    push $0x23              /* ss */
    push %r9                /* rsp */
    push $0x202             /* rflags */
    push $0x1b              /* cs: user code selector, RPL 3 */
    push %r8                /* rip */

    mov %r10, %rdi          /* argc */
    mov %r11, %rsi          /* argv */

    /* Everything else is zeroed rather than left holding whatever the kernel
     * had in it. A register carried across the privilege drop is a kernel
     * value readable at ring 3, and the program has no use for any of them. */
    xor %rax, %rax
    xor %rbx, %rbx
    xor %rcx, %rcx
    xor %rdx, %rdx
    xor %rbp, %rbp
    xor %r8, %r8
    xor %r9, %r9
    xor %r10, %r10
    xor %r11, %r11
    xor %r12, %r12
    xor %r13, %r13
    xor %r14, %r14
    xor %r15, %r15
    /* Swap kernel GS into IA32_KERNEL_GS_BASE and load user GS before iretq */
    swapgs
    iretq

/* process_switch(save_slot, next_rsp, next_cr3) — swap kernel stacks.
 *
 * This is assembly because it cannot be anything else. A switch written as an
 * ordinary function is undone by its own epilogue: the return address and
 * locals live on the stack it is trying to leave, so restoring a frame pointer
 * puts it straight back. core/process.home's context_switch does exactly that
 * and is registered as S15.
 *
 *   rdi  where to store the outgoing task's kernel rsp
 *   rsi  the incoming task's kernel rsp
 *   rdx  the incoming task's CR3, or 0 to leave the address space alone
 *
 * The callee-saved registers are pushed before the save and popped after the
 * load, so each task's are its own. Everything else belongs to the caller of
 * whichever `yield` is being resumed, and is already on that task's stack.
 *
 * The address space changes while still on the outgoing stack. That is safe
 * only because every address space maps the kernel identically — which is the
 * property vmm_create_user_space is built to guarantee and the address-space
 * self-test checks.
 */
.global process_switch
process_switch:
    push %rbx
    push %rbp
    push %r12
    push %r13
    push %r14
    push %r15

    mov %rsp, (%rdi)

    test %rdx, %rdx
    jz .Lswitch_same_space
    mov %rdx, %cr3
.Lswitch_same_space:

    mov %rsi, %rsp

    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %rbp
    pop %rbx
    ret

/* process_first_run — where a task that has never run begins.
 *
 * A new task's kernel stack is primed so process_switch's `ret` lands here.
 * There is no syscall to return through, so this builds the return into user
 * mode out of the task's saved frame instead.
 *
 * The frame arrives in %rbx. process_switch pops the callee-saved registers
 * before its `ret`, so priming the %rbx slot of a new task's stack hands this
 * code the pointer without a call — a `ret` carries no arguments, and calling
 * back into Home for it would need the callee to keep an unmangled symbol,
 * which is a contract between two files that has to be remembered in both.
 */
.global process_first_run
process_first_run:
    mov %rbx, %rsp
    mov $0x23, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %fs
    /* Pop the full 15-register user frame (including rbx, r12-r15). For a
     * forked child these hold the parent's callee-saved registers; for a fresh
     * spawn_background frame usermode.home zeroes them beforehand. */
    pop %rax
    pop %r10
    pop %r9
    pop %r8
    pop %rdx
    pop %rsi
    pop %rdi
    pop %r11
    pop %rcx
    pop %rbp
    pop %rbx
    pop %r12
    pop %r13
    pop %r14
    pop %r15
    swapgs
    iretq

/* enter_usermode_resume(frame, cr3) — continue a user context that was saved
 * at a syscall, in the address space `cr3` names.
 *
 * `frame` points at the register block syscall_entry pushed, with the iretq
 * frame above it — the same shape, so a context saved at fork can be resumed
 * here without a second layout to keep in step.
 *
 * The saved %rax is whatever the caller put there: fork stores 0, so the
 * child returns 0 from the call its parent returned a pid from.
 */
.global enter_usermode_resume
enter_usermode_resume:
    push %rbx
    push %rbp
    push %r12
    push %r13
    push %r14
    push %r15
    pushfq
    cli

    call .Lensure_kernel_gs
    mov %gs:PERCPU_SAVED_DEPTH, %rax
    cmp $KERNEL_CONTEXT_MAX, %rax
    jge enter_usermode_too_deep
    mov %rsp, %gs:PERCPU_SAVED_RSP(,%rax,8)
    inc %rax
    mov %rax, %gs:PERCPU_SAVED_DEPTH

    /* The address space first: everything below reads the frame, which the
     * kernel half of every space maps identically. */
    test %rsi, %rsi
    jz .Lresume_no_cr3
    mov %rsi, %cr3
.Lresume_no_cr3:

    mov %rdi, %rsp          /* the saved block becomes the stack to pop from */

    mov $0x23, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %fs

    /* The frame's lowest slot is the %rax pushed last by syscall_entry, so
     * that comes off first. The order below is the push order reversed, and
     * restores all 15 user registers including callee-saved rbx and r12-r15.
     *
     *   frame+0    rax        <- the value the resumed call returns
     *   frame+8    r10
     *   frame+16   r9
     *   frame+24   r8
     *   frame+32   rdx
     *   frame+40   rsi
     *   frame+48   rdi
     *   frame+56   r11
     *   frame+64   rcx
     *   frame+72   rbp
     *   frame+80   rbx
     *   frame+88   r12
     *   frame+96   r13
     *   frame+104  r14
     *   frame+112  r15
     *   frame+120  the iretq frame: rip, cs, rflags, rsp, ss
     */
    pop %rax                /* the value the call returns */
    pop %r10
    pop %r9
    pop %r8
    pop %rdx
    pop %rsi
    pop %rdi
    pop %r11
    pop %rcx
    pop %rbp
    pop %rbx
    pop %r12
    pop %r13
    pop %r14
    pop %r15
    swapgs
    iretq

enter_usermode_too_deep:
    /* Nested too far. Halting is the honest answer: the alternative is to
     * overwrite a saved context and return somewhere that no longer exists. */
    cli
    hlt
    jmp enter_usermode_too_deep

return_to_kernel_underflow:
    cli
    hlt
    jmp return_to_kernel_underflow

/* return_to_kernel() — resume enter_usermode's caller.
 *
 * Called from the exit syscall. Restores the stack enter_usermode saved and
 * returns through it, so run_user_program returns normally and the shell that
 * invoked it carries on.
 */
.global return_to_kernel
return_to_kernel:
    /* Keep interrupts masked while updating per-CPU saved_depth and switching %rsp */
    cli
    call .Lensure_kernel_gs
    mov %gs:PERCPU_SAVED_DEPTH, %rax
    test %rax, %rax
    jz return_to_kernel_underflow
    dec %rax
    mov %rax, %gs:PERCPU_SAVED_DEPTH
    mov %gs:PERCPU_SAVED_RSP(,%rax,8), %rsp
    /* Restore caller RFLAGS (including original IF) and callee-saved regs */
    popfq
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %rbp
    pop %rbx
    ret

.section .bss
.align 64
/* Fallback per-CPU GS block used before syscall_fast_init arms per_cpu_syscall[].
 * Layout matches PerCPUSyscall:
 *   0..31:   kernel_stack, user_stack, scratch, current_frame
 *   32:      saved_depth (u64)
 *   40..103: saved_kernel_rsp[8] (8 * u64)
 */
boot_percpu_gs:
    .space 128

.section .text
