module uart_rx_fifo (
    input  logic        clk,
    input  logic        rstn,
    input  logic        clr,
    input  logic        push,
    input  logic [7:0]  push_data,
    input  logic        pop1,
    input  logic        pop4,
    output logic [7:0]  rd_byte,
    output logic [31:0] rd_word,
    output logic [6:0]  rx_count,
    output logic        rx_empty,
    output logic        rx_full,
    output logic        rx_word_ready,
    output logic        rx_pushed,
    output logic        rx_popped,
    output logic        overrun
);

    // Four 16x8 interleaved banks enable single-cycle unaligned 4-byte reads with 1W+1R per bank
    logic [7:0] bank0 [0:15];
    logic [7:0] bank1 [0:15];
    logic [7:0] bank2 [0:15];
    logic [7:0] bank3 [0:15];

    logic [5:0] wr_ptr, rd_ptr;
    logic [6:0] count;

    logic [3:0] base, base_p1;
    logic [1:0] off;
    logic [3:0] row0, row1, row2, row3;
    logic [7:0] q0, q1, q2, q3;

    logic [2:0] pop_cnt;
    logic       can_push;
    logic       do_push;

    assign rx_count      = count;
    assign rx_empty      = (count == 7'd0);
    assign rx_full       = (count == 7'd64);
    assign rx_word_ready = (count >= 7'd4);

    // Interleaved bank row decode & 4-way byte rotate into little-endian rd_word
    always_comb begin
        base    = rd_ptr[5:2];
        base_p1 = rd_ptr[5:2] + 4'd1;
        off     = rd_ptr[1:0];

        row0 = (off == 2'd0) ? base : base_p1;
        row1 = (off <= 2'd1) ? base : base_p1;
        row2 = (off <= 2'd2) ? base : base_p1;
        row3 = base;

        q0 = bank0[row0];
        q1 = bank1[row1];
        q2 = bank2[row2];
        q3 = bank3[row3];

        case (off)
            2'd0:    rd_word = {q3, q2, q1, q0};
            2'd1:    rd_word = {q0, q3, q2, q1};
            2'd2:    rd_word = {q1, q0, q3, q2};
            default: rd_word = {q2, q1, q0, q3};
        endcase

        rd_byte = rd_word[7:0];
    end

    // Push/pop/overrun control (simultaneous push+pop on a full FIFO reuses the popped slot)
    always_comb begin
        if (!clr && pop4 && (count >= 7'd4)) begin
            pop_cnt = 3'd4;
        end else if (!clr && pop1 && (count >= 7'd1)) begin
            pop_cnt = 3'd1;
        end else begin
            pop_cnt = 3'd0;
        end

        can_push  = (count < 7'd64) || (pop_cnt != 3'd0);
        do_push   = !clr && push && can_push;
        overrun   = !clr && push && !can_push;
        rx_pushed = do_push;
        rx_popped = (pop_cnt != 3'd0);
    end

    always_ff @(posedge clk) begin
        if (do_push) begin
            case (wr_ptr[1:0])
                2'd0: bank0[wr_ptr[5:2]] <= push_data;
                2'd1: bank1[wr_ptr[5:2]] <= push_data;
                2'd2: bank2[wr_ptr[5:2]] <= push_data;
                2'd3: bank3[wr_ptr[5:2]] <= push_data;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (~rstn || clr) begin
            wr_ptr <= 6'd0;
            rd_ptr <= 6'd0;
            count  <= 7'd0;
        end else begin
            wr_ptr <= wr_ptr + {5'd0, do_push};
            rd_ptr <= rd_ptr + {3'd0, pop_cnt};
            count  <= count + {6'd0, do_push} - {4'd0, pop_cnt};
        end
    end

endmodule
