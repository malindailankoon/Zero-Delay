# Zero-Delay RISC-V + Streaming MNIST CNN Accelerator SoC

Bare-metal **Syntacore SCR1 (RV32IMC)** SoC driving a zero-stall streaming binarized-input **MNIST CNN accelerator** over an AHB-Lite interconnect, with a custom **AHB UART** peripheral and an optional **JTAG-to-Avalon-MM UART bridge** so you can upload weights and stream MNIST images over a single USB programming cable (no external USB-UART dongle required).

---

## Architecture Overview

- **CPU:** Syntacore SCR1 (`RV32IMC`, hardware 1-cycle multiplier, IPIC interrupt controller on `irq_lines[0..1]`, `scr1_timer` cycle profiler).
- **Bus & Memory:** 2-tier fair 3-master AHB-Lite arbiter (`cpu_data` > `cpu_instr` vs. `accel_dma`), 64 KB byte-enabled single-cycle synchronous BRAM (`ahb_sram.sv`, preloaded via `firmware.mif`).
- **CNN Accelerator (`0x4000_0000`):**
  - Streaming 28×28×1-bit input -> 5×5 Conv2D (`conv_rom.mif`) -> 2×2 MaxPool -> Quantizer -> 20-bank parallel Fully Connected engine (`3,380` 32-bit weight words loaded via DMA) -> pipelined Argmax (`cnn_pred[3:0]`).
  - Supports **weight caching in SRAM** (`CMD_RESET_CNN` clears control state without reloading FC weights).
- **AHB UART (`0x4000_1000`):** 16 B TX FIFO + 64 B 4-bank interleaved RX FIFO (supports unaligned 32-bit `UART_RX32` reads), configurable baud divider (`433` = `115,200` baud @ `50 MHz`), 20-bit-time RX idle timeout IRQ.
- **JTAG UART Bridge (`jtag_mm_uart_bridge.sv`):** Bridges Intel's `JTAG to Avalon Master Bridge` IP directly into the SoC's `uart_rx`/`uart_tx` lines using Quartus System Console + a localhost TCP socket, leaving the SoC RTL and firmware completely unchanged.

---

## Verified Hardware Results (DE25-Nano, Agilex 5 `A5EB013BB23BE4SR1`)

Measured on real silicon at **50 MHz** via Quartus Prime Pro 25.1.1:

| Metric | Measured Result |
| --- | --- |
| **Worst-Case Fmax (`Slow fix4 0C`)** | **67.35 MHz** (+5.152 ns setup slack @ 50 MHz, 0 timing violations) |
| **Logic Utilization** | 5,990 / 46,800 ALMs (13%), 6,733 registers |
| **Memory & DSPs** | 57 / 358 M20Ks (16%), 22 / 188 DSP blocks (12%) |
| **Latency (First Image + DMA Weight Load)** | **7,585 cycles (151.7 us)** |
| **Latency (Steady-State Reused Weights)** | **824 cycles (16.5 us)** |
| **Weight Upload (`3,380` words over JTAG-UART)** | **3.126 s (4.22 KB/s, 0 retries)** |
| **Golden Test Vectors (`5/5`)** | **5/5 RTL exact & true-label match (`7, 2, 1, 0, 4`), 0 retries** |

---

## Folder Structure

```text
zero_delay_final/
├── SyntaCore_cpu/          # Syntacore SCR1 RTL (src/ + LICENSE)
├── rtl/
│   ├── ahb_pkg.sv          # Shared AHB-Lite types & address parameters
│   ├── ahb_if.sv           # AHB-Lite SystemVerilog interface
│   ├── jtag_mm_uart_bridge.sv
│   ├── accelerator/        # Streaming CNN datapath, ROM/DMA/CSR & argmax
│   ├── arbiter/            # 2-tier fair 3-master AHB-Lite arbiter
│   ├── sram/               # 64 KB byte-enabled synchronous BRAM
│   ├── top/                # ahb_sys_top.sv & soc_top.sv
│   └── uart/               # AHB UART peripheral + TX/RX + 64 B RX FIFO
├── firmware/               # Bare-metal C/ASM firmware + prebuilt firmware.mif/.hex + hex_to_mif.py
├── host/                   # Python host tool, System Console TCL bridge & golden .hex test files
└── fpga/
    ├── de2_115/           # Cyclone IV E DE2-115 project, JTAG IP generation & instructions
    ├── de25_nano/          # Intel Agilex 5 DE25-Nano Quartus Prime Pro project
    └── de1_soc/            # Intel Cyclone V DE1-SoC wrapper, SDC & .mif files
```

---

## Prerequisites

For **DE2-115 (Cyclone IV E)**, use the project and instructions in
[`fpga/de2_115/README.md`](fpga/de2_115/README.md). This port uses USB-Blaster
JTAG for image upload and telemetry, with no external UART adapter.

- **Hardware:** Terasic **DE2-115** (Cyclone IV E), **DE1-SoC** (Cyclone V) or **DE25-Nano** (Agilex 5) + USB cable plugged into the on-board **USB-Blaster** port.
- **Intel Quartus Prime:**
  - DE2-115: **Quartus Prime Lite 21.1** with Cyclone IV E device support.
  - DE1-SoC: **Quartus Prime Standard or Lite** (includes Programmer & System Console).
  - DE25-Nano: **Quartus Prime Pro 25.1.1+** (includes Programmer & System Console).
- **Host PC:** **Python 3.8+** (`--jtag` uses only Python's standard library — **no `pip` packages required** unless using an external USB-UART dongle with `--port`, which needs `pip install pyserial`).

---

## Quick Start A — DE1-SoC (Cyclone V `5CSEMA5F31C6`)

Use **Quartus Prime Standard / Lite** to create and compile a fresh project inside `fpga/de1_soc/`:

### 1. Create the Quartus Project
1. Open **File -> New Project Wizard**:
   - **Directory:** `<repo>/fpga/de1_soc`
   - **Project name & Top-level entity:** `zero_delay_system`
   - **Family / Device:** Cyclone V -> **`5CSEMA5F31C6`**
2. Open **Assignments -> Settings**:
   - **Verilog HDL Input:** Select **`SystemVerilog`** (SystemVerilog-2012).
   - **Libraries -> Project libraries / Search path:** Add **`../../SyntaCore_cpu/src/includes`** (relative path so `.svh` headers resolve).
3. Add source files via **Project -> Add/Remove Files in Project...**:
   - `fpga/de1_soc/zero_delay_system.sv`
   - `fpga/de1_soc/zero_delay_system.sdc`
   - All `.sv` files under `rtl/` (`rtl/ahb_pkg.sv`, `rtl/ahb_if.sv`, `rtl/jtag_mm_uart_bridge.sv`, and everything inside `rtl/accelerator/`, `rtl/arbiter/`, `rtl/sram/`, `rtl/top/`, `rtl/uart/`)
   - `SyntaCore_cpu/src/core/` (recursively) and the AHB files in `SyntaCore_cpu/src/top/` (`scr1_top_ahb.sv`, `scr1_timer.sv`, `scr1_tcm.sv`, `scr1_imem_router.sv`, `scr1_imem_ahb.sv`, `scr1_dp_memory.sv`, `scr1_dmem_router.sv`, `scr1_dmem_ahb.sv`). **Do NOT add `SyntaCore_cpu/src/tb/` or `SyntaCore_cpu/src/top/scr1_*_axi.sv`.**
   - *(Make sure `firmware.mif` and `conv_rom.mif` are inside `fpga/de1_soc/` so M10K BRAM initialization finds them automatically.)*

### 2. Generate the JTAG-to-Avalon Master IP (No Reset Release IP Needed on Cyclone V)
1. Open **Tools -> IP Catalog** (or **Platform Designer** if your Quartus edition places it there) and search for **`JTAG to Avalon Master Bridge`**.
2. Name it **`jtagMasterIP`** (module name `jtagMasterIP` with ports `clk_clk`, `clk_reset_reset`, `master_reset_reset`, `master_address`, `master_readdata`, `master_read`, `master_write`, `master_writedata`, `master_waitrequest`, `master_readdatavalid`, `master_byteenable`).
3. Leave **`Use Simulation Link Mode` unchecked**, click **Generate HDL** (Verilog), and add the generated `.qip` / `.ip` file to the project.

### 3. Assign Pins (**Assignments -> Pin Planner**)

Set all I/O standards to **`3.3-V LVTTL`** (Cyclone V Bank 3B/4A/7A match `3.3-V LVTTL` on the DE1-SoC):

| Signal | FPGA Pin | Board Component |
| --- | --- | --- |
| `CLOCK_50` | `PIN_AF14` | 50 MHz Clock |
| `KEY0_N` | `PIN_AA14` | Push Button `KEY[0]` (active-low reset) |
| `LEDR[0]..LEDR[3]` | `PIN_V16`, `PIN_W16`, `PIN_V17`, `PIN_V18` | Last predicted digit (binary) |
| `LEDR[4]` | `PIN_W17` | Prediction valid flag |
| `LEDR[5]` | `PIN_W19` | CNN busy pulse |
| `LEDR[6]` | `PIN_Y19` | UART activity pulse |
| `LEDR[7]` | `PIN_W20` | Unused (`0`) |
| `LEDR[8]` | `PIN_W21` | Unused (`0`) |
| `LEDR[9]` | `PIN_Y21` | ~1.5 Hz Heartbeat LED |
| `HEX0[0]..HEX0[6]` | `PIN_AE26`, `PIN_AE27`, `PIN_AE28`, `PIN_AG27`, `PIN_AF28`, `PIN_AG28`, `PIN_AH28` | 7-Segment predicted digit `0–9` (active-low) |
| `UART_RX` *(optional)* | `PIN_AC18` (`GPIO_0[0]`) | External 3.3V USB-UART TX (only if `USE_JTAG_UART=0`) |
| `UART_TX` *(optional)* | `PIN_Y17` (`GPIO_0[1]`) | External 3.3V USB-UART RX (optional debug mirror) |

### 4. Compile & Program
1. Run **Processing -> Start Compilation**. Verify **Timing Analyzer** reports positive slack at `50 MHz` (`>= 0.000 ns`).
2. Open **Tools -> Programmer**, select **USB-Blaster II**, load `output_files/zero_delay_system.sof`, click **Start**.
3. Confirm **`LEDR[9]` blinks at ~1.5 Hz** (pressing `KEY[0]` pauses/resets it).
4. **Close Quartus Programmer** before launching System Console so the JTAG cable is free.

---

## Quick Start B — DE25-Nano (Agilex 5 `A5EB013BB23BE4SR1`)

1. Open `fpga/de25_nano/zero_delay_system.qpf` in **Quartus Prime Pro 25.1.1+**.
2. Verify **Assignments -> Settings** has **`SystemVerilog`** (`SYSTEMVERILOG_2012`), **`VERILOG_CU_MODE = MFCU`**, and relative search path **`../../SyntaCore_cpu/src/includes`**.
3. Ensure `ip/resetIP.ip` (Agilex 5 Reset Release IP), `ip/jtagMasterIP.ip`, `firmware.mif`, and `conv_rom.mif` are present in `fpga/de25_nano/`.
4. Run **Compile Design**.
5. Open **Tools -> Programmer -> USB-Blaster III**, flash `output_files/zero_delay_system.sof`, confirm **`LED[7]` blinks at ~1.5 Hz**, then **close Programmer**.

---

## Running Live MNIST Inference (Both Boards)

All commands run from the **`zero_delay_final/`** root directory.

### 1. Start the JTAG-to-TCP Bridge (Terminal 1)

Option A — CLI (example Quartus Pro 25.1.1 path; adjust to your install directory):
```powershell
C:\altera_pro\25.1.1\syscon\bin\system-console.exe --cli --script=host/jtag_tcp_bridge.tcl
```

Option B — From Quartus GUI (**Tools -> System Debugging Tools -> System Console**):
```tcl
cd C:/path/to/zero_delay_final
source host/jtag_tcp_bridge.tcl
```

Wait until you see:
```text
[JTAG-BRIDGE] Bridge verified (MAGIC=0x5A444A54).
[JTAG-BRIDGE] Listening on 127.0.0.1:5555 (Ctrl+C to quit)...
```

### 2. Run the Python Host Client (Terminal 2)

Verify offline framing/CRC/socket codecs first (no FPGA required):
```powershell
python host/mnist_uart_host.py --self-test
```

Upload all 3,380 FC weights and run the 5 golden MNIST test vectors on hardware:
```powershell
python host/mnist_uart_host.py --jtag --ping --load-weights --test-hex
```

Run a larger MNIST IDX dataset benchmark (supports raw `*-ubyte` or `.gz`; weights stay cached in SRAM after `--load-weights`):
```powershell
python host/mnist_uart_host.py --jtag --mnist-idx path/to/t10k-images-idx3-ubyte.gz path/to/t10k-labels-idx1-ubyte.gz --count 500 --confusion
```

*(Optional external 3.3 V USB-UART dongle mode: set `USE_JTAG_UART = 1'b0` in `zero_delay_system.sv`, recompile, `pip install pyserial`, and replace `--jtag` with `--port COMx`.)*

---

## LED & 7-Segment Status Guide

| Indicator | DE25-Nano | DE1-SoC | Meaning |
| --- | --- | --- | --- |
| **Heartbeat (~1.5 Hz)** | `LED[7]` | `LEDR[9]` | System clock & reset bridge alive |
| **UART Activity (~84 ms)** | `LED[6]` | `LEDR[6]` | Flashes on UART RX/TX traffic |
| **CNN Busy (~84 ms)** | `LED[5]` | `LEDR[5]` | Flashes on each CNN inference |
| **Prediction Valid** | `LED[4]` | `LEDR[4]` | Lit once at least one inference completes |
| **Predicted Digit (Binary)** | `LED[3:0]` | `LEDR[3:0]` | Last predicted MNIST class (`0–9` in binary) |
| **Predicted Digit (7-Seg)** | — | `HEX0[6:0]` | Live decimal digit `0–9` (`-` before first run) |

---

## Rebuilding Firmware (Optional)

Prebuilt `firmware.mif` and `firmware.hex` are already included. If you modify `firmware/main.c` or `firmware/start.S` (requires `riscv64-unknown-elf-gcc`):

```powershell
wsl make -C firmware
python firmware/hex_to_mif.py firmware/firmware.hex firmware/firmware.mif --depth 16384 --width 32
```

Then copy the updated `firmware.mif` into `fpga/de25_nano/` and/or `fpga/de1_soc/` and recompile (or run **Processing -> Update Memory Initialization File** + **Assembler**).

---

## Troubleshooting

- **`claim_service` / "Master service failed" / "Can't open JTAG chain":** Close **Quartus Programmer** or **Signal Tap** before running `jtag_tcp_bridge.tcl`. Only one tool can hold the USB-Blaster at a time.
- **Unstable JTAG transfers:** Run `jtagconfig --setparam 1 JtagClock 16M` (or `6M`) before starting System Console.
- **`0` weights loaded / NACK_NO_WGHT:** Run with `--load-weights` after each `.sof` program or `KEY[0]` hard reset.
- **Wrong COM/TCP port:** Override TCP port with `JTAG_BRIDGE_PORT=5556` and `--tcp 127.0.0.1:5556`.
