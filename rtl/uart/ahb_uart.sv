module ahb_uart import ahb_pkg::*; #(
    parameter logic [15:0] DEFAULT_BAUD_DIV = 16'd433 // 115,200 baud @ 50 MHz (cycles_per_bit - 1)
) (
    input  logic clk,
    input  logic rstn,

    ahb_if.slave uart,

    input  logic uart_rx,
    output logic uart_tx,
    output logic uart_irq
);

    // -------------------------------------------------------------------------
    // 1. AHB-Lite Address/Write Qualification
    // -------------------------------------------------------------------------
    logic        valid_trans, valid_write, valid_read;
    logic [11:0] reg_addr;
    logic        reg_hwrite;

    assign uart.hready = 1'b1;
    assign uart.hresp  = 1'b0;

    assign valid_trans = uart.hsel && ((uart.htrans == NONSEQ) || (uart.htrans == SEQ));
    assign valid_write = valid_trans && uart.hwrite;
    assign valid_read  = valid_trans && !uart.hwrite;

    always_ff @(posedge clk) begin
        if (~rstn) begin
            reg_addr   <= 12'd0;
            reg_hwrite <= 1'b0;
        end else if (valid_write) begin
            reg_addr   <= uart.haddr[11:0];
            reg_hwrite <= 1'b1;
        end else begin
            reg_addr   <= 12'd0;
            reg_hwrite <= 1'b0;
        end
    end

    // -------------------------------------------------------------------------
    // 2. Configuration, W1P Clears & Sticky W1C Error Flags
    // -------------------------------------------------------------------------
    logic        tx_en, rx_en, rx_irq_en, tx_empty_irq_en, loopback_en;
    logic [7:0]  rx_thresh;
    logic [15:0] baud_div;

    logic        next_tx_en, next_rx_en, next_rx_irq_en, next_tx_empty_irq_en, next_loopback_en;
    logic [7:0]  next_rx_thresh;
    logic [15:0] next_baud_div;

    logic        rx_fifo_clr, tx_fifo_clr;
    logic        w1c_overrun, w1c_frame;
    logic        rx_overrun_r, frame_err_r;
    logic        next_rx_overrun, next_frame_err;
    logic        rx_overrun_pulse, frame_err_pulse;

    assign rx_fifo_clr = reg_hwrite && (reg_addr == UART_CTRL[11:0]) && uart.hwdata[5];
    assign tx_fifo_clr = reg_hwrite && (reg_addr == UART_CTRL[11:0]) && uart.hwdata[6];
    assign w1c_overrun = reg_hwrite && (reg_addr == UART_STATUS[11:0]) && uart.hwdata[5];
    assign w1c_frame   = reg_hwrite && (reg_addr == UART_STATUS[11:0]) && uart.hwdata[6];

    always_comb begin
        next_tx_en           = tx_en;
        next_rx_en           = rx_en;
        next_rx_irq_en       = rx_irq_en;
        next_tx_empty_irq_en = tx_empty_irq_en;
        next_loopback_en     = loopback_en;
        next_rx_thresh       = rx_thresh;
        next_baud_div        = baud_div;

        if (reg_hwrite) begin
            case (reg_addr)
                UART_CTRL[11:0]: begin
                    next_tx_en           = uart.hwdata[0];
                    next_rx_en           = uart.hwdata[1];
                    next_rx_irq_en       = uart.hwdata[2];
                    next_tx_empty_irq_en = uart.hwdata[3];
                    next_loopback_en     = uart.hwdata[4];
                    next_rx_thresh       = uart.hwdata[15:8];
                end
                UART_BAUD[11:0]: begin
                    next_baud_div        = uart.hwdata[15:0];
                end
                default: ;
            endcase
        end

        if (rx_fifo_clr) begin
            next_rx_overrun = 1'b0;
            next_frame_err  = 1'b0;
        end else begin
            next_rx_overrun = (rx_overrun_r && !w1c_overrun) || rx_overrun_pulse;
            next_frame_err  = (frame_err_r  && !w1c_frame)   || frame_err_pulse;
        end
    end

    always_ff @(posedge clk) begin
        if (~rstn) begin
            tx_en           <= 1'b1;
            rx_en           <= 1'b1;
            rx_irq_en       <= 1'b0;
            tx_empty_irq_en <= 1'b0;
            loopback_en     <= 1'b0;
            rx_thresh       <= 8'd1;
            baud_div        <= DEFAULT_BAUD_DIV;
            rx_overrun_r    <= 1'b0;
            frame_err_r     <= 1'b0;
        end else begin
            tx_en           <= next_tx_en;
            rx_en           <= next_rx_en;
            rx_irq_en       <= next_rx_irq_en;
            tx_empty_irq_en <= next_tx_empty_irq_en;
            loopback_en     <= next_loopback_en;
            rx_thresh       <= next_rx_thresh;
            baud_div        <= next_baud_div;
            rx_overrun_r    <= next_rx_overrun;
            frame_err_r     <= next_frame_err;
        end
    end

    // -------------------------------------------------------------------------
    // 3. 16-Byte TX Circular FIFO
    // -------------------------------------------------------------------------
    logic [7:0] tx_mem [0:15];
    logic [3:0] tx_wr_ptr, tx_rd_ptr;
    logic [4:0] tx_count, next_tx_count;
    logic       tx_empty, tx_full;
    logic [7:0] tx_head;
    logic       tx_pop, tx_busy, tx_line;
    logic       tx_push_req, tx_can_push, tx_do_push, tx_do_pop;

    assign tx_empty = (tx_count == 5'd0);
    assign tx_full  = (tx_count == 5'd16);
    assign tx_head  = tx_mem[tx_rd_ptr];

    assign tx_push_req   = reg_hwrite && (reg_addr == UART_DATA[11:0]);
    assign tx_can_push   = !tx_full || tx_pop;
    assign tx_do_push    = !tx_fifo_clr && tx_push_req && tx_can_push;
    assign tx_do_pop     = !tx_fifo_clr && tx_pop;
    assign next_tx_count = tx_fifo_clr ? 5'd0 : (tx_count + {4'd0, tx_do_push} - {4'd0, tx_do_pop});

    always_ff @(posedge clk) begin
        if (tx_do_push) begin
            tx_mem[tx_wr_ptr] <= uart.hwdata[7:0];
        end
    end

    always_ff @(posedge clk) begin
        if (~rstn || tx_fifo_clr) begin
            tx_wr_ptr <= 4'd0;
            tx_rd_ptr <= 4'd0;
            tx_count  <= 5'd0;
        end else begin
            tx_wr_ptr <= tx_wr_ptr + {3'd0, tx_do_push};
            tx_rd_ptr <= tx_rd_ptr + {3'd0, tx_do_pop};
            tx_count  <= next_tx_count;
        end
    end

    // -------------------------------------------------------------------------
    // 4. Serial Physical Layer (TX/RX) & 4-Bank 64-Byte RX FIFO
    // -------------------------------------------------------------------------
    logic [7:0]  rx_byte_in;
    logic        rx_byte_valid, rx_busy;
    logic        rx_pop1, rx_pop4;
    logic [7:0]  rx_rd_byte;
    logic [31:0] rx_rd_word;
    logic [6:0]  rx_count;
    logic        rx_empty, rx_full, rx_word_ready, rx_pushed, rx_popped;

    uart_tx u_tx (
        .clk      (clk),
        .rstn     (rstn),
        .tx_en    (tx_en),
        .baud_div (baud_div),
        .tx_start (!tx_empty && !tx_fifo_clr),
        .tx_data  (tx_head),
        .tx_pop   (tx_pop),
        .tx_busy  (tx_busy),
        .tx_line  (tx_line)
    );
    assign uart_tx = tx_line;

    uart_rx u_rx (
        .clk         (clk),
        .rstn        (rstn),
        .rx_en       (rx_en),
        .rx_clr      (rx_fifo_clr),
        .loopback_en (loopback_en),
        .tx_loop_in  (tx_line),
        .uart_rx_pin (uart_rx),
        .baud_div    (baud_div),
        .rx_data     (rx_byte_in),
        .rx_valid    (rx_byte_valid),
        .frame_err   (frame_err_pulse),
        .rx_busy     (rx_busy)
    );

    assign rx_pop1 = valid_read && (uart.haddr[11:0] == UART_DATA[11:0]);
    assign rx_pop4 = valid_read && (uart.haddr[11:0] == UART_RX32[11:0]);

    uart_rx_fifo u_rx_fifo (
        .clk           (clk),
        .rstn          (rstn),
        .clr           (rx_fifo_clr),
        .push          (rx_byte_valid),
        .push_data     (rx_byte_in),
        .pop1          (rx_pop1),
        .pop4          (rx_pop4),
        .rd_byte       (rx_rd_byte),
        .rd_word       (rx_rd_word),
        .rx_count      (rx_count),
        .rx_empty      (rx_empty),
        .rx_full       (rx_full),
        .rx_word_ready (rx_word_ready),
        .rx_pushed     (rx_pushed),
        .rx_popped     (rx_popped),
        .overrun       (rx_overrun_pulse)
    );

    // -------------------------------------------------------------------------
    // 5. 20-Bit-Time RX Idle-Timeout Timer & Level-Sensitive Interrupt
    // -------------------------------------------------------------------------
    logic [15:0] eff_div, idle_baud_cnt;
    logic [4:0]  idle_bit_cnt;
    logic        rx_idle_to;
    logic [6:0]  eff_thresh;
    logic        rx_irq_cond;

    assign eff_div = (baud_div == 16'd0) ? 16'd1 : baud_div;

    always_ff @(posedge clk) begin
        if (~rstn || rx_fifo_clr || rx_empty || rx_pushed || rx_popped || rx_busy) begin
            idle_baud_cnt <= eff_div;
            idle_bit_cnt  <= 5'd0;
            rx_idle_to    <= 1'b0;
        end else if (!rx_idle_to) begin
            if (idle_baud_cnt == 16'd0) begin
                idle_baud_cnt <= eff_div;
                if (idle_bit_cnt == 5'd19) begin
                    rx_idle_to <= 1'b1;
                end else begin
                    idle_bit_cnt <= idle_bit_cnt + 5'd1;
                end
            end else begin
                idle_baud_cnt <= idle_baud_cnt - 16'd1;
            end
        end
    end

    always_comb begin
        if (rx_thresh == 8'd0) begin
            eff_thresh = 7'd1;
        end else if (rx_thresh > 8'd64) begin
            eff_thresh = 7'd64;
        end else begin
            eff_thresh = rx_thresh[6:0];
        end
    end

    assign rx_irq_cond = (rx_count >= eff_thresh) || rx_idle_to || frame_err_r || rx_overrun_r;
    assign uart_irq    = (rx_irq_en && rx_irq_cond) || (tx_empty_irq_en && tx_empty);

    // -------------------------------------------------------------------------
    // 6. Registered AHB Read Data Mux (Latched at End of Address Phase)
    // -------------------------------------------------------------------------
    logic        status_rx_empty, status_rx_full, status_rx_word_ready;
    logic        status_rx_busy, status_rx_idle_to;
    logic [6:0]  status_rx_count;

    assign status_rx_empty      = rx_fifo_clr ? 1'b1 : rx_empty;
    assign status_rx_full       = rx_fifo_clr ? 1'b0 : rx_full;
    assign status_rx_word_ready = rx_fifo_clr ? 1'b0 : rx_word_ready;
    assign status_rx_count      = rx_fifo_clr ? 7'd0 : rx_count;
    assign status_rx_busy       = rx_fifo_clr ? 1'b0 : rx_busy;
    assign status_rx_idle_to    = rx_fifo_clr ? 1'b0 : rx_idle_to;

    always_ff @(posedge clk) begin
        if (~rstn) begin
            uart.hrdata <= 32'd0;
        end else if (valid_read) begin
            unique case (uart.haddr[11:0])
                UART_DATA[11:0]: begin
                    uart.hrdata <= (!rx_fifo_clr && !rx_empty) ? {23'd0, 1'b1, rx_rd_byte} : 32'd0;
                end
                UART_STATUS[11:0]: begin
                    uart.hrdata <= {
                        6'd0,
                        status_rx_idle_to,
                        status_rx_busy,
                        {3'd0, next_tx_count},
                        {1'b0, status_rx_count},
                        status_rx_word_ready,
                        next_frame_err,
                        next_rx_overrun,
                        tx_busy,
                        status_rx_full,
                        status_rx_empty,
                        (next_tx_count == 5'd0),
                        (next_tx_count == 5'd16)
                    };
                end
                UART_CTRL[11:0]: begin
                    uart.hrdata <= {
                        16'd0,
                        next_rx_thresh,
                        3'd0,
                        next_loopback_en,
                        next_tx_empty_irq_en,
                        next_rx_irq_en,
                        next_rx_en,
                        next_tx_en
                    };
                end
                UART_BAUD[11:0]: begin
                    uart.hrdata <= {16'd0, next_baud_div};
                end
                UART_RX32[11:0]: begin
                    uart.hrdata <= (!rx_fifo_clr && rx_word_ready) ? rx_rd_word : 32'd0;
                end
                default: begin
                    uart.hrdata <= 32'd0;
                end
            endcase
        end
    end

endmodule
