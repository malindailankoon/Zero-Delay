`timescale 1ns/1ps

module soc_top #(
    parameter bit          INIT_FROM_FILE        = 1'b0,
    parameter bit          SKIP_WEIGHT_LOAD      = 1'b0,
    parameter              ROM_FILE              = "conv_rom.hex",
    parameter              FC_FILE               = "fc_weights.hex",
    parameter logic [15:0] UART_DEFAULT_BAUD_DIV = 16'd433
) (
    input  logic       clk,
    input  logic       rstn,
    input  logic       uart_rx,
    output logic       uart_tx,
    output logic       cnn_busy,
    output logic       cnn_done,
    output logic [3:0] cnn_pred
);
    import ahb_pkg::*;

    // CPU AHB interfaces
    ahb_if cpu_ahb_data(clk, rstn);
    ahb_if cpu_ahb_inst(clk, rstn);

    // AHB Subsystem <-> CNN Accelerator Interconnect
    logic [31:0] data, rslt_data;
    logic        data_valid, ready;
    logic        rd_image, rd_weight, wrt_result;
    logic        start_r, int_en_r, reset_r;
    logic        busy_w, done_w;
    logic        w_wake, w_uart_irq;
    logic [1:0]  imem_htrans_raw, dmem_htrans_raw;

    assign cpu_ahb_inst.htrans = htrans_t'(imem_htrans_raw);
    assign cpu_ahb_data.htrans = htrans_t'(dmem_htrans_raw);
    assign cnn_busy            = busy_w;
    assign cnn_done            = done_w;
    assign cnn_pred            = rslt_data[3:0];

    // 1. Syntacore SCR1 CPU
    scr1_top_ahb u_cpu (
        // Resets (Tied to system reset)
        .pwrup_rst_n(rstn),
        .rst_n(rstn),
        .cpu_rst_n(rstn),
        .test_rst_n(rstn),
        
        // Clocks (Tied to system clock)
        .clk(clk),
        .rtc_clk(clk),

        // Config & Test (Tied to zero)
        .test_mode(1'b0),
        .fuse_mhartid('0),
        
        // Interrupts (IPIC enabled -> irq_lines[0]=CNN wake IRQ, irq_lines[1]=UART IRQ)
        .irq_lines({14'b0, w_uart_irq, w_wake}),
        .soft_irq(1'b0),    // Tied to zero (no software interrupts)
        
        // Instruction Memory (IMEM) -> Wired to Arbiter's cpu_instr
        .imem_hprot(cpu_ahb_inst.hprot),
        .imem_hburst(cpu_ahb_inst.hburst),
        .imem_hsize(cpu_ahb_inst.hsize),
        .imem_htrans(imem_htrans_raw),
        .imem_hmastlock(cpu_ahb_inst.hmastlock),
        .imem_haddr(cpu_ahb_inst.haddr),
        .imem_hready(cpu_ahb_inst.hready),
        .imem_hrdata(cpu_ahb_inst.hrdata),
        .imem_hresp(cpu_ahb_inst.hresp),
        
        // Data Memory (DMEM) -> Wired to Arbiter's cpu_data
        .dmem_hprot(cpu_ahb_data.hprot),
        .dmem_hburst(cpu_ahb_data.hburst),
        .dmem_hsize(cpu_ahb_data.hsize),
        .dmem_htrans(dmem_htrans_raw),
        .dmem_hmastlock(cpu_ahb_data.hmastlock),
        .dmem_haddr(cpu_ahb_data.haddr),
        .dmem_hwrite(cpu_ahb_data.hwrite),
        .dmem_hwdata(cpu_ahb_data.hwdata),
        .dmem_hready(cpu_ahb_data.hready),
        .dmem_hrdata(cpu_ahb_data.hrdata),
        .dmem_hresp(cpu_ahb_data.hresp)
    );

    // 2. The AHB Subsystem (Arbiter + DMA + Control + SRAM + UART)
    ahb_sys_top #(
        .UART_DEFAULT_BAUD_DIV (UART_DEFAULT_BAUD_DIV)
    ) u_sys (
        .clk(clk),
        .rstn(rstn),
        
        // Slave ports connecting to the CPU
        .cpu_ahb_data(cpu_ahb_data),
        .cpu_ahb_inst(cpu_ahb_inst),
        
        // CNN Accelerator Control & DMA interface
        .data(data),
        .data_valid(data_valid),
        .ready(ready),
        .rslt_data(rslt_data),
        .rd_image(rd_image),
        .rd_weight(rd_weight),
        .wrt_result(wrt_result),
        .start_r(start_r),
        .int_en_r(int_en_r),
        .reset_r(reset_r),
        .busy_w(busy_w),
        .done_w(done_w),
        .wake(w_wake),

        // UART pins & interrupt
        .uart_rx(uart_rx),
        .uart_tx(uart_tx),
        .uart_irq(w_uart_irq)
    );

    // 3. CNN Hardware Accelerator (Controller FSM + Streaming Datapath)
    cnn_accel_top #(
        .INIT_FROM_FILE   (INIT_FROM_FILE),
        .SKIP_WEIGHT_LOAD (SKIP_WEIGHT_LOAD),
        .ROM_FILE         (ROM_FILE),
        .FC_FILE          (FC_FILE)
    ) u_cnn (
        .clk        (clk),
        .rstn       (rstn),
        .start_r    (start_r),
        .reset_r    (reset_r),
        .busy_w     (busy_w),
        .done_w     (done_w),
        .data       (data),
        .data_valid (data_valid),
        .dma_ready  (ready),
        .rslt_data  (rslt_data),
        .rd_image   (rd_image),
        .rd_weight  (rd_weight),
        .wrt_result (wrt_result)
    );
endmodule
