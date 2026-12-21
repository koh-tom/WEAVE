/*
 * Windows x64 版の invokeNative (WAMR がネイティブ関数を任意の引数で呼ぶための小さな関数)。
 * WAMR には MASM 版 (deps/wasm-micro-runtime/core/iwasm/common/arch/invokeNative_em64.asm) しか無く、
 * Zig (clang) では組み立てられないので、同じ命令を GNU as の Intel 構文で書き写した (#108)。
 *
 *   rcx = 呼ぶ関数, rdx = argv (先頭 4 つが浮動小数の引数、次の 4 つが整数の引数、その後ろがスタックの引数),
 *   r8 = スタックに積む引数の数
 */
.intel_syntax noprefix
.text
.globl invokeNative
.def invokeNative; .scl 2; .type 32; .endef
invokeNative:
    push rbp
    mov rbp, rsp

    mov r10, rcx            /* func_ptr */
    mov rax, rdx            /* argv */
    mov rcx, r8             /* n_stacks */

    /* 浮動小数の引数 */
    movsd xmm0, qword ptr [rax + 0]
    movsd xmm1, qword ptr [rax + 8]
    movsd xmm2, qword ptr [rax + 16]
    movsd xmm3, qword ptr [rax + 24]

    /* スタックの引数があるか */
    cmp rcx, 0
    jz 2f

    mov rdx, rsp
    and rdx, 15
    jz 1f
    int3
1:
    mov rdx, rcx
    and rdx, 1
    shl rdx, 3
    sub rsp, rdx

    /* スタックの引数を積む (後ろから) */
    lea r9, qword ptr [rax + rcx * 8 + 56]
    sub r9, rsp
3:
    push qword ptr [rsp + r9]
    loop 3b

2:
    /* 整数の引数 */
    mov rcx, qword ptr [rax + 32]
    mov rdx, qword ptr [rax + 40]
    mov r8,  qword ptr [rax + 48]
    mov r9,  qword ptr [rax + 56]

    sub rsp, 32             /* シャドウ領域 */

    call r10
    leave
    ret
