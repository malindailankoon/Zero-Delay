# DE2-115 build and measurements

Target: Terasic DE2-115, **EP4CE115F29C7**, Quartus Prime Lite **21.1**,
25 MHz SoC clock from the board's 50 MHz oscillator via a PLL. The project uses on-chip memory and the on-board USB-Blaster.
Pin assignments follow the [Terasic manual](https://www.terasic.com.tw/attachment/archive/502/DE2_115_User_manual.pdf).
KEY0 and HEX pins in the adjustable bank assume the default JP7 setting of **2.5 V**.

From this directory:

```sh
make compile
make program
```

The build generates the JTAG-to-Avalon master from `ip/create_jtag.tcl` and
`ip/jtagMasterIP.qsys`. Generated synthesis files are ignored by git.
The project disables Verilog state-machine extraction because Quartus Lite 21.1
spent several minutes tracing state-machine fanout without progressing; states
are synthesized as ordinary logic using the RTL's explicit encodings.
Timing-driven synthesis is also disabled to avoid a second prolonged fanout
traversal. The fitter and final TimeQuest timing analysis use the 25 MHz SoC
constraint; the final timing report determines whether this target is met.
`ZERO_DELAY_CYCLONE_IV` instantiates 20 Intel `altsyncram` M9K weight banks
explicitly, with the same one-cycle read latency. Other board targets retain
their existing behavioral RAMs. This target loads FC weights through DMA;
simulation with this macro requires Intel's memory simulation models.
`make program` loads `output_files/zero_delay_system.sof` into volatile FPGA
configuration RAM; power cycling restores the previous flash configuration.
Use `make program CABLE='USB-Blaster [3-1]'` if cable selection is ambiguous.

Connect power and the USB-Blaster cable; set the board's programming switch
to RUN/JTAG. LEDR9 is the heartbeat, LEDR6 indicates UART bridge activity,
LEDR5 indicates inference, LEDR4 is prediction-valid, LEDR3..0 and HEX0 show
the last digit. KEY0 resets the SoC and clears uploaded weights. Unused FPGA
pins are tri-stated. The wrapper exposes no physical UART pins.

From the repository root, start the bridge in one terminal:

```sh
"$(dirname "$(command -v quartus_sh)")/../sopc_builder/bin/system-console" \
  --cli --script=host/jtag_tcp_bridge.tcl
```

Wait for `Bridge verified (MAGIC=0x5A444A54)`, then in another terminal:

```sh
python3 host/mnist_uart_host.py --jtag --ping --load-weights --test-hex \
  --fclk-mhz 25 --csv results/de2_115/golden.csv
python3 host/mnist_uart_host.py --jtag --mnist-idx \
  data/mnist/t10k-images-idx3-ubyte.gz data/mnist/t10k-labels-idx1-ubyte.gz \
  --count 500 --confusion --fclk-mhz 25 --csv results/de2_115/mnist.csv
```

The MNIST test files can be downloaded from
[the public MNIST dataset mirror](https://storage.googleapis.com/cvdf-datasets/mnist/).
Python's standard library is sufficient for JTAG mode. Close Quartus Programmer
before starting System Console. Stop the bridge before reprogramming the FPGA.

## Meaning of the measurements

`hardware_cycles` is the firmware's SCR1 timer delta around accelerator start
and completion handling, including firmware/bus/interrupt overhead. It excludes
the host image upload and response transfer. `hardware_us = hardware_cycles / 25`
at this project's fixed 25 MHz clock. `weights_reused=0` includes the first
SRAM-to-FC weight DMA; subsequent images reuse FC weights. Uploading weights
from the PC is measured separately by the host's `[WEIGHTS]` line.

`host_round_trip_ms` includes image transfer, JTAG/TCP polling, inference and
response. Dataset throughput printed by the host includes those communication
costs. The reciprocal of hardware latency alone is not measured PC-to-board
throughput. CSV retries are cumulative. Five golden vectors are a smoke test;
use the larger MNIST test set for an accuracy estimate.

Quartus `output_files/zero_delay_system.fit.summary` contains resource usage;
`zero_delay_system.sta.rpt` contains Fmax and setup/hold timing. These are
tool estimates for this fitted design, not measured silicon maximum frequency.
Do not use DE25-Nano numbers from the repository's main README as DE2-115 results.

The initial 50 MHz build failed setup timing (-7.355 ns at the slow 85 C corner).
This port therefore uses a 25 MHz PLL output and holds reset until PLL lock.
The board clock input remains on Y2 at 50 MHz. LEDR9 blinks at about 0.75 Hz.

## Verified DE2-115 results (27 November 2026)

The 25 MHz build was programmed and tested on the connected board:

| Metric | Result |
| --- | --- |
| Golden vectors | 5/5 passed, zero retries |
| First inference, including FC weight DMA | 7,585 cycles / 303.4 us |
| Cached inference, all 500 benchmark images | 824 cycles / 32.96 us |
| First 500 MNIST test images | 481/500 correct (96.2%) |
| End-to-end throughput over this JTAG bridge | 3.40 images/s, zero retries |
| Logic elements / registers | 14,068 / 6,244 |
| M9K blocks / 9-bit multiplier elements | 93/432 / 88/532 |
| Worst setup / hold slack | +5.388 ns / +0.143 ns |
| Quartus estimated SoC Fmax, slow 85 C | 28.89 MHz |

Raw CSV files, host output, timing/resource reports, programming log, and source/
bitstream/dataset hashes are in [`results/de2_115`](../../results/de2_115).
Start with [`summary.txt`](../../results/de2_115/summary.txt).
