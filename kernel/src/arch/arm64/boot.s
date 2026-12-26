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

    /* If we are at EL2, drop to EL1. The kernel runs at EL1; staying at EL2
       would make every system register access address the wrong bank. */
    mrs     x4, CurrentEL
    lsr     x4, x4, #2
    and     x4, x4, #3
    cmp     x4, #2
    b.ne    at_el1

    /* EL1 will be AArch64, not AArch32. */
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

    /* Zero the BSS. Home's globals live here and are declared initialised to
       zero; nothing else guarantees that on bare metal. */
    adrp    x4, __bss_start
    add     x4, x4, :lo12:__bss_start
    adrp    x5, __bss_end
    add     x5, x5, :lo12:__bss_end
zero_bss:
    cmp     x4, x5
    b.hs    bss_done
    str     xzr, [x4], #8
    b       zero_bss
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
    cmp     x4, #2
    b.ne    secondary_at_el1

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

.section .bss
.balign 8
.global dtb_address
dtb_address:
    .skip 8

.balign 16
secondary_cpu_stacks:
    .skip 65536                     /* 4 CPUs * 16 KB each */
