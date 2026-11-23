module max_pool (
    input  logic        clk,
    input  logic        rstn,
    input  logic [63:0] feat_out,   // 8 channels x 8-bit unsigned from conv_rom
    input  logic        rom_valid,
    input  logic        rom_done,
    output logic [63:0] pool_out,   // 8 channels x 8-bit unsigned pooled output
    output logic        pool_valid,
    output logic        pool_done
);

    // Stores running 2x2 maximums for each of the 13 horizontal pairs in a 26-wide row
    logic [63:0] row_buf [0:12];

    logic [4:0]  col;
    logic        odd_row;
    logic [3:0]  pair_idx;
    logic [63:0] max_vec;

    assign pair_idx = col[4:1]; // col / 2 -> 0..12

    // Shared 8-channel unsigned comparator: max(row_buf[pair_idx], feat_out)
    always_comb begin
        logic [7:0] buf_ch, in_ch;
        for (int c = 0; c < 8; c++) begin
            buf_ch = row_buf[pair_idx][8*c +: 8];
            in_ch  = feat_out[8*c +: 8];
            max_vec[8*c +: 8] = (in_ch > buf_ch) ? in_ch : buf_ch;
        end
    end

    always_ff @(posedge clk) begin
        if (~rstn) begin
            col        <= 5'd0;
            odd_row    <= 1'b0;
            pool_out   <= 64'd0;
            pool_valid <= 1'b0;
            pool_done  <= 1'b0;
            for (int i = 0; i < 13; i++) begin
                row_buf[i] <= 64'd0;
            end
        end else begin
            // Default single-cycle output strobes (deasserted when stalled or non-output cycles)
            pool_valid <= 1'b0;
            pool_done  <= 1'b0;

            if (rom_valid) begin
                // Advance (row, col) coordinates across the 26x26 feature map
                if (rom_done || (col == 5'd25)) begin
                    col     <= 5'd0;
                    odd_row <= rom_done ? 1'b0 : ~odd_row;
                end else begin
                    col <= col + 5'd1;
                end

                // Running 2x2 max across the 4 corners: (a, b) on even row, (c, d) on odd row
                if (!odd_row && !col[0]) begin
                    // Top-left (a): start a new 2x2 block in row_buf
                    row_buf[pair_idx] <= feat_out;
                end else if (odd_row && col[0]) begin
                    // Bottom-right (d): final corner, emit pooled result downstream
                    pool_out   <= max_vec;
                    pool_valid <= 1'b1;
                    pool_done  <= rom_done;
                end else begin
                    // Top-right (b) or bottom-left (c): fold into running max
                    row_buf[pair_idx] <= max_vec;
                end
            end
        end
    end

endmodule
