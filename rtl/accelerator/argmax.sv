module argmax (
    input  logic         clk,
    input  logic         rstn,
    input  logic [239:0] scores,       // 10 x 24-bit signed scores from fc_layer
    input  logic         scores_valid, // Connects to fc_done
    output logic [3:0]   digit_out,    // Predicted MNIST digit (0..9)
    output logic         infer_done    // 1-cycle pulse when digit_out updates
);

    // Unpack 10 x 24-bit signed scores for parallel pairwise tree comparison
    logic signed [23:0] s [0:9];
    genvar g;
    generate
        for (g = 0; g < 10; g++) begin : gen_unpack
            assign s[g] = $signed(scores[24*g +: 24]);
        end
    endgenerate

    // 4-stage pipelined binary comparator tree (1 comparator + 2:1 mux per stage)
    // Lower index ALWAYS resides on the left branch; strict '>' preserves torch.argmax tie-breaking.
    logic signed [23:0] v1 [0:4];
    logic        [3:0]  i1 [0:4];
    logic               valid1;

    logic signed [23:0] v2 [0:2];
    logic        [3:0]  i2 [0:2];
    logic               valid2;

    logic signed [23:0] v3 [0:1];
    logic        [3:0]  i3 [0:1];
    logic               valid3;

    // Free-running data registers for high FPGA f_max; valid chain carries reset safety
    always_ff @(posedge clk) begin
        // Stage 1: 5 parallel pairs (0,1), (2,3), (4,5), (6,7), (8,9)
        for (int p = 0; p < 5; p++) begin
            if (s[2*p + 1] > s[2*p]) begin
                v1[p] <= s[2*p + 1];
                i1[p] <= 4'(2*p + 1);
            end else begin
                v1[p] <= s[2*p];
                i1[p] <= 4'(2*p);
            end
        end

        // Stage 2: (0..1 vs 2..3), (4..5 vs 6..7), pass-through (8..9)
        if (v1[1] > v1[0]) begin
            v2[0] <= v1[1];
            i2[0] <= i1[1];
        end else begin
            v2[0] <= v1[0];
            i2[0] <= i1[0];
        end

        if (v1[3] > v1[2]) begin
            v2[1] <= v1[3];
            i2[1] <= i1[3];
        end else begin
            v2[1] <= v1[2];
            i2[1] <= i1[2];
        end

        v2[2] <= v1[4];
        i2[2] <= i1[4];

        // Stage 3: (0..3 vs 4..7), pass-through (8..9)
        if (v2[1] > v2[0]) begin
            v3[0] <= v2[1];
            i3[0] <= i2[1];
        end else begin
            v3[0] <= v2[0];
            i3[0] <= i2[0];
        end

        v3[1] <= v2[2];
        i3[1] <= i2[2];
    end

    // Stage 1..4 valid pipeline + final output comparison (Stage 4: 0..7 vs 8..9)
    always_ff @(posedge clk) begin
        if (~rstn) begin
            valid1     <= 1'b0;
            valid2     <= 1'b0;
            valid3     <= 1'b0;
            digit_out  <= 4'd0;
            infer_done <= 1'b0;
        end else begin
            valid1     <= scores_valid;
            valid2     <= valid1;
            valid3     <= valid2;
            infer_done <= valid3;

            if (valid3) begin
                digit_out <= (v3[1] > v3[0]) ? i3[1] : i3[0];
            end
        end
    end

endmodule
