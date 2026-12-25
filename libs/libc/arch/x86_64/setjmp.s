// HomeOS libc - x86_64 frameless setjmp / longjmp
// ABI: System V AMD64 (%rdi = jmp_buf*, %esi = val)
// jmp_buf layout: rbx(0), rbp(8), r12(16), r13(24), r14(32), r15(40), rsp(48), rip(56)

.section .text
.global asm_setjmp
.type asm_setjmp, @function
asm_setjmp:
    movq %rbx,  0(%rdi)
    movq %rbp,  8(%rdi)
    movq %r12, 16(%rdi)
    movq %r13, 24(%rdi)
    movq %r14, 32(%rdi)
    movq %r15, 40(%rdi)
    leaq 8(%rsp), %rax
    movq %rax, 48(%rdi)
    movq (%rsp), %rax
    movq %rax, 56(%rdi)
    xorl %eax, %eax
    ret

.global asm_longjmp
.type asm_longjmp, @function
asm_longjmp:
    movl %esi, %eax
    testl %eax, %eax
    jnz 1f
    movl $1, %eax
1:
    movq  0(%rdi), %rbx
    movq  8(%rdi), %rbp
    movq 16(%rdi), %r12
    movq 24(%rdi), %r13
    movq 32(%rdi), %r14
    movq 40(%rdi), %r15
    movq 48(%rdi), %rsp
    jmpq *56(%rdi)
