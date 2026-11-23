module zero_delay_system #(
    parameter int unsigned CLK_FREQ_HZ   = 50_000_000,
    parameter int unsigned UART_BAUD     = 115_200,
    parameter bit          USE_JTAG_UART = 1'b1
) (
    input  logic       CLOCK_50,
    input  logic       KEY0_N,
    input  logic       UART_RX,
    output logic       UART_TX,
    output logic [7:0] LED
);

    localparam logic [15:0] BAUD_DIV = 16'(((CLK_FREQ_HZ + (UART_BAUD / 2)) / UART_BAUD) - 1);

    // -------------------------------------------------------------------------
    // 1. Agilex 5 Reset Release IP + Power-On Reset + 2-FF Reset Bridge
    // -------------------------------------------------------------------------
    logic       ninit_done;
    logic [5:0] por_cnt = 6'd0;
    logic       por_done;
    logic       raw_rst_n;
    logic       sys_rstn;

    resetIP u_reset_release (
        .ninit_done (ninit_done)
    );

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic ninit_sync1 = 1'b1;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic ninit_sync2 = 1'b1;

    always_ff @(posedge CLOCK_50 or posedge ninit_done) begin
        if (ninit_done) begin
            ninit_sync1 <= 1'b1;
            ninit_sync2 <= 1'b1;
        end else begin
            ninit_sync1 <= 1'b0;
            ninit_sync2 <= ninit_sync1;
        end
    end

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic rst_sync1 = 1'b0;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic rst_sync2 = 1'b0;

    assign por_done = (por_cnt == 6'h3F);

    always_ff @(posedge CLOCK_50) begin
        if (ninit_sync2) begin
            por_cnt <= 6'd0;
        end else if (!por_done) begin
            por_cnt <= por_cnt + 6'd1;
        end
    end

    assign raw_rst_n = (~ninit_sync2) & KEY0_N & por_done;

    always_ff @(posedge CLOCK_50 or negedge raw_rst_n) begin
        if (!raw_rst_n) begin
            rst_sync1 <= 1'b0;
            rst_sync2 <= 1'b0;
        end else begin
            rst_sync1 <= 1'b1;
            rst_sync2 <= rst_sync1;
        end
    end

    assign sys_rstn = rst_sync2;

    // -------------------------------------------------------------------------
    // 2. JTAG-to-Avalon-MM UART Bridge (USB-Blaster III) & UART Mux
    // -------------------------------------------------------------------------
    logic [31:0] jtag_av_addr, jtag_av_wdata, jtag_av_rdata;
    logic        jtag_av_read, jtag_av_write, jtag_av_waitreq, jtag_av_rvalid;
    logic [3:0]  jtag_av_byteen;
    logic        jtag_to_soc_rx, soc_uart_rx, uart_tx_w;

    jtagMasterIP u_jtag_master (
        .clk_clk              (CLOCK_50),
        .clk_reset_reset      (~sys_rstn),
        .master_reset_reset   (),
        .master_address       (jtag_av_addr),
        .master_readdata      (jtag_av_rdata),
        .master_read          (jtag_av_read),
        .master_write         (jtag_av_write),
        .master_writedata     (jtag_av_wdata),
        .master_waitrequest   (jtag_av_waitreq),
        .master_readdatavalid (jtag_av_rvalid),
        .master_byteenable    (jtag_av_byteen)
    );

    jtag_mm_uart_bridge #(
        .BAUD_DIV (BAUD_DIV)
    ) u_jtag_bridge (
        .clk              (CLOCK_50),
        .rstn             (sys_rstn),
        .av_address       (jtag_av_addr),
        .av_read          (jtag_av_read),
        .av_write         (jtag_av_write),
        .av_writedata     (jtag_av_wdata),
        .av_byteenable    (jtag_av_byteen),
        .av_readdata      (jtag_av_rdata),
        .av_readdatavalid (jtag_av_rvalid),
        .av_waitrequest   (jtag_av_waitreq),
        .soc_uart_rx      (jtag_to_soc_rx),
        .soc_uart_tx      (uart_tx_w)
    );

    assign soc_uart_rx = USE_JTAG_UART ? jtag_to_soc_rx : UART_RX;

    // -------------------------------------------------------------------------
    // 3. RISC-V + AHB + UART + CNN SoC Core
    // -------------------------------------------------------------------------
    logic       cnn_busy, cnn_done;
    logic [3:0] cnn_pred;

    soc_top #(
        .INIT_FROM_FILE        (1'b0),
        .SKIP_WEIGHT_LOAD      (1'b0),
        .UART_DEFAULT_BAUD_DIV (BAUD_DIV)
    ) u_soc (
        .clk      (CLOCK_50),
        .rstn     (sys_rstn),
        .uart_rx  (soc_uart_rx),
        .uart_tx  (uart_tx_w),
        .cnn_busy (cnn_busy),
        .cnn_done (cnn_done),
        .cnn_pred (cnn_pred)
    );

    assign UART_TX = uart_tx_w;

    // -------------------------------------------------------------------------
    // 4. Board Status LEDs (Heartbeat, UART/CNN Activity Stretchers, Last Pred)
    // -------------------------------------------------------------------------
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic uart_rx_s1, uart_rx_s2;
    logic uart_rx_mon;

    logic [24:0] hb_cnt;
    logic [21:0] cnn_stretch_cnt;
    logic [21:0] uart_stretch_cnt;
    logic [3:0]  pred_latched;
    logic        pred_valid;
    logic        cnn_busy_led;
    logic        uart_act_led;

    assign uart_rx_mon = USE_JTAG_UART ? jtag_to_soc_rx : uart_rx_s2;

    always_ff @(posedge CLOCK_50) begin
        if (!sys_rstn) begin
            uart_rx_s1       <= 1'b1;
            uart_rx_s2       <= 1'b1;
            hb_cnt           <= 25'd0;
            cnn_stretch_cnt  <= 22'd0;
            uart_stretch_cnt <= 22'd0;
            pred_latched     <= 4'd0;
            pred_valid       <= 1'b0;
        end else begin
            uart_rx_s1 <= UART_RX;
            uart_rx_s2 <= uart_rx_s1;
            hb_cnt     <= hb_cnt + 25'd1;

            if (cnn_busy) begin
                cnn_stretch_cnt <= 22'h3F_FFFF;
            end else if (cnn_stretch_cnt != 22'd0) begin
                cnn_stretch_cnt <= cnn_stretch_cnt - 22'd1;
            end

            if (!uart_rx_mon || !uart_tx_w) begin
                uart_stretch_cnt <= 22'h3F_FFFF;
            end else if (uart_stretch_cnt != 22'd0) begin
                uart_stretch_cnt <= uart_stretch_cnt - 22'd1;
            end

            if (cnn_done) begin
                pred_latched <= cnn_pred;
                pred_valid   <= 1'b1;
            end
        end
    end

    assign cnn_busy_led = (cnn_stretch_cnt  != 22'd0);
    assign uart_act_led = (uart_stretch_cnt != 22'd0);

    // LED[7]: ~1.5 Hz heartbeat | LED[6]: UART activity | LED[5]: CNN busy pulse
    // LED[4]: valid prediction latched | LED[3:0]: last predicted MNIST digit (binary)
    assign LED = {hb_cnt[24], uart_act_led, cnn_busy_led, pred_valid, pred_latched};

endmodule
