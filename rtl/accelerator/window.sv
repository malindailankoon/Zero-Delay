module window(
    input logic clk, rstn,
    input logic bit_stream, bs_valid,
    output logic [8:0] window,
    output logic window_valid,
    output logic conv_done
);

    logic [27:0] lb0, lb1;
    logic [2:0] lb2;
    logic shift, next_window_valid;

    logic [5:0] fill_count, next_fill_count;
    logic [4:0] conv_row_count, next_conv_row_count, conv_count, next_conv_count;
    logic b_fill_count, next_b_fill_count;
    

    typedef enum logic[1:0] { 
        IDLE, 
        INIT_FILL,
        CONV,
        B_FILL
    } state_t;

    state_t current_state, next_state;



    always_ff @(posedge clk) begin
        if (~rstn) begin
            lb0 <= '0;
            lb1 <= '0;
            lb2 <= '0;
            window_valid <= 1'b0;
        end else begin
            window_valid <= next_window_valid;
            if (bs_valid && shift) begin
                lb2[0] <= lb2[1];
                lb2[1] <= lb2[2];
                lb2[2] <= bit_stream;

                lb1 <= {lb2[0], lb1[27:1]};

                lb0 <= {lb1[0], lb0[27:1]};
            end
        end
    end


    always_ff @(posedge clk) begin
        if (~rstn) begin
            fill_count <= '0;
            conv_row_count <= '0;
            current_state <= IDLE;
            conv_count <= '0;
            b_fill_count <= 0;
        end else begin
            current_state <= next_state;
            fill_count <= next_fill_count;
            conv_row_count <= next_conv_row_count;
            conv_count <= next_conv_count;
            b_fill_count <= next_b_fill_count;
        end
    end


    assign window = {lb0[2:0], lb1[2:0], lb2[2:0]};

    always_comb begin
        shift = 0;
        next_state = current_state;
        next_conv_row_count = conv_row_count;
        next_fill_count = fill_count;
        next_conv_count = conv_count;
        next_b_fill_count = b_fill_count;
        next_window_valid = 0;
        conv_done = 0;


        case (current_state) 
            IDLE: begin
                if (bs_valid) begin
                    shift = 1;
                    next_state = INIT_FILL;
                    next_fill_count = fill_count + 1;
                end
            end

            INIT_FILL: begin
                if (bs_valid) begin
                    if (fill_count == 58) begin // the 58th (final) pixel will enter in the upcoming positive edge, in that same positive edge the state will change to the CONV stage.
                        shift = 1;
                        next_state = CONV;
                        next_fill_count = '0;
                        next_window_valid = 1;
                    end else begin
                        shift = 1;
                        next_fill_count = fill_count + 1;
                    end
                end
            end


            CONV: begin
                if (conv_count == 25 && conv_row_count == 25) begin
                    next_conv_row_count = '0;
                    next_conv_count = '0;
                    conv_done = 1;
                    if (bs_valid) begin
                        // Capture Pixel 0 of an immediately streaming next frame without a bubble
                        shift = 1;
                        next_state = INIT_FILL;
                        next_fill_count = 6'd1;
                    end else begin
                        next_state = IDLE;
                    end
                end else if (bs_valid) begin
                    if (conv_count == 25) begin
                        next_state = B_FILL;
                        next_conv_count = '0;
                        next_conv_row_count = conv_row_count + 1;
                        shift = 1;
                    end else begin
                        next_conv_count = conv_count + 1;
                        shift = 1;
                        next_window_valid = 1;
                    end
                end
            end


            B_FILL: begin
                if (bs_valid) begin
                    if (b_fill_count == 1) begin
                        next_state = CONV;
                        next_b_fill_count = 0;
                        shift = 1;
                        next_window_valid = 1;
                    end else begin
                        next_b_fill_count = b_fill_count + 1;
                        shift = 1;
                    end
                end
            end

            default: begin
                next_state = IDLE;
            end
        endcase
    end

endmodule