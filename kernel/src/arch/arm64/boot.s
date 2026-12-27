/* HomeOS ARM64 boot code.
 *
 * The only assembly in the ARM64 path, and the only place CLAUDE.md permits
 * it: the CPU arrives here with no stack, no zeroed BSS and possibly at the
 * wrong exception level, none of which a Home function can be entered
 * without.
 *
 * Entry contract, identical on QEMU's `virt` machine and on a Raspberry Pi 5:
 *   x0  = physical address of the device tree blob
 *   x1-x3 = reserved, zero
 *   EL  = EL2 on a Pi 5 and on `virt` with virtualization=on, otherwise EL1
 *   MMU off, caches off, one core running (the Pi's other three are parked by
 *   its firmware in a spin loop, and `virt` starts only core 0 unless told
 *   otherwise)
 *
 * Everything after `bl kernel_main` is Home.
 *
 * home-lang/home-os#57
 */

.section .text.boot
.global _start

_start:
    /* Park every core but the first. On the Pi 5 (BCM2712 Cortex-A76),
       MPIDR_EL1.MT (bit 24) is 1 so Aff0 is 0 on all 4 cores and the core
       index lives in Aff1 (bits [15:8]); check MT before extracting CPU ID. */
    mrs     x4, mpidr_el1
    tst     x4, #(1 << 24)
    b.eq    1f
    ubfx    x4, x4, #8, #8
    b       2f
1:
    and     x4, x4, #0xff
2:
    cbnz    x4, park_secondary

    /* Mask every interrupt: there are no vectors installed yet, so anything
       arriving now would go to whatever address VBAR_EL1 happens to hold. */
    msr     daifset, #0xf

    /* Drop from EL3 -> EL2 -> EL1 (or EL2 -> EL1). The kernel runs at EL1;
       staying at EL3 or EL2 would address the wrong banked system registers. */
    mrs     x4, CurrentEL
    lsr     x4, x4, #2
    and     x4, x4, #3
    cmp     x4, #3
    b.ne    check_el2

    /* EL3 -> EL2: Non-secure AArch64 EL2, un-trap FP/SIMD at EL3 */
    mov     x4, #((1 << 10) | (1 << 0))   /* SCR_EL3.RW | SCR_EL3.NS */
    msr     scr_el3, x4
    msr     cptr_el3, xzr
    mov     x4, #0x3c9                    /* EL2h, DAIF masked */
    msr     spsr_el3, x4
    adr     x4, at_el2
    msr     elr_el3, x4
    eret

check_el2:
    cmp     x4, #2
    b.ne    at_el1

at_el2:
    /* Un-trap FP/SIMD at EL2 and set EL1 to AArch64 */
    msr     cptr_el2, xzr
    mov     x4, #(1 << 31)
    msr     hcr_el2, x4

    /* Allow EL1 access to physical counter and physical timer, and clear
       virtual counter offset so EL1 timer reads do not trap to EL2. */
    mrs     x4, cnthctl_el2
    orr     x4, x4, #3
    msr     cnthctl_el2, x4
    msr     cntvoff_el2, xzr

    /* A sane EL1 system control register: MMU off, caches off, alignment
       checking off, little-endian. Bits 11, 20, 22, 23, 28 and 29 are RES1 on
       ARMv8, and leaving them clear is architecturally unpredictable. */
    mov     x4, #0x0800
    movk    x4, #0x30d0, lsl #16
    msr     sctlr_el1, x4

    /* Return to EL1h — EL1 with its own stack pointer, which is what a kernel
       wants — with all interrupts still masked. */
    mov     x4, #0x3c5
    msr     spsr_el2, x4
    adr     x4, at_el1
    msr     elr_el2, x4
    eret

at_el1:
    /* Enable FP/ASIMD instructions at EL1 (CPACR_EL1.FPEN = 0b11) so compiler-
       emitted SIMD/FP instructions do not trap. */
    mov     x4, #(3 << 20)
    msr     cpacr_el1, x4
    isb
    /* One stack, growing down from the symbol the linker script places after
       the image. It is 16-byte aligned there, which the architecture requires
       of sp at every instruction, not merely at call boundaries. */
    adrp    x4, __stack_top
    add     x4, x4, :lo12:__stack_top
    mov     sp, x4

    /* Zero the BSS safely: 8-byte stores while >= 8 bytes remain, then
       byte-by-byte tail so an unaligned __bss_end never overwrites past BSS. */
    adrp    x4, __bss_start
    add     x4, x4, :lo12:__bss_start
    adrp    x5, __bss_end
    add     x5, x5, :lo12:__bss_end
zero_bss:
    sub     x6, x5, x4
    cmp     x6, #8
    b.lo    zero_bss_bytes
    str     xzr, [x4], #8
    b       zero_bss
zero_bss_bytes:
    cmp     x4, x5
    b.hs    bss_done
    strb    wzr, [x4], #1
    b       zero_bss_bytes
bss_done:

    /* x0 still holds the bootloader's DTB address. Publish it after clearing
       BSS and pass it as the first argument to the kernel. */
    adrp    x4, dtb_address
    add     x4, x4, :lo12:dtb_address
    str     x0, [x4]

    /* Optional second kernel argument. Read the generic counter frequency
       at EL1 before entering Home. Single-argument entries ignore x1. */
    mrs     x1, cntfrq_el0
    bl      kernel_main

    /* kernel_main is declared to loop forever. If it ever returns, halting is
       the only honest thing left to do — falling through would execute
       whatever bytes follow. */
halt_forever:
    wfe
    b       halt_forever

park_secondary:
    wfe
    b       park_secondary

/* Secondary CPU assembly trampoline for ARM64 SMP bring-up.
 * Firmware releases secondary cores with SP == 0 and possibly at EL2;
 * this sets up EL1, FPEN, and a dedicated 16 KB per-CPU stack before
 * branching into Home's arm64_secondary_entry(). */
.global arm64_secondary_trampoline
arm64_secondary_trampoline:
    msr     daifset, #0xf

    mrs     x4, CurrentEL
    lsr     x4, x4, #2
    and     x4, x4, #3
    cmp     x4, #3
    b.ne    secondary_check_el2

    /* EL3 -> EL2 drop on secondary core */
    mov     x4, #((1 << 10) | (1 << 0))
    msr     scr_el3, x4
    msr     cptr_el3, xzr
    mov     x4, #0x3c9
    msr     spsr_el3, x4
    adr     x4, secondary_at_el2
    msr     elr_el3, x4
    eret

secondary_check_el2:
    cmp     x4, #2
    b.ne    secondary_at_el1

secondary_at_el2:
    msr     cptr_el2, xzr
    mov     x4, #(1 << 31)
    msr     hcr_el2, x4

    mrs     x4, cnthctl_el2
    orr     x4, x4, #3
    msr     cnthctl_el2, x4
    msr     cntvoff_el2, xzr

    mov     x4, #0x0800
    movk    x4, #0x30d0, lsl #16
    msr     sctlr_el1, x4

    mov     x4, #0x3c5
    msr     spsr_el2, x4
    adr     x4, secondary_at_el1
    msr     elr_el2, x4
    eret

secondary_at_el1:
    mov     x4, #(3 << 20)
    msr     cpacr_el1, x4
    isb

    /* Select 16 KB stack slot for cpu_id (Aff1 when MPIDR_EL1.MT=1, else Aff0) */
    mrs     x4, mpidr_el1
    tst     x4, #(1 << 24)
    b.eq    3f
    ubfx    x4, x4, #8, #8
    b       4f
3:
    and     x4, x4, #0xff
4:
    cmp     x4, #4
    b.hs    halt_forever

    add     x4, x4, #1
    lsl     x4, x4, #14             /* (cpu_id + 1) * 16384 */
    adrp    x5, secondary_cpu_stacks
    add     x5, x5, :lo12:secondary_cpu_stacks
    add     x5, x5, x4
    mov     sp, x5

    bl      arm64_secondary_entry
    b       halt_forever

/* Weak default for single-core / minimal boot images that do not link arch/arm64/smp.home.
 * Full SMP kernels provide a strong export fn arm64_secondary_entry() that overrides this. */
.weak arm64_secondary_entry
arm64_secondary_entry:
    b       halt_forever

/* ============================================================================
 * 2048-byte-aligned EL1 Exception Vector Table (VBAR_EL1)
 * Saves the 36-qword ExceptionFrame (288 bytes) matching exceptions.home and
 * dispatches synchronous, IRQ, FIQ, and SError exceptions cleanly.
 * ============================================================================ */
.macro SAVE_EXC_FRAME
    sub     sp, sp, #288
    stp     x0,  x1,  [sp, #0]
    stp     x2,  x3,  [sp, #16]
    stp     x4,  x5,  [sp, #32]
    stp     x6,  x7,  [sp, #48]
    stp     x8,  x9,  [sp, #64]
    stp     x10, x11, [sp, #80]
    stp     x12, x13, [sp, #96]
    stp     x14, x15, [sp, #112]
    stp     x16, x17, [sp, #128]
    stp     x18, x19, [sp, #144]
    stp     x20, x21, [sp, #160]
    stp     x22, x23, [sp, #176]
    stp     x24, x25, [sp, #192]
    stp     x26, x27, [sp, #208]
    stp     x28, x29, [sp, #224]
    add     x0, sp, #288
    stp     x30, x0,  [sp, #240]    /* x30, sp */
    mrs     x1, elr_el1
    mrs     x2, spsr_el1
    stp     x1, x2,   [sp, #256]    /* pc, pstate */
    mrs     x1, esr_el1
    mrs     x2, far_el1
    stp     x1, x2,   [sp, #272]    /* esr, far */
    mov     x0, sp                  /* arg0 = *ExceptionFrame */
.endm

.macro RESTORE_EXC_FRAME
    ldp     x1, x2,   [sp, #256]
    msr     elr_el1, x1
    msr     spsr_el1, x2
    ldr     x30,      [sp, #240]
    ldp     x28, x29, [sp, #224]
    ldp     x26, x27, [sp, #208]
    ldp     x24, x25, [sp, #192]
    ldp     x22, x23, [sp, #176]
    ldp     x20, x21, [sp, #160]
    ldp     x18, x19, [sp, #144]
    ldp     x16, x17, [sp, #128]
    ldp     x14, x15, [sp, #112]
    ldp     x12, x13, [sp, #96]
    ldp     x10, x11, [sp, #80]
    ldp     x8,  x9,  [sp, #64]
    ldp     x6,  x7,  [sp, #48]
    ldp     x4,  x5,  [sp, #32]
    ldp     x2,  x3,  [sp, #16]
    ldp     x0,  x1,  [sp, #0]
    add     sp, sp, #288
    eret
.endm

.section .text
.balign 2048
.global arm64_exception_vectors
arm64_exception_vectors:
    /* Current EL with SP0 */
    .balign 128
    b       vec_sync_stub
    .balign 128
    b       vec_irq_stub
    .balign 128
    b       vec_fiq_stub
    .balign 128
    b       vec_serror_stub
    /* Current EL with SPx */
    .balign 128
    b       vec_sync_stub
    .balign 128
    b       vec_irq_stub
    .balign 128
    b       vec_fiq_stub
    .balign 128
    b       vec_serror_stub
    /* Lower EL using AArch64 */
    .balign 128
    b       vec_sync_stub
    .balign 128
    b       vec_irq_stub
    .balign 128
    b       vec_fiq_stub
    .balign 128
    b       vec_serror_stub
    /* Lower EL using AArch32 */
    .balign 128
    b       vec_sync_stub
    .balign 128
    b       vec_irq_stub
    .balign 128
    b       vec_fiq_stub
    .balign 128
    b       vec_serror_stub

vec_sync_stub:
    SAVE_EXC_FRAME
    bl      handle_sync_exception
    RESTORE_EXC_FRAME

vec_irq_stub:
    SAVE_EXC_FRAME
    bl      handle_irq_exception
    RESTORE_EXC_FRAME

vec_fiq_stub:
    SAVE_EXC_FRAME
    bl      handle_fiq_exception
    RESTORE_EXC_FRAME

vec_serror_stub:
    SAVE_EXC_FRAME
    bl      handle_serror_exception
    RESTORE_EXC_FRAME

.weak handle_sync_exception
handle_sync_exception:
    b       halt_forever
.weak handle_irq_exception
handle_irq_exception:
    ret
.weak handle_fiq_exception
handle_fiq_exception:
    ret
.weak handle_serror_exception
handle_serror_exception:
    b       halt_forever

.section .bss
.balign 8
.global dtb_address
dtb_address:
    .skip 8

.balign 16
secondary_cpu_stacks:
    .skip 65536                     /* 4 CPUs * 16 KB each */
