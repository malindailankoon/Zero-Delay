module uart_tx (
    input  logic        clk,
    input  logic        rstn,
    input  logic        tx_en,
    input  logic [15:0] baud_div, // cycles_per_bit - 1 (0 clamped to 1)
    input  logic        tx_start, // High when TX FIFO has at least one byte
    input  logic [7:0]  tx_data,  // Head byte from TX FIFO
    output logic        tx_pop,   // 1-cycle pop strobe to TX FIFO on transfer start
    output logic        tx_busy,
    output logic        tx_line
);

    typedef enum logic [1:0] {
        TX_IDLE,
        TX_START,
        TX_DATA,
        TX_STOP
    } tx_state_t;

    tx_state_t   state;
    logic [7:0]  tx_shift;
    logic [15:0] baud_cnt;
    logic [2:0]  bit_idx;
    logic [15:0] eff_div;

    assign eff_div = (baud_div == 16'd0) ? 16'd1 : baud_div;
    assign tx_busy = (state != TX_IDLE);
    assign tx_pop  = tx_en && tx_start && ((state == TX_IDLE) || ((state == TX_STOP) && (baud_cnt == 16'd0)));

    always_ff @(posedge clk) begin
        if (~rstn) begin
            state    <= TX_IDLE;
            tx_line  <= 1'b1;
            tx_shift <= 8'd0;
            baud_cnt <= 16'd0;
            bit_idx  <= 3'd0;
        end else begin
            case (state)
                TX_IDLE: begin
                    tx_line <= 1'b1;
                    if (tx_en && tx_start) begin
                        tx_shift <= tx_data;
                        tx_line  <= 1'b0;
                        baud_cnt <= eff_div;
                        bit_idx  <= 3'd0;
                        state    <= TX_START;
                    end
                end

                TX_START: begin
                    if (baud_cnt == 16'd0) begin
                        tx_line  <= tx_shift[0];
                        tx_shift <= {1'b0, tx_shift[7:1]};
                        baud_cnt <= eff_div;
                        bit_idx  <= 3'd0;
                        state    <= TX_DATA;
                    end else begin
                        baud_cnt <= baud_cnt - 16'd1;
                    end
                end

                TX_DATA: begin
                    if (baud_cnt == 16'd0) begin
                        if (bit_idx == 3'd7) begin
                            tx_line  <= 1'b1;
                            baud_cnt <= eff_div;
                            state    <= TX_STOP;
                        end else begin
                            tx_line  <= tx_shift[0];
                            tx_shift <= {1'b0, tx_shift[7:1]};
                            bit_idx  <= bit_idx + 3'd1;
                            baud_cnt <= eff_div;
                        end
                    end else begin
                        baud_cnt <= baud_cnt - 16'd1;
                    end
                end

                TX_STOP: begin
                    if (baud_cnt == 16'd0) begin
                        if (tx_en && tx_start) begin
                            tx_shift <= tx_data;
                            tx_line  <= 1'b0;
                            baud_cnt <= eff_div;
                            bit_idx  <= 3'd0;
                            state    <= TX_START;
                        end else begin
                            tx_line <= 1'b1;
                            state   <= TX_IDLE;
                        end
                    end else begin
                        baud_cnt <= baud_cnt - 16'd1;
                    end
                end

                default: begin
                    state   <= TX_IDLE;
                    tx_line <= 1'b1;
                end
            endcase
        end
    end

endmodule
