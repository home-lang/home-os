// HomeOS libc - AArch64 frameless setjmp / sigsetjmp / longjmp
// ABI: AAPCS64 (x0 = jmp_buf*, w1 = savesigs / val)
// jmp_buf layout: x19..x28(0..79), x29(80), x30(88), sp(96), d8..d15(104..167),
//                 sigmask_saved(168), sigmask(176..)

.section .text
.global setjmp
.type setjmp, @function
.global _setjmp
.type _setjmp, @function
setjmp:
_setjmp:
    cbz x0, .Lsetjmp_null
    str wzr, [x0, #168]
    b asm_setjmp

.global sigsetjmp
.type sigsetjmp, @function
sigsetjmp:
    cbz x0, .Lsetjmp_null
    cbnz w1, .Lsigsetjmp_save_mask
    str wzr, [x0, #168]
    b asm_setjmp
.Lsigsetjmp_save_mask:
    // Save caller fp/lr across helper call and restore exact caller frame
    // before tail-branching into frameless asm_setjmp.
    stp x29, x30, [sp, #-16]!
    bl __libc_sigsetjmp_save_mask
    ldp x29, x30, [sp], #16
    b asm_setjmp

.global asm_setjmp
.type asm_setjmp, @function
asm_setjmp:
    cbz x0, .Lsetjmp_null
    stp x19, x20, [x0, #0]
    stp x21, x22, [x0, #16]
    stp x23, x24, [x0, #32]
    stp x25, x26, [x0, #48]
    stp x27, x28, [x0, #64]
    stp x29, x30, [x0, #80]
    mov x2, sp
    str x2, [x0, #96]
    stp d8,  d9,  [x0, #104]
    stp d10, d11, [x0, #120]
    stp d12, d13, [x0, #136]
    stp d14, d15, [x0, #152]
    mov w0, #0
    ret
.Lsetjmp_null:
    mov w0, #0
    ret

.global asm_longjmp
.type asm_longjmp, @function
asm_longjmp:
    cbz x0, .Llongjmp_trap
    ldp x19, x20, [x0, #0]
    ldp x21, x22, [x0, #16]
    ldp x23, x24, [x0, #32]
    ldp x25, x26, [x0, #48]
    ldp x27, x28, [x0, #64]
    ldp x29, x30, [x0, #80]
    ldr x2, [x0, #96]
    mov sp, x2
    ldp d8,  d9,  [x0, #104]
    ldp d10, d11, [x0, #120]
    ldp d12, d13, [x0, #136]
    ldp d14, d15, [x0, #152]
    cmp w1, #0
    csinc w0, w1, wzr, ne
    ret
.Llongjmp_trap:
    brk #0
