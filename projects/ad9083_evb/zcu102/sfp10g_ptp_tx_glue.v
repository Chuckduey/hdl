// ***************************************************************************
// ***************************************************************************
// SFP0 10GbE / IEEE-1588 TX glue logic (tx_clk_out domain).
//
// Sits between the AXI DMA (MM2S) and the 10G/25G Ethernet Subsystem TX AXI4
// stream and implements the PL half of the Linux "xilinx_axienet" (xxv)
// hardware time-stamping protocol:
//
//  1. TX control words
//     For EVERY frame the driver pushes one 32-bit control word into the
//     TX-timestamp AXI4-Stream FIFO before it starts the DMA:
//        [1:0]   op  (0 = no-op, 1 = one-step, 2 = two-step)
//        [31:16] tag
//     This module pops exactly one control word per frame (at the first beat
//     of the frame) and drives tx_ptp_1588op / tx_ptp_tag of the MAC during
//     that first beat only.  The MAC is built for two-step operation, so
//     one-step requests are demoted to no-op.
//
//  2. TX timestamps
//     When the MAC returns a two-step timestamp (valid/tag/80-bit ToD) it is
//     packed into a 3-beat AXI4-Stream packet toward the TX-timestamp FIFO:
//        beat 0 : nanoseconds
//        beat 1 : seconds[31:0]
//        beat 2 : {tag[15:0], 16'h0}
//
//  The frame data path is a pure pass-through (no added latency).
// ***************************************************************************
// ***************************************************************************

`timescale 1ns/100ps

module sfp10g_ptp_tx_glue (

  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 tx_clk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis_tx:m_axis_tx:s_axis_txctl:m_axis_txts, ASSOCIATED_RESET tx_resetn" *)
  input             tx_clk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 tx_resetn RST" *)
  (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
  input             tx_resetn,

  // frame data in (from AXI DMA MM2S)
  input  [63:0]     s_axis_tx_tdata,
  input  [ 7:0]     s_axis_tx_tkeep,
  input             s_axis_tx_tlast,
  input             s_axis_tx_tvalid,
  output            s_axis_tx_tready,

  // frame data out (to xxv_ethernet axis_tx_0)
  output [63:0]     m_axis_tx_tdata,
  output [ 7:0]     m_axis_tx_tkeep,
  output            m_axis_tx_tlast,
  output            m_axis_tx_tuser,
  output            m_axis_tx_tvalid,
  input             m_axis_tx_tready,

  // TX control words (from TX-timestamp FIFO, already in tx_clk domain)
  input  [31:0]     s_axis_txctl_tdata,
  input             s_axis_txctl_tvalid,
  output            s_axis_txctl_tready,

  // MAC 1588 control
  output [ 1:0]     tx_ptp_1588op,
  output [15:0]     tx_ptp_tag,

  // MAC two-step timestamp return
  input             ptp_tsval,
  input  [15:0]     ptp_tstag,
  input  [79:0]     ptp_tsdat,

  // TX timestamp packets (to TX-timestamp FIFO, tx_clk domain)
  output [31:0]     m_axis_txts_tdata,
  output            m_axis_txts_tvalid,
  output            m_axis_txts_tlast,
  input             m_axis_txts_tready,

  // sticky status (a timestamp was lost because the previous one was still
  // being emitted)
  output reg        ts_overflow
);

  // ---------------------------------------------------------------------
  // data path pass-through
  // ---------------------------------------------------------------------

  assign m_axis_tx_tdata  = s_axis_tx_tdata;
  assign m_axis_tx_tkeep  = s_axis_tx_tkeep;
  assign m_axis_tx_tlast  = s_axis_tx_tlast;
  assign m_axis_tx_tuser  = 1'b0;
  assign m_axis_tx_tvalid = s_axis_tx_tvalid;
  assign s_axis_tx_tready = m_axis_tx_tready;

  // ---------------------------------------------------------------------
  // start-of-frame detection and control word pop
  // ---------------------------------------------------------------------

  reg in_frame = 1'b0;

  wire beat_accepted = s_axis_tx_tvalid & m_axis_tx_tready;
  wire sop           = s_axis_tx_tvalid & ~in_frame;
  wire sop_accepted  = sop & m_axis_tx_tready;

  always @(posedge tx_clk) begin
    if (tx_resetn == 1'b0) begin
      in_frame <= 1'b0;
    end else if (beat_accepted) begin
      in_frame <= ~s_axis_tx_tlast;
    end
  end

  // The head of the control FIFO is presented during the whole SOP beat (until
  // the MAC accepts it) and consumed on the accepted SOP beat.  If no control
  // word is available the frame is sent without time-stamping.
  assign s_axis_txctl_tready = sop_accepted;

  wire        ctl_use = sop & s_axis_txctl_tvalid;
  wire [1:0]  ctl_op  = s_axis_txctl_tdata[1:0];

  assign tx_ptp_1588op = (ctl_use && ctl_op == 2'b10) ? 2'b10 : 2'b00;
  assign tx_ptp_tag    = (ctl_use && ctl_op == 2'b10) ? s_axis_txctl_tdata[31:16] : 16'h0000;

  // ---------------------------------------------------------------------
  // timestamp return -> 3 beat AXI4-Stream packet
  // ---------------------------------------------------------------------

  reg  [ 1:0] ts_cnt   = 2'd0;   // beats still to send
  reg  [31:0] ts_w0    = 32'd0;
  reg  [31:0] ts_w1    = 32'd0;
  reg  [31:0] ts_w2    = 32'd0;

  assign m_axis_txts_tvalid = (ts_cnt != 2'd0);
  assign m_axis_txts_tlast  = (ts_cnt == 2'd1);
  assign m_axis_txts_tdata  = (ts_cnt == 2'd3) ? ts_w0 :
                              (ts_cnt == 2'd2) ? ts_w1 : ts_w2;

  always @(posedge tx_clk) begin
    if (tx_resetn == 1'b0) begin
      ts_cnt      <= 2'd0;
      ts_overflow <= 1'b0;
    end else begin
      if (m_axis_txts_tvalid & m_axis_txts_tready) begin
        ts_cnt <= ts_cnt - 2'd1;
      end
      if (ptp_tsval) begin
        if (ts_cnt == 2'd0 || (ts_cnt == 2'd1 && m_axis_txts_tready)) begin
          ts_w0  <= ptp_tsdat[31:0];
          ts_w1  <= ptp_tsdat[63:32];
          ts_w2  <= {ptp_tstag, 16'h0000};
          ts_cnt <= 2'd3;
        end else begin
          ts_overflow <= 1'b1;
        end
      end
    end
  end

endmodule
