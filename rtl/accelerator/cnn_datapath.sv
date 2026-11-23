module cnn_datapath #(
    parameter bit INIT_FROM_FILE = 1'b1,
    parameter     ROM_FILE       = "conv_rom.hex",
    parameter     FC_FILE        = "fc_weights.hex"
) (
    input  logic         clk,
    input  logic         rstn,

    // 32-bit image word stream input (4 grayscale pixels/word, little-endian)
    input  logic [31:0]  data,
    input  logic         serialize,
    output logic         empty,
    output logic         bs_valid,

    // 32-bit FC weight preload input (3380 words)
    input  logic [31:0]  wei_data,
    input  logic         wei_valid,
    input  logic         wei_load_rst,
    output logic         wei_load_done,

    // Final inference result
    output logic [239:0] scores,
    output logic         fc_done,
    output logic [3:0]   digit_out,
    output logic         infer_done
);

    // Inter-stage streaming signals
    logic        bit_stream;
    logic [8:0]  window_bits;
    logic        window_valid, conv_done;
    logic [63:0] feat_out;
    logic        rom_valid, rom_done;
    logic [63:0] pool_out;
    logic        pool_valid, pool_done;

    serializer u_serializer (
        .clk        (clk),
        .rstn       (rstn),
        .data       (data),
        .serialize  (serialize),
        .bit_stream (bit_stream),
        .bs_valid   (bs_valid),
        .empty      (empty)
    );

    window u_window (
        .clk          (clk),
        .rstn         (rstn),
        .bit_stream   (bit_stream),
        .bs_valid     (bs_valid),
        .window       (window_bits),
        .window_valid (window_valid),
        .conv_done    (conv_done)
    );

    conv_rom #(
        .ROM_FILE (ROM_FILE)
    ) u_conv_rom (
        .clk          (clk),
        .rstn         (rstn),
        .window       (window_bits),
        .window_valid (window_valid),
        .conv_done    (conv_done),
        .feat_out     (feat_out),
        .rom_valid    (rom_valid),
        .rom_done     (rom_done)
    );

    max_pool u_max_pool (
        .clk        (clk),
        .rstn       (rstn),
        .feat_out   (feat_out),
        .rom_valid  (rom_valid),
        .rom_done   (rom_done),
        .pool_out   (pool_out),
        .pool_valid (pool_valid),
        .pool_done  (pool_done)
    );

    fc_layer #(
        .INIT_FROM_FILE (INIT_FROM_FILE),
        .FC_FILE        (FC_FILE)
    ) u_fc_layer (
        .clk           (clk),
        .rstn          (rstn),
        .wei_data      (wei_data),
        .wei_valid     (wei_valid),
        .wei_load_rst  (wei_load_rst),
        .wei_load_done (wei_load_done),
        .pool_out      (pool_out),
        .pool_valid    (pool_valid),
        .pool_done     (pool_done),
        .scores        (scores),
        .fc_done       (fc_done)
    );

    argmax u_argmax (
        .clk          (clk),
        .rstn         (rstn),
        .scores       (scores),
        .scores_valid (fc_done),
        .digit_out    (digit_out),
        .infer_done   (infer_done)
    );

endmodule
