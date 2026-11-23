module conv_rom #(
    parameter ROM_FILE = "conv_rom.hex"
) (
    input  logic        clk,
    input  logic        rstn,
    input  logic [8:0]  window,
    input  logic        window_valid,
    input  logic        conv_done,
    output logic [63:0] feat_out, // Packed 8 channels x 8-bit unsigned: ch[i] = feat_out[8*i +: 8]
    output logic        rom_valid,
    output logic        rom_done
);

    (* ram_init_file = "conv_rom.mif", rom_style = "block" *)
    logic [63:0] rom [0:511];

// synthesis translate_off
`ifndef SYNTHESIS
`ifndef ALTERA_RESERVED_QIS
    initial begin
        $readmemh(ROM_FILE, rom);
    end
`endif
`endif
// synthesis translate_on

    // Synchronous read without reset on data output for BRAM inference
    always_ff @(posedge clk) begin
        if (window_valid) begin
            feat_out <= rom[window];
        end
    end

    // 1-cycle pipeline delay on control flags to match BRAM read latency
    always_ff @(posedge clk) begin
        if (~rstn) begin
            rom_valid <= 1'b0;
            rom_done  <= 1'b0;
        end else begin
            rom_valid <= window_valid;
            rom_done  <= conv_done;
        end
    end

endmodule
