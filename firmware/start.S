.section .init
.global _start
_start:
    /* 64 KB SRAM top = 0x10000 */
    li sp, 0x10000

    /* Zero .bss and .sbss */
    la t0, _bss_start
    la t1, _bss_end
1:
    bgeu t0, t1, 2f
    sw zero, 0(t0)
    addi t0, t0, 4
    j 1b
2:
    /* Install 64-byte-aligned direct trap handler in mtvec */
    la t0, _trap_handler
    csrw mtvec, t0

    call main
loop:
    j loop

.balign 64
_trap_handler:
    csrr t0, mcause
    li t1, 0xFFFF
    and t0, t0, t1
    lui t1, 0xDEAD0
    or t0, t0, t1
    li t2, 0x0000F000
    sw t0, 0(t2)
    csrr t1, mepc
    sw t1, 4(t2)
    csrr t1, mtval
    sw t1, 8(t2)
trap_halt:
    j trap_halt
