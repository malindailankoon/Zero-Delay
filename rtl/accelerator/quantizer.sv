module quantizer(
    input logic [7:0] pixel,
    output logic q_bit
);

    assign q_bit = pixel >= 128;

endmodule