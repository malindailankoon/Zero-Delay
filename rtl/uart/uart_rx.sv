module uart_rx (
    input  logic        clk,
    input  logic        rstn,
    input  logic        rx_en,
    input  logic        rx_clr,       // Clears RX FSM safely without disturbing rx_prev edge tracker
    input  logic        loopback_en,
    input  logic        tx_loop_in,
    input  logic        uart_rx_pin,
    input  logic [15:0] baud_div,     // cycles_per_bit - 1 (0 clamped to 1)
    output logic [7:0]  rx_data,
    output logic        rx_valid,     // 1-cycle pulse on valid stop bit
    output logic        frame_err,    // 1-cycle pulse if stop bit samples 0
    output logic        rx_busy
);

    typedef enum logic [1:0] {
        RX_IDLE,
        RX_START,
        RX_DATA,
        RX_STOP
    } rx_state_t;

    rx_state_t state;

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic rx_sync1, rx_sync2;

    logic        rx_in, rx_prev, rx_fall;
    logic [7:0]  rx_shift;
    logic [15:0] baud_cnt;
    logic [2:0]  bit_idx;
    logic [15:0] eff_div, half_div;

    assign eff_div  = (baud_div == 16'd0) ? 16'd1 : baud_div;
    assign half_div = (eff_div >= 16'd2) ? (16'(eff_div >> 1) - 16'd1) : 16'd0;
    assign rx_busy  = (state != RX_IDLE);

    // 2-FF CDC synchronizer (reset to idle-high mark to avoid false reset-exit start bit)
    always_ff @(posedge clk) begin
        if (~rstn) begin
            rx_sync1 <= 1'b1;
            rx_sync2 <= 1'b1;
        end else begin
            rx_sync1 <= uart_rx_pin;
            rx_sync2 <= rx_sync1;
        end
    end

    assign rx_in   = loopback_en ? tx_loop_in : rx_sync2;
    assign rx_fall = rx_prev && !rx_in;

    // Continuous edge tracker so rx_clr mid-frame never fabricates a false falling edge
    always_ff @(posedge clk) begin
        if (~rstn) begin
            rx_prev <= 1'b1;
        end else begin
            rx_prev <= rx_in;
        end
    end

    always_ff @(posedge clk) begin
        if (~rstn) begin
            state     <= RX_IDLE;
            rx_shift  <= 8'd0;
            rx_data   <= 8'd0;
            rx_valid  <= 1'b0;
            frame_err <= 1'b0;
            baud_cnt  <= 16'd0;
            bit_idx   <= 3'd0;
        end else begin
            rx_valid  <= 1'b0;
            frame_err <= 1'b0;

            if (rx_clr) begin
                state    <= RX_IDLE;
                baud_cnt <= 16'd0;
                bit_idx  <= 3'd0;
            end else begin
                case (state)
                    RX_IDLE: begin
                        if (rx_en && rx_fall) begin
                            baud_cnt <= half_div;
                            bit_idx  <= 3'd0;
                            state    <= RX_START;
                        end
                    end

                    RX_START: begin
                        if (baud_cnt == 16'd0) begin
                            if (!rx_in) begin
                                baud_cnt <= eff_div;
                                bit_idx  <= 3'd0;
                                state    <= RX_DATA;
                            end else begin
                                state <= RX_IDLE; // Reject narrow noise glitch on start bit
                            end
                        end else begin
                            baud_cnt <= baud_cnt - 16'd1;
                        end
                    end

                    RX_DATA: begin
                        if (baud_cnt == 16'd0) begin
                            rx_shift <= {rx_in, rx_shift[7:1]};
                            baud_cnt <= eff_div;
                            if (bit_idx == 3'd7) begin
                                state <= RX_STOP;
                            end else begin
                                bit_idx <= bit_idx + 3'd1;
                            end
                        end else begin
                            baud_cnt <= baud_cnt - 16'd1;
                        end
                    end

                    RX_STOP: begin
                        if (baud_cnt == 16'd0) begin
                            if (rx_in) begin
                                rx_data  <= rx_shift;
                                rx_valid <= 1'b1;
                            end else begin
                                frame_err <= 1'b1;
                            end
                            state <= RX_IDLE;
                        end else begin
                            baud_cnt <= baud_cnt - 16'd1;
                        end
                    end

                    default: begin
                        state <= RX_IDLE;
                    end
                endcase
            end
        end
    end

endmodule
