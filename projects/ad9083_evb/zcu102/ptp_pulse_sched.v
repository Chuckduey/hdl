// ***************************************************************************
// ***************************************************************************
// PTP hardware pulse scheduler.
//
// Compares the timer-syncer TX port time-of-day (tx_tod_sec/tx_tod_ns, which
// track the PHC while CORE_CONFIGURATION is 1) and drives one pulse. The
// pulse is fanned out by system_top to DS38 (GPIO_LED_0) and J55 pin 1.
//
// tod_clk is sfp_core_clk, 156.25 MHz, so the edge lands on a 6.4 ns tick.
// PERIOD_NS and WIDTH_NS are added to the absolute time, so a PHC frequency
// correction does not accumulate in the spacing. WIDTH_NS shorter than one
// tick still produces a one-tick pulse.
//
// A start time that is already in the past is refused. A forward or backward
// jump of the time-of-day larger than STEP_NS while a schedule is running
// disarms the block (ptp4l's startup step must not emit a catch-up burst).
//
// Register map (CPU physical address 0x84B40000, BD offset 0x44B40000):
//   0x00 CTRL          [0] ARM (strobe)  [1] ABORT (strobe, wins over ARM)
//                      [2] OUT_EN (level; 1 drives the pins)
//                      Write ARM or ABORT only while STATUS.cmd_busy is clear.
//   0x04 START_SEC_LO  start seconds [31:0]
//   0x08 START_SEC_HI  start seconds [47:32]
//   0x0C START_NS      start nanoseconds, must be < 1e9
//   0x10 PERIOD_NS     1 .. 1_000_000_000 (1e9 is 1 Hz)
//   0x14 COUNT         pulses to fire; 0 means run until ABORT. Max 65535.
//   0x18 WIDTH_NS      high time, 1 .. PERIOD_NS-1
//   0x1C STATUS        [0] armed
//                      [1] start_past   last ARM was already due
//                      [2] time_step    TOD jumped; schedule was dropped
//                      [3] pulse_high
//                      [4] param_err    last ARM had an illegal field
//                      [5] continuous   COUNT was 0
//                      [6] cmd_busy     ARM/ABORT handshake still in flight
//                      [31:16] pulses still to start (0 when continuous)
//   0x20 ID            0x50545031
// ***************************************************************************
// ***************************************************************************

`timescale 1ns/100ps

module ptp_pulse_sched #(
  parameter [31:0] STEP_NS = 32'd1000000
) (

  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s_axi_aclk CLK" *)
  (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME s_axi_aclk, ASSOCIATED_BUSIF s_axi, ASSOCIATED_RESET s_axi_aresetn, FREQ_HZ 100000000" *)
  input             s_axi_aclk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 s_axi_aresetn RST" *)
  (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME s_axi_aresetn, POLARITY ACTIVE_LOW, ASSOCIATED_BUSIF s_axi" *)
  input             s_axi_aresetn,

  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi AWADDR" *)
  (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME s_axi, DATA_WIDTH 32, PROTOCOL AXI4LITE, ADDR_WIDTH 12, FREQ_HZ 100000000, ID_WIDTH 0, AWUSER_WIDTH 0, ARUSER_WIDTH 0, WUSER_WIDTH 0, RUSER_WIDTH 0, BUSER_WIDTH 0, READ_WRITE_MODE READ_WRITE, HAS_BURST 0, HAS_LOCK 0, HAS_PROT 1, HAS_CACHE 0, HAS_QOS 0, HAS_REGION 0, HAS_WSTRB 1, HAS_BRESP 1, HAS_RRESP 1, SUPPORTS_NARROW_BURST 0, NUM_READ_OUTSTANDING 1, NUM_WRITE_OUTSTANDING 1, MAX_BURST_LENGTH 1, NUM_READ_THREADS 1, NUM_WRITE_THREADS 1, RUSER_BITS_PER_BYTE 0, WUSER_BITS_PER_BYTE 0, INSERT_VIP 0" *)
  input  [11:0]     s_axi_awaddr,
  input             s_axi_awvalid,
  output            s_axi_awready,
  input  [2:0]      s_axi_awprot,
  input  [31:0]     s_axi_wdata,
  input  [3:0]      s_axi_wstrb,
  input             s_axi_wvalid,
  output            s_axi_wready,
  output [1:0]      s_axi_bresp,
  output            s_axi_bvalid,
  input             s_axi_bready,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi ARADDR" *)
  input  [11:0]     s_axi_araddr,
  input             s_axi_arvalid,
  output            s_axi_arready,
  input  [2:0]      s_axi_arprot,
  output [31:0]     s_axi_rdata,
  output [1:0]      s_axi_rresp,
  output            s_axi_rvalid,
  input             s_axi_rready,

  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 tod_clk CLK" *)
  (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME tod_clk, ASSOCIATED_RESET tod_resetn, FREQ_HZ 156250000" *)
  input             tod_clk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 tod_resetn RST" *)
  (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME tod_resetn, POLARITY ACTIVE_LOW" *)
  input             tod_resetn,
  input  [47:0]     tod_sec,
  input  [31:0]     tod_ns,

  output            pulse,
  output            pulse_en
);

  localparam [31:0] NS_PER_SEC = 32'd1000000000;
  localparam [31:0] ID_VALUE   = 32'h50545031;

  localparam [1:0] CMD_IDLE = 2'd0;
  localparam [1:0] CMD_REQ  = 2'd1;
  localparam [1:0] CMD_DROP = 2'd2;

  localparam [1:0] ST_IDLE  = 2'd0;
  localparam [1:0] ST_LOAD  = 2'd1;
  localparam [1:0] ST_REQ   = 2'd2;

  // Unused AXI sideband. Present so the interconnect can tie them off.
  // --------------------------------------------------------------------------
  // AXI-Lite
  // --------------------------------------------------------------------------

  reg  [47:0] axi_start_sec = 48'd0;
  reg  [31:0] axi_start_ns  = 32'd0;
  reg  [31:0] axi_period_ns = 32'd0;
  reg  [15:0] axi_count     = 16'd0;
  reg         axi_count_hi  = 1'b0;
  reg  [31:0] axi_width_ns  = 32'd0;
  reg         axi_out_en    = 1'b0;

  reg         aw_got = 1'b0;
  reg         w_got  = 1'b0;
  reg  [11:0] awaddr_q = 12'd0;
  reg  [31:0] wdata_q  = 32'd0;
  reg         bvalid = 1'b0;

  reg         rvalid = 1'b0;
  reg  [31:0] rdata  = 32'd0;

  // Declared before the handshake logic. Vivado rejects a use that appears
  // earlier in the file than the declaration.
  reg  [1:0]  cmd_phase = CMD_IDLE;
  reg         cmd_req = 1'b0;
  reg         cmd_arm = 1'b0;
  reg         send_bad = 1'b0;
  reg  [47:0] send_sec = 48'd0;
  reg  [31:0] send_ns = 32'd0;
  reg  [31:0] send_period = 32'd0;
  reg  [15:0] send_count = 16'd0;
  reg  [31:0] send_width = 32'd0;
  (* ASYNC_REG = "TRUE" *) reg cmd_ack_meta = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg cmd_ack_d = 1'b0;
  reg         cmd_ack_tod = 1'b0;

  wire [11:0] awaddr_now = (s_axi_awvalid && s_axi_awready) ? s_axi_awaddr : awaddr_q;
  wire [31:0] wdata_now  = (s_axi_wvalid && s_axi_wready) ? s_axi_wdata : wdata_q;
  wire        wr_commit  = s_axi_aresetn && !bvalid &&
                           (aw_got || (s_axi_awvalid && s_axi_awready)) &&
                           (w_got  || (s_axi_wvalid  && s_axi_wready));
  wire        cmd_strobe = wr_commit && (awaddr_now[7:2] == 6'h00) &&
                           (wdata_now[1] || wdata_now[0]);
  // Accept a new command from idle, or on the cycle the previous one finishes,
  // so an ARM that lands on the last busy cycle is not dropped.
  wire        cmd_accept = cmd_strobe &&
                           ((cmd_phase == CMD_IDLE) ||
                            (cmd_phase == CMD_DROP && !cmd_ack_d));
  reg [1:0]   phase_next;
  always @* begin
    phase_next = cmd_phase;
    if (cmd_phase == CMD_REQ && cmd_ack_d)
      phase_next = CMD_DROP;
    else if (cmd_phase == CMD_DROP && !cmd_ack_d)
      phase_next = CMD_IDLE;
    if (cmd_accept)
      phase_next = CMD_REQ;
  end

  assign s_axi_awready = s_axi_aresetn && !aw_got && !bvalid;
  assign s_axi_wready  = s_axi_aresetn && !w_got  && !bvalid;
  assign s_axi_bresp   = 2'b00;
  assign s_axi_bvalid  = bvalid;
  assign s_axi_arready = s_axi_aresetn && !rvalid;
  assign s_axi_rresp   = 2'b00;
  assign s_axi_rvalid  = rvalid;
  assign s_axi_rdata   = rdata;

  // Command handshake toward the time-of-day domain. send_* is stable before
  // cmd_req rises and stays stable until the TOD side acknowledges.
  reg  [31:0] status_q = 32'd0;
  wire        cmd_busy = (cmd_phase != CMD_IDLE);
  wire [31:0] status_rd = {status_q[31:7], cmd_busy, status_q[5:0]};

  // Level launched toward the TOD-domain synchronizer.
  wire        out_en_launch = axi_out_en;

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      aw_got <= 1'b0;
      w_got <= 1'b0;
      bvalid <= 1'b0;
      rvalid <= 1'b0;
      axi_start_sec <= 48'd0;
      axi_start_ns <= 32'd0;
      axi_period_ns <= 32'd0;
      axi_count <= 16'd0;
      axi_width_ns <= 32'd0;
      axi_out_en <= 1'b0;
      axi_count_hi <= 1'b0;
      cmd_phase <= CMD_IDLE;
      cmd_req <= 1'b0;
      cmd_ack_meta <= 1'b0;
      cmd_ack_d <= 1'b0;
    end else begin
      cmd_ack_meta <= cmd_ack_tod;
      cmd_ack_d <= cmd_ack_meta;

      if (bvalid && s_axi_bready)
        bvalid <= 1'b0;

      if (wr_commit) begin
        aw_got <= 1'b0;
        w_got <= 1'b0;
        bvalid <= 1'b1;
        case (awaddr_now[7:2])
          6'h00: begin
            axi_out_en <= wdata_now[2];
            if (cmd_accept) begin
              cmd_arm <= wdata_now[0] & ~wdata_now[1];
              send_bad <= axi_count_hi;
              send_sec <= axi_start_sec;
              send_ns <= axi_start_ns;
              send_period <= axi_period_ns;
              send_count <= axi_count;
              send_width <= axi_width_ns;
            end
          end
          6'h01: axi_start_sec[31:0] <= wdata_now;
          6'h02: axi_start_sec[47:32] <= wdata_now[15:0];
          6'h03: axi_start_ns <= wdata_now;
          6'h04: axi_period_ns <= wdata_now;
          6'h05: begin
            axi_count <= wdata_now[15:0];
            axi_count_hi <= |wdata_now[31:16];
          end
          6'h06: axi_width_ns <= wdata_now;
          default: ;
        endcase
      end else begin
        if (s_axi_awvalid && s_axi_awready) begin
          aw_got <= 1'b1;
          awaddr_q <= s_axi_awaddr;
        end
        if (s_axi_wvalid && s_axi_wready) begin
          w_got <= 1'b1;
          wdata_q <= s_axi_wdata;
        end
      end

      // req rises the cycle after the payload is latched, and stays high
      // through CMD_REQ. It falls once the phase leaves CMD_REQ.
      cmd_phase <= phase_next;
      cmd_req <= (cmd_phase == CMD_REQ);

      if (rvalid && s_axi_rready)
        rvalid <= 1'b0;
      if (s_axi_arvalid && s_axi_arready) begin
        rvalid <= 1'b1;
        case (s_axi_araddr[7:2])
          6'h00: rdata <= {29'd0, axi_out_en, 2'b00};
          6'h01: rdata <= axi_start_sec[31:0];
          6'h02: rdata <= {16'd0, axi_start_sec[47:32]};
          6'h03: rdata <= axi_start_ns;
          6'h04: rdata <= axi_period_ns;
          6'h05: rdata <= {16'd0, axi_count};
          6'h06: rdata <= axi_width_ns;
          6'h07: rdata <= status_rd;
          6'h08: rdata <= ID_VALUE;
          default: rdata <= 32'd0;
        endcase
      end
    end
  end

  // --------------------------------------------------------------------------
  // TOD-domain scheduler
  // --------------------------------------------------------------------------

  (* ASYNC_REG = "TRUE" *) reg cmd_req_meta = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg cmd_req_d = 1'b0;

  (* ASYNC_REG = "TRUE" *) reg out_en_meta_t = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg out_en_sync = 1'b0;

  reg         armed = 1'b0;
  reg         pulsing = 1'b0;
  reg         start_past = 1'b0;
  reg         time_step = 1'b0;
  reg         param_err = 1'b0;
  reg         continuous = 1'b0;
  reg  [15:0] left = 16'd0;
  reg  [47:0] next_sec = 48'd0;
  reg  [31:0] next_ns = 32'd0;
  reg  [47:0] end_sec = 48'd0;
  reg  [31:0] end_ns = 32'd0;
  reg  [31:0] period_q = 32'd0;
  reg  [31:0] width_q = 32'd0;
  reg  [47:0] last_sec = 48'd0;
  reg  [31:0] last_ns = 32'd0;
  reg         seen_tod = 1'b0;

  reg  [1:0]  st_phase = ST_IDLE;
  reg  [31:0] stat_send = 32'hffffffff;
  reg         stat_req = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg stat_ack_meta = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg stat_ack_d = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg stat_req_meta = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg stat_req_d = 1'b0;
  reg         stat_ack_axi = 1'b0;

  // [31:16] pulses still to start, [5] continuous, [4] param_err,
  // [3] pulse high, [2] time_step, [1] start_past, [0] armed. Bit 6 is
  // filled on the AXI side with cmd_busy.
  wire [31:0] stat_live = {left, 10'd0, continuous, param_err, pulsing & out_en_sync,
                           time_step, start_past, armed};

  wire        step_now;

  function time_ge;
    input [47:0] sec_a;
    input [31:0] ns_a;
    input [47:0] sec_b;
    input [31:0] ns_b;
    begin
      time_ge = (sec_a > sec_b) || ((sec_a == sec_b) && (ns_a >= ns_b));
    end
  endfunction

  function automatic is_step;
    input [47:0] sec_n;
    input [31:0] ns_n;
    input [47:0] sec_p;
    input [31:0] ns_p;
    reg   [31:0] wrapped;
    begin
      if ((sec_n < sec_p) || ((sec_n == sec_p) && (ns_n < ns_p)))
        is_step = 1'b1;
      else if (sec_n == sec_p)
        is_step = (ns_n - ns_p) > STEP_NS;
      else if (sec_n == (sec_p + 48'd1)) begin
        wrapped = (NS_PER_SEC - ns_p) + ns_n;
        is_step = wrapped > STEP_NS;
      end else
        is_step = 1'b1;
    end
  endfunction

  assign step_now = seen_tod && is_step(tod_sec, tod_ns, last_sec, last_ns);

  function automatic bad_param;
    input [31:0] start_ns_i;
    input [31:0] period_i;
    input [31:0] width_i;
    begin
      bad_param = send_bad ||
                  (start_ns_i >= NS_PER_SEC) ||
                  (period_i == 32'd0) || (period_i > NS_PER_SEC) ||
                  (width_i == 32'd0) || (width_i >= period_i);
    end
  endfunction

  always @(posedge tod_clk) begin
    if (!tod_resetn) begin
      cmd_req_meta <= 1'b0;
      cmd_req_d <= 1'b0;
      cmd_ack_tod <= 1'b0;
      out_en_meta_t <= 1'b0;
      out_en_sync <= 1'b0;
      armed <= 1'b0;
      pulsing <= 1'b0;
      start_past <= 1'b0;
      time_step <= 1'b0;
      param_err <= 1'b0;
      continuous <= 1'b0;
      left <= 16'd0;
      seen_tod <= 1'b0;
      st_phase <= ST_IDLE;
      stat_send <= 32'hffffffff;
      stat_req <= 1'b0;
      stat_ack_meta <= 1'b0;
      stat_ack_d <= 1'b0;
    end else begin
      cmd_req_meta <= cmd_req;
      cmd_req_d <= cmd_req_meta;
      out_en_meta_t <= out_en_launch;
      out_en_sync <= out_en_meta_t;
      stat_ack_meta <= stat_ack_axi;
      stat_ack_d <= stat_ack_meta;

      last_sec <= tod_sec;
      last_ns <= tod_ns;
      seen_tod <= 1'b1;

      // Sample the command the cycle after req is seen, so send_* has been
      // stable on this clock. Ack stays high until req falls.
      if (!cmd_ack_tod && cmd_req_d) begin
        cmd_ack_tod <= 1'b1;
        if (!cmd_arm) begin
          armed <= 1'b0;
          pulsing <= 1'b0;
        end else if (bad_param(send_ns, send_period, send_width)) begin
          armed <= 1'b0;
          pulsing <= 1'b0;
          param_err <= 1'b1;
          start_past <= 1'b0;
          time_step <= 1'b0;
          continuous <= 1'b0;
          left <= 16'd0;
        end else if (time_ge(tod_sec, tod_ns, send_sec, send_ns)) begin
          armed <= 1'b0;
          pulsing <= 1'b0;
          start_past <= 1'b1;
          param_err <= 1'b0;
          time_step <= 1'b0;
          continuous <= 1'b0;
          left <= 16'd0;
        end else begin
          armed <= 1'b1;
          pulsing <= 1'b0;
          param_err <= 1'b0;
          start_past <= 1'b0;
          time_step <= 1'b0;
          continuous <= (send_count == 16'd0);
          left <= send_count;
          next_sec <= send_sec;
          next_ns <= send_ns;
          period_q <= send_period;
          width_q <= send_width;
        end
      end else if (cmd_ack_tod && !cmd_req_d) begin
        cmd_ack_tod <= 1'b0;
      end else if (step_now && (armed || pulsing)) begin
        armed <= 1'b0;
        pulsing <= 1'b0;
        time_step <= 1'b1;
        continuous <= 1'b0;
        left <= 16'd0;
      end else if (pulsing && time_ge(tod_sec, tod_ns, end_sec, end_ns)) begin
        pulsing <= 1'b0;
      end else if (armed && !pulsing && time_ge(tod_sec, tod_ns, next_sec, next_ns)) begin
        pulsing <= 1'b1;
        begin : schedule_next
          reg [32:0] sum_w;
          reg [32:0] sum_p;
          sum_w = {1'b0, next_ns} + {1'b0, width_q};
          if (sum_w >= {1'b0, NS_PER_SEC}) begin
            end_sec <= next_sec + 48'd1;
            end_ns <= sum_w[31:0] - NS_PER_SEC;
          end else begin
            end_sec <= next_sec;
            end_ns <= sum_w[31:0];
          end
          sum_p = {1'b0, next_ns} + {1'b0, period_q};
          if (sum_p >= {1'b0, NS_PER_SEC}) begin
            next_sec <= next_sec + 48'd1;
            next_ns <= sum_p[31:0] - NS_PER_SEC;
          end else begin
            next_ns <= sum_p[31:0];
          end
        end
        if (!continuous) begin
          if (left <= 16'd1) begin
            armed <= 1'b0;
            left <= 16'd0;
          end else begin
            left <= left - 16'd1;
          end
        end
      end

      // Push a status snapshot after it has been stable for a cycle.
      if (st_phase == ST_IDLE && !stat_ack_d && (stat_live != stat_send)) begin
        stat_send <= stat_live;
        st_phase <= ST_LOAD;
      end else if (st_phase == ST_LOAD) begin
        stat_req <= 1'b1;
        st_phase <= ST_REQ;
      end else if (st_phase == ST_REQ && stat_ack_d) begin
        stat_req <= 1'b0;
        st_phase <= ST_IDLE;
      end
    end
  end

  // Status handshake, AXI side. status_q updates only from a stable snapshot.
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      stat_req_meta <= 1'b0;
      stat_req_d <= 1'b0;
      stat_ack_axi <= 1'b0;
      status_q <= 32'd0;
    end else begin
      stat_req_meta <= stat_req;
      stat_req_d <= stat_req_meta;
      if (!stat_ack_axi && stat_req_d) begin
        status_q <= stat_send;
        stat_ack_axi <= 1'b1;
      end else if (stat_ack_axi && !stat_req_d) begin
        stat_ack_axi <= 1'b0;
      end
    end
  end

  assign pulse    = pulsing & out_en_sync;
  assign pulse_en = out_en_sync;

endmodule
