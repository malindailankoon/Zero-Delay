module ahb_cnn_ctrl import ahb_pkg::*; (
    input logic clk, rstn,

    ahb_if.slave ctrl,

    output logic start_r, int_en_r, reset_r,
    input logic busy_w, done_w,
    output logic [31:0] im_addr,
    output logic [31:0] wei_addr,
    output logic [31:0] rs_addr,

    output logic wake

);

    logic [31:0] ctrl_reg;
    // CONTROL_REG bits: [0]=start_r (W1P), [1]=int_en_r (R/W), [2]=reset_r (W1P), [3]=irq_clr (W1P)
    logic [31:0] img_addr;
    logic [31:0] weight_addr;
    logic [31:0] rslt_addr;

    logic [31:0] next_ctrl_reg;
    logic [31:0] next_img_addr;
    logic [31:0] next_weight_addr;
    logic [31:0] next_rslt_addr;

    logic [31:0] reg_addr;
    logic        reg_hwrite;
    logic        irq_acked;

    logic        valid_trans, valid_write, valid_read;

    assign valid_trans = ctrl.hsel && ((ctrl.htrans == NONSEQ) || (ctrl.htrans == SEQ));
    assign valid_write = valid_trans && ctrl.hwrite;
    assign valid_read  = valid_trans && !ctrl.hwrite;

    assign start_r  = ctrl_reg[0];
    assign int_en_r = ctrl_reg[1];
    assign reset_r  = ctrl_reg[2];
    assign im_addr  = img_addr;
    assign wei_addr = weight_addr;
    assign rs_addr  = rslt_addr;

    assign wake = int_en_r & done_w & ~irq_acked;

    always_ff @(posedge clk) begin
        if (~rstn) begin
            reg_addr   <= '0;
            reg_hwrite <= 1'b0;
        end else begin
            if (valid_write) begin
                reg_addr   <= ctrl.haddr;
                reg_hwrite <= 1'b1;
            end else begin
                reg_addr   <= '0;
                reg_hwrite <= 1'b0;
            end
        end
    end

    assign ctrl.hready = 1'b1;
    assign ctrl.hresp  = 1'b0;

    // Compute next register values combinationally so same-cycle pipelined reads forward pending writes
    always_comb begin
        next_ctrl_reg    = {ctrl_reg[31:4], 1'b0, 1'b0, ctrl_reg[1], 1'b0}; // self-clear [3]=irq_clr, [2]=reset_r, [0]=start_r
        next_img_addr    = img_addr;
        next_weight_addr = weight_addr;
        next_rslt_addr   = rslt_addr;

        if (reg_hwrite) begin
            unique case (reg_addr)
                CONTROL_REG: next_ctrl_reg    = ctrl.hwdata;
                STATUS_REG:  ; // read-only
                IMAGE_ADDR:  next_img_addr    = ctrl.hwdata;
                WEIGHT_ADDR: next_weight_addr = ctrl.hwdata;
                RESULT_ADDR: next_rslt_addr   = ctrl.hwdata;
                default:     ;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (~rstn) begin
            ctrl.hrdata <= '0;
            ctrl_reg    <= '0;
            img_addr    <= '0;
            weight_addr <= '0;
            rslt_addr   <= '0;
            irq_acked   <= 1'b0;
        end else begin
            ctrl_reg    <= next_ctrl_reg;
            img_addr    <= next_img_addr;
            weight_addr <= next_weight_addr;
            rslt_addr   <= next_rslt_addr;

            // Clear IRQ acknowledge automatically once done_w drops (new run or reset); latch on CONTROL_REG[3] W1C
            if (!done_w) begin
                irq_acked <= 1'b0;
            end else if (reg_hwrite && (reg_addr == CONTROL_REG) && ctrl.hwdata[3]) begin
                irq_acked <= 1'b1;
            end

            if (valid_read) begin
                unique case (ctrl.haddr)
                    CONTROL_REG: ctrl.hrdata <= next_ctrl_reg;
                    STATUS_REG:  ctrl.hrdata <= {30'b0, done_w, busy_w};
                    IMAGE_ADDR:  ctrl.hrdata <= next_img_addr;
                    WEIGHT_ADDR: ctrl.hrdata <= next_weight_addr;
                    RESULT_ADDR: ctrl.hrdata <= next_rslt_addr;
                    default:     ctrl.hrdata <= 32'd0;
                endcase
            end
        end
    end

endmodule