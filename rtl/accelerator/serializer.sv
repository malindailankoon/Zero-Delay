module serializer(
    input logic clk, rstn, 
    input logic [31:0] data,
    input logic serialize,
    output logic bit_stream,
    output logic bs_valid,
    output logic empty
);

    logic [3:0] shift_reg;
    logic shift, capture, wb0, wb1, wb2, wb3;
    logic [1:0] shift_count, next_count;
 
    typedef enum logic[1:0] {
        IDLE,
        SHIFT
    } state_t;

    state_t current_state, next_state;

    quantizer q1(
        .pixel(data[7:0]),
        .q_bit(wb0)
    );

    quantizer q2(
        .pixel(data[15:8]),
        .q_bit(wb1)
    );

    quantizer q3(
        .pixel(data[23:16]),
        .q_bit(wb2)
    );

    quantizer q4(
        .pixel(data[31:24]),
        .q_bit(wb3)
    );



    assign bit_stream = shift_reg[0];

    always_ff @(posedge clk) begin
        if (~rstn) begin
            shift_reg <= 4'd0;
        end else if (shift) begin
            shift_reg[0] <= shift_reg[1];
            shift_reg[1] <= shift_reg[2];
            shift_reg[2] <= shift_reg[3];
            shift_reg[3] <= 0;
        end
        else if (capture) begin
            shift_reg[0] <= wb0;
            shift_reg[1] <= wb1;
            shift_reg[2] <= wb2;
            shift_reg[3] <= wb3;
        end
    end






    always_ff @(posedge clk) begin
        if (~rstn) begin
            current_state <= IDLE;
            shift_count <= '0;
        end else begin
            current_state <= next_state;
            shift_count <= next_count;
        end
    end

    always_comb begin
        capture = 0;
        shift = 0;
        next_state = current_state;
        next_count = shift_count;
        bs_valid = 0;
        empty = 0;
        case (current_state) 
            IDLE: begin
                empty = 1;
                if (serialize) begin
                    next_state = SHIFT;
                    capture = 1;
                end
            end

            SHIFT: begin
                case (shift_count)
                    2'b00: begin
                        shift = 1;
                        next_count = 2'b01;
                        bs_valid = 1;
                    end

                    2'b01: begin
                        shift = 1;
                        next_count = 2'b10;
                        bs_valid = 1;
                    end

                    2'b10: begin
                        shift = 1;
                        next_count = 2'b11;
                        bs_valid = 1;
                    end

                    2'b11: begin
                        next_count = 0;
                        empty = 1;
                        bs_valid = 1;
                        if (serialize) begin
                            next_state = SHIFT;
                            capture = 1;
                        end else begin
                            next_state = IDLE;
                        end
                    end

                    default: ;
                endcase
            end 

            default: ;
        endcase
    end

endmodule