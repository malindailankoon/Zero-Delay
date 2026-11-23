module ahb_sram import ahb_pkg::*; #(
    parameter bit INIT_FROM_FILE = 1'b1,
    parameter     INIT_FILE      = "firmware.hex"
) (
    input logic clk, rstn,

    ahb_if.slave mem_if
);

    // 2D packed array matches Intel Quartus byte-enabled Simple Dual-Port M10K/M20K inference template;
    // external per-byte RAW forwarding below preserves cycle-exact behavior under "no_rw_check".
    (* ramstyle = "no_rw_check", ram_init_file = "firmware.mif" *)
    logic [3:0][7:0] buff [0:16383];

// synthesis translate_off
`ifndef SYNTHESIS
`ifndef ALTERA_RESERVED_QIS
    initial begin
        if (INIT_FROM_FILE) begin
            $readmemh(INIT_FILE, buff);
        end
    end
`endif
`endif
// synthesis translate_on

    logic        valid_req, valid_rd, raw_hazard;
    logic [13:0] rd_addr, reg_addr;
    logic        reg_hwrite;
    logic [3:0]  wstrb_next, reg_wstrb, fwd_mask;
    logic [31:0] ram_rdata, fwd_wdata;

    // Address-phase transaction & RAW hazard detection
    assign valid_req  = mem_if.hsel && ((mem_if.htrans == SEQ) || (mem_if.htrans == NONSEQ));
    assign valid_rd   = valid_req && !mem_if.hwrite;
    assign rd_addr    = mem_if.haddr[15:2];
    assign raw_hazard = valid_rd && reg_hwrite && (rd_addr == reg_addr);

    // Byte-enable strobe generation from AHB hsize and haddr[1:0] (little-endian)
    always_comb begin
        case (mem_if.hsize)
            3'b000: begin // Byte write (sb)
                case (mem_if.haddr[1:0])
                    2'b00: wstrb_next = 4'b0001;
                    2'b01: wstrb_next = 4'b0010;
                    2'b10: wstrb_next = 4'b0100;
                    2'b11: wstrb_next = 4'b1000;
                endcase
            end
            3'b001: begin // Halfword write (sh)
                wstrb_next = mem_if.haddr[1] ? 4'b1100 : 4'b0011;
            end
            default: begin // Word write (sw)
                wstrb_next = 4'b1111;
            end
        endcase
    end

    always_ff @(posedge clk) begin
        if (~rstn) begin
            reg_addr   <= 14'd0;
            reg_hwrite <= 1'b0;
            reg_wstrb  <= 4'b0000;
            fwd_mask   <= 4'b0000;
            fwd_wdata  <= 32'd0;
        end else begin
            if (valid_req) begin
                reg_addr   <= mem_if.haddr[15:2];
                reg_hwrite <= mem_if.hwrite;
                reg_wstrb  <= mem_if.hwrite ? wstrb_next : 4'b0000;
            end else begin
                reg_addr   <= 14'd0;
                reg_hwrite <= 1'b0;
                reg_wstrb  <= 4'b0000;
            end

            // Latch bypass only when a new read launches; hold across IDLE/wait cycles
            if (valid_rd) begin
                fwd_mask  <= raw_hazard ? reg_wstrb : 4'b0000;
                fwd_wdata <= mem_if.hwdata;
            end
        end
    end

    assign mem_if.hready = 1'b1;
    assign mem_if.hresp  = 1'b0;

    // Synchronous byte-enabled BRAM: split write/read blocks match Intel M10K/M20K SDP inference template
    // (write uses always @(posedge clk) so simulation $readmemh initial block complies with IEEE 1800)
    always @(posedge clk) begin
        if (reg_hwrite) begin
            if (reg_wstrb[0]) buff[reg_addr][0] <= mem_if.hwdata[7:0];
            if (reg_wstrb[1]) buff[reg_addr][1] <= mem_if.hwdata[15:8];
            if (reg_wstrb[2]) buff[reg_addr][2] <= mem_if.hwdata[23:16];
            if (reg_wstrb[3]) buff[reg_addr][3] <= mem_if.hwdata[31:24];
        end
    end

    always_ff @(posedge clk) begin
        if (valid_rd) begin
            ram_rdata <= buff[rd_addr];
        end
    end

    // Per-byte RAW forwarding mux for back-to-back write-then-read to the same word
    always_comb begin
        for (int b = 0; b < 4; b++) begin
            mem_if.hrdata[8*b +: 8] = fwd_mask[b] ? fwd_wdata[8*b +: 8] : ram_rdata[8*b +: 8];
        end
    end

endmodule