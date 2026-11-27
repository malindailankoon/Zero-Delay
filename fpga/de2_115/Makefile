QUARTUS_SH ?= quartus_sh
QUARTUS_PGM ?= quartus_pgm
QUARTUS_ROOT := $(abspath $(dir $(shell command -v $(QUARTUS_SH)))/..)
QSYS_BIN ?= $(QUARTUS_ROOT)/sopc_builder/bin
CABLE ?= USB-Blaster

.PHONY: all ip compile program
all: compile

ip: ip/jtagMasterIP/synthesis/jtagMasterIP.qip

ip/jtagMasterIP.qsys: ip/create_jtag.tcl
	cd ip && "$(QSYS_BIN)/qsys-script" --script=create_jtag.tcl

ip/jtagMasterIP/synthesis/jtagMasterIP.qip: ip/jtagMasterIP.qsys
	cd ip && "$(QSYS_BIN)/qsys-generate" jtagMasterIP.qsys --synthesis=VERILOG

compile: ip
	$(QUARTUS_SH) --flow compile zero_delay_system

# Volatile SRAM configuration; the existing flash image is preserved.
program:
	$(QUARTUS_PGM) -m JTAG -c "$(CABLE)" -o "p;output_files/zero_delay_system.sof@1"
