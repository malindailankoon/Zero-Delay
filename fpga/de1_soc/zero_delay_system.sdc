# 50 MHz Oscillator Clock Target (Period = 20.000 ns)
create_clock -name CLOCK_50 -period 20.000 [get_ports {CLOCK_50}]

derive_clock_uncertainty

# Asynchronous Board I/O (Synchronized Internally in RTL)
set_false_path -from [get_ports {KEY0_N}]
set_false_path -from [get_ports {UART_RX}]
set_output_delay -clock CLOCK_50 0.0 [get_ports {UART_TX LEDR[*] HEX0[*]}]
set_false_path -to   [get_ports {UART_TX LEDR[*] HEX0[*]}]
