module cnn_controller #(
    parameter bit SKIP_WEIGHT_LOAD = 1'b0
) (
    input  logic        clk,
    input  logic        rstn,

    // Control & Status interface (to/from ahb_cnn_ctrl)
    input  logic        start_r,
    input  logic        reset_r,
    output logic        busy_w,
    output logic        done_w,

    // DMA interface (to/from ahb_cnn_dma)
    input  logic [31:0] data,
    input  logic        data_valid,
    input  logic        dma_ready,
    output logic [31:0] rslt_data,
    output logic        rd_image,
    output logic        rd_weight,
    output logic        wrt_result,

    // Datapath interface (to/from cnn_datapath)
    output logic        dp_rstn,
    output logic [31:0] img_data,
    output logic        serialize,
    input  logic        empty,
    input  logic        bs_valid,
    output logic [31:0] wei_data,
    output logic        wei_valid,
    output logic        wei_load_rst,
    input  logic        wei_load_done,
    input  logic [3:0]  digit_out,
    input  logic        infer_done
);

    typedef enum logic [2:0] {
        ST_IDLE,
        ST_LOAD_WEI,
        ST_STREAM_IMG,
        ST_WAIT_INFER,
        ST_WRITE_RSLT,
        ST_DONE,
        ST_RESET_WAIT
    } state_t;

    state_t current_state, next_state;

    // 2-entry image prefetch FIFO absorbs AHB contention & feeds 4-cycle serializer
    logic [31:0] img_fifo [0:1];
    logic        fifo_wr_ptr;
    logic        fifo_rd_ptr;
    logic [1:0]  fifo_count;        // 0..2 words buffered in FIFO
    logic [11:0] wei_words_fetched; // 0..3380
    logic [7:0]  img_words_fetched; // 0..196
    logic [7:0]  img_words_sent;    // 0..196

    logic        dma_inflight;
    logic [11:0] wei_words_in_sys;
    logic [7:0]  img_words_in_sys;
    logic [2:0]  buf_used;
    logic        push_buf;
    logic        ser_ready;
    logic        drain_buf;

    assign dp_rstn      = rstn & ~reset_r & (current_state != ST_RESET_WAIT);
    assign wei_load_rst = 1'b0; // Controlled via dp_rstn
    assign wei_data     = data;
    assign img_data     = img_fifo[fifo_rd_ptr];
    assign rslt_data    = {28'd0, digit_out};

    // Track in-flight DMA request purely from registered dma_ready to eliminate hready->request combinational loops
    assign dma_inflight     = ~dma_ready;
    assign wei_words_in_sys = wei_words_fetched + {11'd0, dma_inflight};
    assign img_words_in_sys = img_words_fetched + {7'd0, dma_inflight};
    assign buf_used         = {1'b0, fifo_count} + {2'd0, dma_inflight};
    assign push_buf         = (current_state == ST_STREAM_IMG) && data_valid;

    // Serializer asserts empty when idle or on its 4th bit
    assign ser_ready = empty;
    assign drain_buf = (current_state == ST_STREAM_IMG) && (fifo_count != 2'd0) && ser_ready;
    assign serialize = drain_buf;

    // Datapath weight write strobe
    assign wei_valid = (current_state == ST_LOAD_WEI) && data_valid && (wei_words_fetched < 12'd3380);

    // DMA command outputs (pure-FF/credit qualified; zero combinational dependence on data_valid/hready)
    assign rd_weight  = (current_state == ST_LOAD_WEI)   && (wei_words_in_sys < 12'd3380) && !reset_r;
    assign rd_image   = (current_state == ST_STREAM_IMG) && (img_words_in_sys < 8'd196) && (buf_used < 3'd2) && !reset_r;
    assign wrt_result = (current_state == ST_WRITE_RSLT) && dma_ready && !reset_r;

    // Status flags
    assign busy_w = (((current_state != ST_IDLE) && (current_state != ST_DONE)) && !(reset_r && dma_ready)) ||
                    (((current_state == ST_IDLE) || (current_state == ST_DONE)) && start_r && !reset_r);
    assign done_w = (current_state == ST_DONE) && !start_r && !reset_r;

    always_comb begin
        next_state = current_state;

        case (current_state)
            ST_IDLE: begin
                if (start_r) begin
                    if (SKIP_WEIGHT_LOAD || wei_load_done) begin
                        next_state = ST_STREAM_IMG;
                    end else begin
                        next_state = ST_LOAD_WEI;
                    end
                end
            end

            ST_LOAD_WEI: begin
                if (data_valid && (wei_words_fetched == 12'd3379)) begin
                    next_state = ST_STREAM_IMG;
                end
            end

            ST_STREAM_IMG: begin
                if (drain_buf && (img_words_sent == 8'd195)) begin
                    next_state = ST_WAIT_INFER;
                end
            end

            ST_WAIT_INFER: begin
                if (infer_done) begin
                    next_state = ST_WRITE_RSLT;
                end
            end

            ST_WRITE_RSLT: begin
                if (data_valid) begin
                    next_state = ST_DONE;
                end
            end

            ST_DONE: begin
                if (start_r) begin
                    if (SKIP_WEIGHT_LOAD || wei_load_done) begin
                        next_state = ST_STREAM_IMG;
                    end else begin
                        next_state = ST_LOAD_WEI;
                    end
                end
            end

            ST_RESET_WAIT: begin
                if (dma_ready) begin
                    next_state = ST_IDLE;
                end
            end

            default: begin
                next_state = ST_IDLE;
            end
        endcase
    end

    always_ff @(posedge clk) begin
        if (~rstn) begin
            current_state     <= ST_IDLE;
            img_fifo[0]       <= 32'd0;
            img_fifo[1]       <= 32'd0;
            fifo_wr_ptr       <= 1'b0;
            fifo_rd_ptr       <= 1'b0;
            fifo_count        <= 2'd0;
            wei_words_fetched <= 12'd0;
            img_words_fetched <= 8'd0;
            img_words_sent    <= 8'd0;
        end else if (reset_r) begin
            current_state     <= dma_ready ? ST_IDLE : ST_RESET_WAIT;
            img_fifo[0]       <= 32'd0;
            img_fifo[1]       <= 32'd0;
            fifo_wr_ptr       <= 1'b0;
            fifo_rd_ptr       <= 1'b0;
            fifo_count        <= 2'd0;
            wei_words_fetched <= 12'd0;
            img_words_fetched <= 8'd0;
            img_words_sent    <= 8'd0;
        end else begin
            current_state <= next_state;

            // Reset counters & FIFO when launching a new inference from IDLE or DONE
            if (((current_state == ST_IDLE) || (current_state == ST_DONE)) && start_r) begin
                wei_words_fetched <= 12'd0;
                img_words_fetched <= 8'd0;
                img_words_sent    <= 8'd0;
                fifo_wr_ptr       <= 1'b0;
                fifo_rd_ptr       <= 1'b0;
                fifo_count        <= 2'd0;
            end else begin
                if ((current_state == ST_LOAD_WEI) && data_valid) begin
                    wei_words_fetched <= wei_words_fetched + 12'd1;
                end

                if (current_state == ST_STREAM_IMG) begin
                    if (push_buf) begin
                        img_fifo[fifo_wr_ptr] <= data;
                        fifo_wr_ptr           <= ~fifo_wr_ptr;
                        img_words_fetched     <= img_words_fetched + 8'd1;
                    end

                    if (drain_buf) begin
                        fifo_rd_ptr    <= ~fifo_rd_ptr;
                        img_words_sent <= img_words_sent + 8'd1;
                    end

                    case ({push_buf, drain_buf})
                        2'b10:   fifo_count <= fifo_count + 2'd1;
                        2'b01:   fifo_count <= fifo_count - 2'd1;
                        default: fifo_count <= fifo_count;
                    endcase
                end
            end
        end
    end

endmodule
