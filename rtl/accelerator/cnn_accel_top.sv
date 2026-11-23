module cnn_accel_top #(
    parameter bit INIT_FROM_FILE   = 1'b0,
    parameter bit SKIP_WEIGHT_LOAD = 1'b0,
    parameter     ROM_FILE         = "conv_rom.hex",
    parameter     FC_FILE          = "fc_weights.hex"
) (
    input  logic        clk,
    input  logic        rstn,

    // Interface to ahb_cnn_ctrl
    input  logic        start_r,
    input  logic        reset_r,
    output logic        busy_w,
    output logic        done_w,

    // Interface to ahb_cnn_dma
    input  logic [31:0] data,
    input  logic        data_valid,
    input  logic        dma_ready,
    output logic [31:0] rslt_data,
    output logic        rd_image,
    output logic        rd_weight,
    output logic        wrt_result
);

    logic        dp_rstn;
    logic [31:0] img_data, wei_data;
    logic        serialize, empty, bs_valid;
    logic        wei_valid, wei_load_rst, wei_load_done;
    logic [239:0] scores;
    logic        fc_done, infer_done;
    logic [3:0]  digit_out;

    // CNN controller FSM coordinating AHB DMA & streaming datapath
    cnn_controller #(
        .SKIP_WEIGHT_LOAD (SKIP_WEIGHT_LOAD)
    ) u_ctrl_fsm (
        .clk           (clk),
        .rstn          (rstn),
        .start_r       (start_r),
        .reset_r       (reset_r),
        .busy_w        (busy_w),
        .done_w        (done_w),
        .data          (data),
        .data_valid    (data_valid),
        .dma_ready     (dma_ready),
        .rslt_data     (rslt_data),
        .rd_image      (rd_image),
        .rd_weight     (rd_weight),
        .wrt_result    (wrt_result),
        .dp_rstn       (dp_rstn),
        .img_data      (img_data),
        .serialize     (serialize),
        .empty         (empty),
        .bs_valid      (bs_valid),
        .wei_data      (wei_data),
        .wei_valid     (wei_valid),
        .wei_load_rst  (wei_load_rst),
        .wei_load_done (wei_load_done),
        .digit_out     (digit_out),
        .infer_done    (infer_done)
    );

    cnn_datapath #(
        .INIT_FROM_FILE (INIT_FROM_FILE),
        .ROM_FILE       (ROM_FILE),
        .FC_FILE        (FC_FILE)
    ) u_datapath (
        .clk           (clk),
        .rstn          (dp_rstn),
        .data          (img_data),
        .serialize     (serialize),
        .empty         (empty),
        .wei_data      (wei_data),
        .wei_valid     (wei_valid),
        .wei_load_rst  (wei_load_rst),
        .wei_load_done (wei_load_done),
        .scores        (scores),
        .fc_done       (fc_done),
        .digit_out     (digit_out),
        .infer_done    (infer_done),
        .bs_valid      (bs_valid)
    );

endmodule
