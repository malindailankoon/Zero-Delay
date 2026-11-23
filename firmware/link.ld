OUTPUT_ARCH( "riscv" )
ENTRY( _start )

MEMORY
{
  /* 64 KB SRAM starts at 0x0; SCR1 resets to 0x200. Keep code/data below WEIGHTS_SRAM (0x3000). */
  ram (rwx) : ORIGIN = 0x00000200, LENGTH = 0x2E00
}

SECTIONS
{
  .text : {
    *(.init)
    *(.text*)
  } > ram

  .rodata : {
    *(.rodata*)
  } > ram

  .data : {
    *(.data*)
    *(.sdata*)
  } > ram

  .bss : ALIGN(4) {
    _bss_start = .;
    *(.bss*)
    *(.sbss*)
    . = ALIGN(4);
    _bss_end = .;
  } > ram
}
