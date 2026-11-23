module ahb_arbiter import ahb_pkg::*; (
    input logic clk, rstn,

    // the signals from the outer components
    // from the perspective of the arbiter, the arbiter is a slave to the cpu
    // and a master to memory
    ahb_if.slave cpu_data,
    ahb_if.slave accel_dma,
    ahb_if.inst_slave cpu_instr,
    ahb_if.master uart,
    ahb_if.master control_reg,
    ahb_if.master sram

);

    localparam int M_DATA = 0;
    localparam int M_INST = 1;
    localparam int M_DMA  = 2;

    typedef struct packed {
        logic [31:0] haddr;
        logic        hwrite;
        htrans_t     htrans;
        logic [2:0]  hsize;
        logic [2:0]  hburst;
        logic [3:0]  hprot;
        logic        hmastlock;
    } ahb_req_t;

    localparam ahb_req_t AHB_REQ_IDLE = '{
        haddr:     32'd0,
        hwrite:    1'b0,
        htrans:    IDLE,
        hsize:     3'd0,
        hburst:    3'd0,
        hprot:     4'd0,
        hmastlock: 1'b0
    };

    ahb_req_t live_req [3];
    ahb_req_t hold_req [3];
    ahb_req_t eff_req  [3];
    ahb_req_t active_req;

    logic [2:0] live_valid, hold_valid, eff_valid;
    logic [2:0] would_win, grant, reg_grant;
    logic       any_grant, reg_any_grant;
    logic       last_was_dma;

    logic sel_control, sel_sram, sel_uart;
    logic reg_sel_control, reg_sel_sram, reg_sel_uart;

    logic [31:0] active_hwdata, active_hrdata;
    logic        active_hready, active_hresp;
    logic        unmapped_active, err_cycle2;
    logic [2:0]  m_hready, m_hresp;

    // Pack incoming master address-phase signals uniformly
    always_comb begin
        live_req[M_DATA] = '{
            haddr:     cpu_data.haddr,
            hwrite:    cpu_data.hwrite,
            htrans:    cpu_data.htrans,
            hsize:     cpu_data.hsize,
            hburst:    cpu_data.hburst,
            hprot:     cpu_data.hprot,
            hmastlock: cpu_data.hmastlock
        };
        live_req[M_INST] = '{
            haddr:     cpu_instr.haddr,
            hwrite:    1'b0, // instruction fetch is read-only
            htrans:    cpu_instr.htrans,
            hsize:     cpu_instr.hsize,
            hburst:    cpu_instr.hburst,
            hprot:     cpu_instr.hprot,
            hmastlock: cpu_instr.hmastlock
        };
        live_req[M_DMA] = '{
            haddr:     accel_dma.haddr,
            hwrite:    accel_dma.hwrite,
            htrans:    accel_dma.htrans,
            hsize:     accel_dma.hsize,
            hburst:    accel_dma.hburst,
            hprot:     accel_dma.hprot,
            hmastlock: accel_dma.hmastlock
        };

        for (int i = 0; i < 3; i++) begin
            live_valid[i] = (live_req[i].htrans == NONSEQ) || (live_req[i].htrans == SEQ);
            eff_valid[i]  = hold_valid[i] | live_valid[i];
            eff_req[i]    = hold_valid[i] ? hold_req[i] : live_req[i];
        end
    end

    // 2-tier fair arbitration (ARCH-4 Option B): alternate DMA vs CPU (cpu_data > cpu_instr inside CPU tier)
    // Compute priority eligibility (would_win[i]) without master i's own request so m_hready[i] is acyclic
    always_comb begin
        if (last_was_dma) begin
            would_win[M_DATA] = 1'b1;
            would_win[M_INST] = !eff_valid[M_DATA];
            would_win[M_DMA]  = !eff_valid[M_DATA] && !eff_valid[M_INST];
        end else begin
            would_win[M_DMA]  = 1'b1;
            would_win[M_DATA] = !eff_valid[M_DMA];
            would_win[M_INST] = !eff_valid[M_DMA] && !eff_valid[M_DATA];
        end

        for (int i = 0; i < 3; i++) begin
            grant[i] = eff_valid[i] && would_win[i];
        end
    end
    assign any_grant = |grant;

    // Address-phase request mux (latch-free; defaults to IDLE when ungranted)
    always_comb begin
        active_req = AHB_REQ_IDLE;
        if (grant[M_DATA]) begin
            active_req = eff_req[M_DATA];
        end else if (grant[M_INST]) begin
            active_req = eff_req[M_INST];
        end else if (grant[M_DMA]) begin
            active_req = eff_req[M_DMA];
        end
    end

    // Slave address decoding (gated by any_grant && active_hready so slaves without HREADYIN
    // never latch an address phase during wait states such as 2-cycle ERROR Cycle 1)
    assign sel_control = any_grant && active_hready && (active_req.haddr[31:12] == CNN_CRTL_BASE[31:12]);
    assign sel_sram    = any_grant && active_hready && (active_req.haddr[31:16] == SRAM_BASE[31:16]);
    assign sel_uart    = any_grant && active_hready && (active_req.haddr[31:12] == UART_BASE[31:12]);

    // Track current data-phase grant/slave and buffer any preempted pipelined request
    always_ff @(posedge clk) begin
        if (~rstn) begin
            reg_sel_control <= 1'b0;
            reg_sel_sram    <= 1'b0;
            reg_sel_uart    <= 1'b0;
            reg_grant       <= 3'b000;
            hold_valid      <= 3'b000;
            last_was_dma    <= 1'b0;
            err_cycle2      <= 1'b0;
            for (int i = 0; i < 3; i++) begin
                hold_req[i] <= AHB_REQ_IDLE;
            end
        end else begin
            // Advance 2-cycle AMBA ERROR state even while active_hready == 0 in Cycle 1
            err_cycle2 <= (unmapped_active && !err_cycle2);

            if (active_hready) begin
                reg_sel_control <= sel_control;
                reg_sel_sram    <= sel_sram;
                reg_sel_uart    <= sel_uart;
                reg_grant       <= grant;
                if (any_grant) begin
                    last_was_dma <= grant[M_DMA];
                end

                for (int i = 0; i < 3; i++) begin
                    if (hold_valid[i] && grant[i]) begin
                        // Held request just entered the bus address phase
                        hold_valid[i] <= 1'b0;
                    end else if (reg_grant[i] && live_valid[i] && !grant[i]) begin
                        // Master's data phase completes this cycle (hready=1), so capture its
                        // preempted pipelined address phase until the arbiter can replay it.
                        hold_valid[i] <= 1'b1;
                        hold_req[i]   <= live_req[i];
                    end
                end
            end
        end
    end

    // Address-phase routing to all slaves
    assign control_reg.hsel      = sel_control;
    assign control_reg.haddr     = active_req.haddr;
    assign control_reg.hwrite    = active_req.hwrite;
    assign control_reg.htrans    = active_req.htrans;
    assign control_reg.hsize     = active_req.hsize;
    assign control_reg.hburst    = active_req.hburst;
    assign control_reg.hprot     = active_req.hprot;
    assign control_reg.hmastlock = active_req.hmastlock;

    assign sram.hsel      = sel_sram;
    assign sram.haddr     = active_req.haddr;
    assign sram.hwrite    = active_req.hwrite;
    assign sram.htrans    = active_req.htrans;
    assign sram.hsize     = active_req.hsize;
    assign sram.hburst    = active_req.hburst;
    assign sram.hprot     = active_req.hprot;
    assign sram.hmastlock = active_req.hmastlock;

    assign uart.hsel      = sel_uart;
    assign uart.haddr     = active_req.haddr;
    assign uart.hwrite    = active_req.hwrite;
    assign uart.htrans    = active_req.htrans;
    assign uart.hsize     = active_req.hsize;
    assign uart.hburst    = active_req.hburst;
    assign uart.hprot     = active_req.hprot;
    assign uart.hmastlock = active_req.hmastlock;

    // Data-phase write-data routing
    assign active_hwdata = reg_grant[M_DATA] ? cpu_data.hwdata
                         : reg_grant[M_DMA]  ? accel_dma.hwdata
                                             : 32'd0;

    assign sram.hwdata        = active_hwdata;
    assign control_reg.hwdata = active_hwdata;
    assign uart.hwdata        = active_hwdata;

    // Data-phase slave response mux
    assign reg_any_grant   = |reg_grant;
    assign unmapped_active = reg_any_grant && !reg_sel_control && !reg_sel_sram && !reg_sel_uart;

    always_comb begin
        active_hrdata = 32'd0;
        active_hready = 1'b1;
        active_hresp  = 1'b0;

        if (reg_any_grant) begin
            if (reg_sel_control) begin
                active_hrdata = control_reg.hrdata;
                active_hready = control_reg.hready;
                active_hresp  = control_reg.hresp;
            end else if (reg_sel_sram) begin
                active_hrdata = sram.hrdata;
                active_hready = sram.hready;
                active_hresp  = sram.hresp;
            end else if (reg_sel_uart) begin
                active_hrdata = uart.hrdata;
                active_hready = uart.hready;
                active_hresp  = uart.hresp;
            end else begin
                // Active transaction targeted an unmapped address -> AMBA AHB-Lite 2-cycle ERROR:
                //   Cycle 1 (err_cycle2 == 0): hresp = 1, hready = 0
                //   Cycle 2 (err_cycle2 == 1): hresp = 1, hready = 1
                active_hrdata = 32'd0;
                active_hready = err_cycle2;
                active_hresp  = 1'b1;
            end
        end
    end

    // Per-master data/ready/response feedback (acyclic: m_hready[i] excludes live_valid[i]/grant[i])
    always_comb begin
        for (int i = 0; i < 3; i++) begin
            m_hready[i] = hold_valid[i]              ? 1'b0
                        : (reg_grant[i] || would_win[i]) ? active_hready
                                                         : 1'b0;
            m_hresp[i]  = reg_grant[i] ? active_hresp : 1'b0;
        end
    end

    assign cpu_data.hrdata  = active_hrdata;
    assign cpu_data.hresp   = m_hresp[M_DATA];
    assign cpu_data.hready  = m_hready[M_DATA];

    assign cpu_instr.hrdata = active_hrdata;
    assign cpu_instr.hresp  = m_hresp[M_INST];
    assign cpu_instr.hready = m_hready[M_INST];

    assign accel_dma.hrdata = active_hrdata;
    assign accel_dma.hresp  = m_hresp[M_DMA];
    assign accel_dma.hready = m_hready[M_DMA];

endmodule