module fc_layer #(
    parameter bit INIT_FROM_FILE = 1'b1,
    parameter     FC_FILE        = "fc_weights.hex"
) (
    input  logic         clk,
    input  logic         rstn,

    // Weight pre-load interface (from ahb_cnn_dma, 3380 x 32-bit words)
    input  logic [31:0]  wei_data,
    input  logic         wei_valid,
    input  logic         wei_load_rst,
    output logic         wei_load_done,

    // Streaming pooled feature input (from max_pool, 169 x 64-bit vectors)
    input  logic [63:0]  pool_out,
    input  logic         pool_valid,
    input  logic         pool_done,

    // Output scores (10 x 24-bit signed, class k at scores[24*k +: 24])
    output logic [239:0] scores,
    output logic         fc_done
);

    // -------------------------------------------------------------------------
    // 1. Banked Weight BRAM: 20 banks x (169 x 32-bit) = 169 x 640-bit
    //    Allows 32-bit sequential DMA writes and 640-bit 1-cycle inference reads.
    // -------------------------------------------------------------------------
    logic [4:0]   wr_bank;
    logic [7:0]   wr_row;
    logic [7:0]   step_idx;
    logic [639:0] weights_row;

    genvar b;
    generate
        for (b = 0; b < 20; b++) begin : gen_wei_bank
            logic [31:0] bank_rdata;
`ifdef ZERO_DELAY_CYCLONE_IV
            // Quartus Lite 21.1 does not infer these generated weight banks
            // reliably. One synchronous-read M9K per bank preserves latency.
            altsyncram #(
                .intended_device_family ("Cyclone IV E"),
                .operation_mode ("DUAL_PORT"),
                .ram_block_type ("M9K"),
                .width_a (32), .widthad_a (8), .numwords_a (169),
                .width_b (32), .widthad_b (8), .numwords_b (169),
                .width_byteena_a (1),
                .address_reg_b ("CLOCK0"),
                .rdcontrol_reg_b ("CLOCK0"),
                .outdata_reg_b ("UNREGISTERED"),
                .read_during_write_mode_mixed_ports ("DONT_CARE"),
                .power_up_uninitialized ("TRUE")
            ) u_weights (
                .clock0 (clk), .clock1 (1'b1),
                .clocken0 (1'b1), .clocken1 (1'b1),
                .clocken2 (1'b1), .clocken3 (1'b1),
                .aclr0 (1'b0), .aclr1 (1'b0),
                .address_a (wr_row), .address_b (step_idx),
                .addressstall_a (1'b0), .addressstall_b (1'b0),
                .data_a (wei_data), .data_b (32'd0),
                .wren_a (wei_valid && (wr_bank == 5'(b))), .wren_b (1'b0),
                .rden_a (1'b1), .rden_b (pool_valid),
                .byteena_a (1'b1), .byteena_b (1'b1),
                .q_a (), .q_b (bank_rdata), .eccstatus ()
            );
`else
            (* ram_style = "block", ramstyle = "no_rw_check" *) logic [31:0] mem [0:168];

// synthesis translate_off
`ifndef SYNTHESIS
`ifndef ALTERA_RESERVED_QIS
            if (INIT_FROM_FILE) begin : gen_init
                initial begin
                    logic [639:0] init_rows [0:168];
                    $readmemh(FC_FILE, init_rows);
                    for (int r = 0; r < 169; r++) begin
                        mem[r] = init_rows[r][32*b +: 32];
                    end
                end
            end
`endif
`endif
// synthesis translate_on

            // Split write/read blocks match Intel Simple Dual-Port M10K/M20K inference template
            // (write uses always @(posedge clk) so simulation $readmemh initial block complies with IEEE 1800)
            always @(posedge clk) begin
                if (wei_valid && (wr_bank == 5'(b))) begin
                    mem[wr_row] <= wei_data;
                end
            end

            always_ff @(posedge clk) begin
                if (pool_valid) begin
                    bank_rdata <= mem[step_idx];
                end
            end
`endif

            assign weights_row[32*b +: 32] = bank_rdata;
        end
    endgenerate

    // DMA weight write address counters (20 words/row x 169 rows = 3380 words)
    always_ff @(posedge clk) begin
        if (~rstn || wei_load_rst) begin
            wr_bank       <= 5'd0;
            wr_row        <= 8'd0;
            wei_load_done <= 1'b0;
        end else if (wei_valid) begin
            if (wr_bank == 5'd19) begin
                wr_bank <= 5'd0;
                if (wr_row == 8'd168) begin
                    wr_row        <= 8'd0;
                    wei_load_done <= 1'b1;
                end else begin
                    wr_row <= wr_row + 8'd1;
                end
            end else begin
                wr_bank       <= wr_bank + 5'd1;
                wei_load_done <= 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // 2. Stage 1: Delay pool_out and control flags 1 cycle to match BRAM latency
    // -------------------------------------------------------------------------
    logic [63:0] pool_out_d1;
    logic        pool_valid_d1;
    logic        pool_done_d1;
    logic        first_step_d1;

    always_ff @(posedge clk) begin
        if (~rstn) begin
            step_idx      <= 8'd0;
            pool_out_d1   <= 64'd0;
            pool_valid_d1 <= 1'b0;
            pool_done_d1  <= 1'b0;
            first_step_d1 <= 1'b0;
        end else begin
            pool_valid_d1 <= pool_valid;
            pool_done_d1  <= pool_done;

            if (pool_valid) begin
                pool_out_d1   <= pool_out;
                first_step_d1 <= (step_idx == 8'd0);

                if (pool_done || (step_idx == 8'd168)) begin
                    step_idx <= 8'd0;
                end else begin
                    step_idx <= step_idx + 8'd1;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // 3. Stage 2: 80 Parallel Multipliers (uint8 x int8) -> DSP Output FFs
    //    (No reset/CE so Quartus packs prod_r directly into hard DSP registers)
    // -------------------------------------------------------------------------
    logic signed [16:0] prod_r [0:9][0:7];
    logic               pool_valid_d2;
    logic               pool_done_d2;
    logic               first_step_d2;

    always_ff @(posedge clk) begin
        for (int k = 0; k < 10; k++) begin
            for (int c = 0; c < 8; c++) begin
                // Zero-extend unsigned 8-bit activation to 9-bit signed so >=128 stays positive
                prod_r[k][c] <= $signed({1'b0, pool_out_d1[8*c +: 8]}) *
                                $signed(weights_row[8*(k*8 + c) +: 8]);
            end
        end
    end

    always_ff @(posedge clk) begin
        if (~rstn) begin
            pool_valid_d2 <= 1'b0;
            pool_done_d2  <= 1'b0;
            first_step_d2 <= 1'b0;
        end else begin
            pool_valid_d2 <= pool_valid_d1;
            pool_done_d2  <= pool_done_d1;
            first_step_d2 <= first_step_d1;
        end
    end

    // -------------------------------------------------------------------------
    // 4. Stage 3: Balanced 3-Level Binary Adder Tree -> Registered Class Sums
    // -------------------------------------------------------------------------
    logic signed [19:0] class_sum_next [0:9];
    logic signed [19:0] class_sum_r    [0:9];
    logic               pool_valid_d3;
    logic               pool_done_d3;
    logic               first_step_d3;

    always_comb begin
        logic signed [17:0] s01, s23, s45, s67;
        logic signed [18:0] s03, s47;

        for (int k = 0; k < 10; k++) begin
            s01 = $signed({prod_r[k][0][16], prod_r[k][0]}) + $signed({prod_r[k][1][16], prod_r[k][1]});
            s23 = $signed({prod_r[k][2][16], prod_r[k][2]}) + $signed({prod_r[k][3][16], prod_r[k][3]});
            s45 = $signed({prod_r[k][4][16], prod_r[k][4]}) + $signed({prod_r[k][5][16], prod_r[k][5]});
            s67 = $signed({prod_r[k][6][16], prod_r[k][6]}) + $signed({prod_r[k][7][16], prod_r[k][7]});

            s03 = $signed({s01[17], s01}) + $signed({s23[17], s23});
            s47 = $signed({s45[17], s45}) + $signed({s67[17], s67});

            class_sum_next[k] = $signed({s03[18], s03}) + $signed({s47[18], s47});
        end
    end

    always_ff @(posedge clk) begin
        for (int k = 0; k < 10; k++) begin
            class_sum_r[k] <= class_sum_next[k];
        end
    end

    always_ff @(posedge clk) begin
        if (~rstn) begin
            pool_valid_d3 <= 1'b0;
            pool_done_d3  <= 1'b0;
            first_step_d3 <= 1'b0;
        end else begin
            pool_valid_d3 <= pool_valid_d2;
            pool_done_d3  <= pool_done_d2;
            first_step_d3 <= first_step_d2;
        end
    end

    // -------------------------------------------------------------------------
    // 5. Stage 4: 10 x 24-bit Signed Accumulators
    // -------------------------------------------------------------------------
    logic signed [23:0] acc [0:9];

    always_ff @(posedge clk) begin
        logic signed [23:0] sum_ext;

        if (~rstn) begin
            fc_done <= 1'b0;
            for (int k = 0; k < 10; k++) begin
                acc[k] <= 24'sd0;
            end
        end else begin
            fc_done <= 1'b0;

            if (pool_valid_d3) begin
                fc_done <= pool_done_d3;
                for (int k = 0; k < 10; k++) begin
                    sum_ext = $signed({{4{class_sum_r[k][19]}}, class_sum_r[k]});
                    // On step 0 of a new image, overwrite previous score instead of adding
                    acc[k] <= first_step_d3 ? sum_ext : (acc[k] + sum_ext);
                end
            end
        end
    end

    // Pack the 10 signed 24-bit accumulators onto the flat output bus
    genvar k_out;
    generate
        for (k_out = 0; k_out < 10; k_out++) begin : gen_score_pack
            assign scores[24*k_out +: 24] = acc[k_out];
        end
    endgenerate

endmodule
