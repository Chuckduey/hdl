// ***************************************************************************
// ***************************************************************************
// SFP0 10GbE / IEEE-1588 RX glue logic (rx_core_clk domain).
//
// CLOCKING: per PG210 rx_ptp_tstamp_out / rx_ptp_tstamp_valid_out are in the
// rx_core_clk domain (the same domain as the RX AXI4-Stream, valid on the SOP
// cycle).  In this design rx_core_clk is tied to tx_clk_out (sfp_core_clk), so
// the "rx_clk" port of this module MUST be connected to sfp_core_clk, NOT to
// rx_clk_out (the recovered line clock, a different asynchronous clock).
//
// The 10G/25G Ethernet Subsystem returns one RX timestamp (rx_ptp_tstamp_out,
// 80-bit ToD {sec[47:0], ns[31:0]}, valid on the SOP cycle) for every received
// frame.  The Linux "xilinx_axienet" driver expects one 3-word record per
// frame in the RX timestamp AXI4-Stream FIFO:
//     word 0 : nanoseconds
//     word 1 : seconds[31:0]
//     word 2 : 0 (unused)
// ***************************************************************************
// ***************************************************************************

`timescale 1ns/100ps

module sfp10g_ptp_rx_glue (

  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 rx_clk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF m_axis_rxts, ASSOCIATED_RESET rx_resetn" *)
  input             rx_clk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 rx_resetn RST" *)
  (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
  input             rx_resetn,

  input             ptp_tsval,
  input  [79:0]     ptp_tsdat,

  output [31:0]     m_axis_rxts_tdata,
  output            m_axis_rxts_tvalid,
  output            m_axis_rxts_tlast,
  input             m_axis_rxts_tready,

  output reg        ts_overflow
);

  reg  [ 1:0] ts_cnt = 2'd0;
  reg  [31:0] ts_w0  = 32'd0;
  reg  [31:0] ts_w1  = 32'd0;

  assign m_axis_rxts_tvalid = (ts_cnt != 2'd0);
  assign m_axis_rxts_tlast  = (ts_cnt == 2'd1);
  assign m_axis_rxts_tdata  = (ts_cnt == 2'd3) ? ts_w0 :
                              (ts_cnt == 2'd2) ? ts_w1 : 32'h0;

  always @(posedge rx_clk) begin
    if (rx_resetn == 1'b0) begin
      ts_cnt      <= 2'd0;
      ts_overflow <= 1'b0;
    end else begin
      if (m_axis_rxts_tvalid & m_axis_rxts_tready) begin
        ts_cnt <= ts_cnt - 2'd1;
      end
      if (ptp_tsval) begin
        if (ts_cnt == 2'd0 || (ts_cnt == 2'd1 && m_axis_rxts_tready)) begin
          ts_w0  <= ptp_tsdat[31:0];
          ts_w1  <= ptp_tsdat[63:32];
          ts_cnt <= 2'd3;
        end else begin
          ts_overflow <= 1'b1;
        end
      end
    end
  end

endmodule
