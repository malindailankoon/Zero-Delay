PREFIX  = riscv64-unknown-elf-
CC      = $(PREFIX)gcc
OBJCOPY = $(PREFIX)objcopy
OBJDUMP = $(PREFIX)objdump
SIZE    = $(PREFIX)size

CFLAGS = -march=rv32imc_zicsr -mabi=ilp32 -O2 -Wall -Wextra -Werror -mno-relax -nostdlib -T link.ld

all: firmware.hex

firmware.elf: start.S main.c uart_proto.h link.ld
	$(CC) $(CFLAGS) -o $@ start.S main.c -lgcc
	$(OBJDUMP) -d $@ > firmware.dis
	$(SIZE) $@

firmware.hex: firmware.elf
	$(OBJCOPY) -O verilog --verilog-data-width=4 $< $@

mif: firmware.hex
	python3 hex_to_mif.py firmware.hex firmware.mif --depth 16384 --width 32

clean:
	rm -f firmware.elf firmware.hex firmware.mif firmware.dis
