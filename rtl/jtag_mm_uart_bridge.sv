module jtag_mm_uart_bridge #(
    parameter logic [15:0] BAUD_DIV = 16'd433 // 115,200 baud @ 50 MHz (cycles_per_bit - 1)
) (
    input  logic        clk,
    input  logic        rstn,

    // Avalon-MM Slave Interface (connects to JTAG to Avalon Master Bridge)
    input  logic [31:0] av_address,
    input  logic        av_read,
    input  logic        av_write,
    input  logic [31:0] av_writedata,
    input  logic [3:0]  av_byteenable,
    output logic [31:0] av_readdata,
    output logic        av_readdatavalid,
    output logic        av_waitrequest,

    // Serial Bridge to soc_top UART pins (same clock domain)
    output logic        soc_uart_rx,
    input  logic        soc_uart_tx
);

    // -------------------------------------------------------------------------
    // Address Map (decoded from av_address[15:0]):
    //   0x0000..0x7FFF (W): Push 1 byte into 2048B TX FIFO -> soc_uart_rx
    //   0x8000         (R): STATUS = {tx_free[15:0], rx_count[7:0], 5'd0, tx_busy, rx_ovr, rx_ferr}
    //   0x8004         (R): MAGIC  = 32'h5A44_4A54 ("ZDJT")
    //   0x8008         (W): CTRL   = bit[0] W1P clears TX/RX FIFOs and sticky errors
    //   0x9000..0x9FFF (R): Pop  1 byte from 64B RX FIFO  -> {23'd0, valid, byte[7:0]}
    // -------------------------------------------------------------------------
    localparam logic [11:0] TX_CAPACITY = 12'd2040;
    localparam logic [31:0] MAGIC_ID    = 32'h5A44_4A54;

    logic        ctrl_clr;
    logic        av_tx_write_hit;
    logic        tx_full;
    logic [7:0]  tx_wr_byte;

    // 2048 x 8 BRAM TX FIFO (inferred as M20K) + 1-byte FWFT prefetch stage
    (* ramstyle = "no_rw_check" *)
    logic [7:0]  tx_ram [0:2047];
    logic [10:0] tx_wptr, tx_rptr;
    logic [11:0] tx_ram_count;
    logic [7:0]  tx_ram_q;
    logic        tx_ram_do_wr, tx_ram_do_rd;
    logic        tx_ram_rd_pending, tx_head_valid;
    logic [7:0]  tx_head_byte;
    logic        tx_pop, tx_busy_w;

    assign tx_full         = (tx_ram_count >= TX_CAPACITY);
    assign av_waitrequest  = av_write && !av_address[15] && tx_full;
    assign ctrl_clr        = av_write && !av_waitrequest && (av_address[15:0] == 16'h8008) && av_writedata[0];
    assign av_tx_write_hit = av_write && !av_address[15] && !av_waitrequest;
    assign tx_ram_do_wr    = !ctrl_clr && av_tx_write_hit;
    assign tx_ram_do_rd    = !ctrl_clr && !tx_head_valid && !tx_ram_rd_pending && (tx_ram_count != 12'd0);

    always_comb begin
        unique case (av_byteenable)
            4'b0010: tx_wr_byte = av_writedata[15:8];
            4'b0100: tx_wr_byte = av_writedata[23:16];
            4'b1000: tx_wr_byte = av_writedata[31:24];
            default: tx_wr_byte = av_writedata[7:0];
        endcase
    end

    always_ff @(posedge clk) begin
        if (tx_ram_do_wr) begin
            tx_ram[tx_wptr] <= tx_wr_byte;
        end
    end

    always_ff @(posedge clk) begin
        if (tx_ram_do_rd) begin
            tx_ram_q <= tx_ram[tx_rptr];
        end
    end

    always_ff @(posedge clk) begin
        if (~rstn) begin
            tx_wptr           <= 11'd0;
            tx_rptr           <= 11'd0;
            tx_ram_count      <= 12'd0;
            tx_ram_rd_pending <= 1'b0;
            tx_head_valid     <= 1'b0;
            tx_head_byte      <= 8'd0;
        end else if (ctrl_clr) begin
            tx_wptr           <= 11'd0;
            tx_rptr           <= 11'd0;
            tx_ram_count      <= 12'd0;
            tx_ram_rd_pending <= 1'b0;
            tx_head_valid     <= 1'b0;
            tx_head_byte      <= 8'd0;
        end else begin
            if (tx_ram_do_wr) begin
                tx_wptr <= tx_wptr + 11'd1;
            end
            if (tx_ram_do_rd) begin
                tx_rptr <= tx_rptr + 11'd1;
            end

            tx_ram_count <= tx_ram_count
                          + (tx_ram_do_wr ? 12'd1 : 12'd0)
                          - (tx_ram_do_rd ? 12'd1 : 12'd0);

            if (tx_ram_rd_pending) begin
                tx_head_byte      <= tx_ram_q;
                tx_head_valid     <= 1'b1;
                tx_ram_rd_pending <= 1'b0;
            end else begin
                tx_ram_rd_pending <= tx_ram_do_rd;
                if (tx_pop) begin
                    tx_head_valid <= 1'b0;
                end
            end
        end
    end

    uart_tx u_jtag_tx (
        .clk      (clk),
        .rstn     (rstn),
        .tx_en    (1'b1),
        .baud_div (BAUD_DIV),
        .tx_start (tx_head_valid),
        .tx_data  (tx_head_byte),
        .tx_pop   (tx_pop),
        .tx_busy  (tx_busy_w),
        .tx_line  (soc_uart_rx)
    );

    // -------------------------------------------------------------------------
    // RX Path: soc_uart_tx -> uart_rx -> 64-byte register FIFO -> Avalon Reads
    // -------------------------------------------------------------------------
    logic [7:0] rx_byte_w;
    logic       rx_valid_w, rx_ferr_w;

    // soc_uart_tx is synchronous to clk; use loopback_en path to avoid false intra-clock CDC alerts
    uart_rx u_jtag_rx (
        .clk         (clk),
        .rstn        (rstn),
        .rx_en       (1'b1),
        .rx_clr      (ctrl_clr),
        .loopback_en (1'b1),
        .tx_loop_in  (soc_uart_tx),
        .uart_rx_pin (1'b1),
        .baud_div    (BAUD_DIV),
        .rx_data     (rx_byte_w),
        .rx_valid    (rx_valid_w),
        .frame_err   (rx_ferr_w),
        .rx_busy     ()
    );

    logic [7:0] rx_mem [0:63];
    logic [5:0] rx_wptr, rx_rptr;
    logic [6:0] rx_count;
    logic [7:0] rx_head_byte;
    logic       av_rx_read_hit, av_rx_pop, rx_do_push;
    logic       rx_overrun_r, rx_ferr_r;

    assign rx_head_byte   = rx_mem[rx_rptr];
    assign av_rx_read_hit = av_read && !av_waitrequest && (av_address[15:12] == 4'h9);
    assign av_rx_pop      = !ctrl_clr && av_rx_read_hit && (rx_count != 7'd0);
    assign rx_do_push     = !ctrl_clr && rx_valid_w && ((rx_count < 7'd64) || av_rx_pop);

    always_ff @(posedge clk) begin
        if (~rstn) begin
            rx_wptr      <= 6'd0;
            rx_rptr      <= 6'd0;
            rx_count     <= 7'd0;
            rx_overrun_r <= 1'b0;
            rx_ferr_r    <= 1'b0;
            for (int i = 0; i < 64; i++) begin
                rx_mem[i] <= 8'd0;
            end
        end else if (ctrl_clr) begin
            rx_wptr      <= 6'd0;
            rx_rptr      <= 6'd0;
            rx_count     <= 7'd0;
            rx_overrun_r <= 1'b0;
            rx_ferr_r    <= 1'b0;
        end else begin
            if (rx_do_push) begin
                rx_mem[rx_wptr] <= rx_byte_w;
                rx_wptr         <= rx_wptr + 6'd1;
            end
            if (av_rx_pop) begin
                rx_rptr <= rx_rptr + 6'd1;
            end
            rx_count <= rx_count
                      + (rx_do_push ? 7'd1 : 7'd0)
                      - (av_rx_pop  ? 7'd1 : 7'd0);

            if (rx_valid_w && (rx_count == 7'd64) && !av_rx_pop) begin
                rx_overrun_r <= 1'b1;
            end
            if (rx_ferr_w) begin
                rx_ferr_r <= 1'b1;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Avalon-MM Read Response
    // -------------------------------------------------------------------------
    logic [15:0] tx_free;
    assign tx_free = (tx_ram_count >= TX_CAPACITY)
                   ? 16'd0
                   : (16'd2040 - {4'd0, tx_ram_count});

    always_ff @(posedge clk) begin
        if (~rstn) begin
            av_readdata      <= 32'd0;
            av_readdatavalid <= 1'b0;
        end else begin
            av_readdatavalid <= av_read && !av_waitrequest;
            if (av_read && !av_waitrequest) begin
                if (av_address[15:12] == 4'h9) begin
                    av_readdata <= {23'd0, (rx_count != 7'd0), rx_head_byte};
                end else if (av_address[15:0] == 16'h8000) begin
                    av_readdata <= {tx_free, 1'b0, rx_count, 5'd0, tx_busy_w, rx_overrun_r, rx_ferr_r};
                end else if (av_address[15:0] == 16'h8004) begin
                    av_readdata <= MAGIC_ID;
                end else begin
                    av_readdata <= 32'd0;
                end
            end
        end
    end

endmodule
