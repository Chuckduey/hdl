###############################################################################
## SFP0 10GbE + IEEE 1588 (PTP) for ZCU102
##
## Sourced from system_bd.tcl AFTER zcu102_system_bd.tcl.
## Quad 229 is unused. Leave it free so this design does not share a GT quad
## with an FMC mezzanine.
##
## Hardware facts (UG1182, ZCU102):
##   - SFP0 cage  -> GTH quad 230 (Quad_X1Y3), channel GTHE4_CHANNEL_X1Y12
##   - GT refclk  -> MGTREFCLK0 of quad 230 (C8/C7), driven by the U56 SI570 via
##                   U51 (156.25 MHz at power up)   <-- NOT the 300 MHz sysclk
##   - SFP0_TX_DISABLE -> PL pin A12 (handled in system_top.v)
##
## Architecture (Linux xilinx_axienet "xxv" + hardware time stamping):
##
##   xxv_ethernet_0 (10G MAC+PCS/PMA, user FIFO, 1588 two-step)
##      axis_tx_0  <- sfp_ptp_tx_glue <- axi_sfp_dma/M_AXIS_MM2S
##      axis_rx_0  -> axi_sfp_dma/S_AXIS_S2MM
##      s_axi      <- sys_cpu_clk (PS M_AXI_HPM0)
##   axi_sfp_dma           : scatter-gather DMA, memory via PS S_AXI_HP0_FPD
##   axi_sfp_txts_fifo     : AXI4-Stream FIFO (TX control words out / TX
##                           timestamps in), tx_clk <-> sys_cpu_clk by CDC
##   axi_sfp_rxts_fifo     : AXI4-Stream FIFO (RX timestamps in)
##   ptp_1588_timer_syncer : free running 250 MHz (pl_clk1) 1588 timer that is
##                           synchronised into the TX and RX MAC clock domains
##                           (CORE_CONFIGURATION 1 = port timers are CONTINUOUSLY
##                           re-synchronised to the system timer, PG210)
##   ptp_pulse_sched_0     : hardware pulse scheduler. Compares tx_tod (port
##                           time, tracks the PHC) and pulses DS38 + J55.1.
##                           CPU address 0x84B40000.
##
## Clock domains
##   sys_cpu_clk    (pl_clk0, 100 MHz)    AXI-Lite, FIFOs, DMA lite, DRP clock
##   sfp_core_clk   (tx_clk_out, 156.25)  MAC AXI-stream (TX *and* RX, because
##                                        rx_core_clk is tied to tx_clk_out),
##                                        DMA data, PS HP0 port, TX *and* RX
##                                        timestamp glue (PG210: rx_ptp_tstamp_*
##                                        are in the rx_core_clk domain)
##   sfp_rx_clk     (rx_clk_out, 156.25)  recovered RX clock: ONLY the timer
##                                        syncer RX port timer and the MAC's
##                                        ctl_rx_systemtimerin use it
##   sys_250m_clk   (pl_clk1, 250 MHz)    PTP timer (ptp_xilinx.c assumes 4 ns).
##                                    The carrier already drives this net from
##                                    pl_clk1. Do not connect that pin again.
###############################################################################

## ---------------------------------------------------------------------------
## RTL glue (referenced as BD module cells)
## ---------------------------------------------------------------------------

set sfp_src_dir [file normalize [file dirname [info script]]]

add_files -norecurse -fileset sources_1 [list \
  "$sfp_src_dir/sfp10g_ptp_tx_glue.v" \
  "$sfp_src_dir/sfp10g_ptp_rx_glue.v" \
  "$sfp_src_dir/ptp_pulse_sched.v" ]
update_compile_order -fileset sources_1

## ---------------------------------------------------------------------------
## 10G Ethernet subsystem
## ---------------------------------------------------------------------------

ad_ip_instance xxv_ethernet xxv_ethernet_0 [list \
  CORE {Ethernet MAC+PCS/PMA 64-bit} \
  LINE_RATE 10 \
  BASE_R_KR BASE-R \
  GT_TYPE GTH \
  GT_GROUP_SELECT Quad_X1Y3 \
  GT_REF_CLK_FREQ 156.25 \
  GT_DRP_CLK 100.00 \
  INCLUDE_SHARED_LOGIC 1 \
  INCLUDE_AXI4_INTERFACE 1 \
  INCLUDE_STATISTICS_COUNTERS 1 \
  INCLUDE_USER_FIFO 1 \
  ENABLE_TIME_STAMPING 1 \
  PTP_OPERATION_MODE 2 \
]

# sanity check: the GT must land on SFP0 (GTHE4_CHANNEL_X1Y12)
if {[get_property CONFIG.LANE1_GT_LOC [get_bd_cells xxv_ethernet_0]] ne "X1Y12"} {
  error "xxv_ethernet_0: LANE1_GT_LOC is [get_property CONFIG.LANE1_GT_LOC [get_bd_cells xxv_ethernet_0]], expected X1Y12 (SFP0)"
}

## external ports : 156.25 MHz GT reference clock + serial lane

set sfp0_gt_ref_clk_port [create_bd_intf_port -mode Slave \
  -vlnv xilinx.com:interface:diff_clock_rtl:1.0 sfp0_gt_ref_clk]
set_property CONFIG.FREQ_HZ 156250000 $sfp0_gt_ref_clk_port

set sfp0_gt_port [create_bd_intf_port -mode Master \
  -vlnv xilinx.com:interface:gt_rtl:1.0 sfp0_gt]

connect_bd_intf_net $sfp0_gt_ref_clk_port [get_bd_intf_pins xxv_ethernet_0/gt_ref_clk]
connect_bd_intf_net [get_bd_intf_pins xxv_ethernet_0/gt_serial_port] $sfp0_gt_port

## clocks that come out of the core

ad_connect sfp_core_clk xxv_ethernet_0/tx_clk_out_0
ad_connect sfp_core_clk xxv_ethernet_0/rx_core_clk_0
ad_connect sfp_rx_clk   xxv_ethernet_0/rx_clk_out_0

## DRP / free running clock and system reset

ad_connect sys_cpu_clk   xxv_ethernet_0/dclk
ad_connect sys_cpu_reset xxv_ethernet_0/sys_reset

## resets generated in the MAC clock domains

ad_ip_instance proc_sys_reset sfp_tx_rstgen
ad_connect sfp_core_clk                     sfp_tx_rstgen/slowest_sync_clk
ad_connect xxv_ethernet_0/user_tx_reset_0   sfp_tx_rstgen/ext_reset_in
ad_connect sfp_core_resetn                  sfp_tx_rstgen/peripheral_aresetn

# NOTE: there is intentionally no reset generator for sfp_rx_clk any more.  The
# RX timestamp glue runs in the rx_core_clk (= sfp_core_clk) domain, see below.

## static tie-offs on the core

ad_ip_instance xlconstant sfp_txoutclksel [list CONST_VAL 5 CONST_WIDTH 3]
ad_ip_instance xlconstant sfp_rxoutclksel [list CONST_VAL 5 CONST_WIDTH 3]
ad_connect sfp_txoutclksel/dout xxv_ethernet_0/txoutclksel_in_0
ad_connect sfp_rxoutclksel/dout xxv_ethernet_0/rxoutclksel_in_0

ad_connect GND xxv_ethernet_0/rx_reset_0
ad_connect GND xxv_ethernet_0/tx_reset_0
ad_connect GND xxv_ethernet_0/gtwiz_reset_tx_datapath_0
ad_connect GND xxv_ethernet_0/gtwiz_reset_rx_datapath_0
ad_connect GND xxv_ethernet_0/qpllreset_in_0
ad_connect GND xxv_ethernet_0/pm_tick_0
ad_connect GND xxv_ethernet_0/ctl_tx_send_idle_0
ad_connect GND xxv_ethernet_0/ctl_tx_send_lfi_0
ad_connect GND xxv_ethernet_0/ctl_tx_send_rfi_0
ad_connect GND xxv_ethernet_0/tx_preamblein_0

## ---------------------------------------------------------------------------
## DMA (scatter-gather, 64 bit streams, 128 bit memory side)
## ---------------------------------------------------------------------------

ad_ip_instance axi_dma axi_sfp_dma [list \
  c_include_sg 1 \
  c_sg_include_stscntrl_strm 0 \
  c_sg_length_width 16 \
  c_include_mm2s 1 \
  c_include_s2mm 1 \
  c_include_mm2s_dre 1 \
  c_include_s2mm_dre 1 \
  c_m_axi_mm2s_data_width 128 \
  c_m_axi_s2mm_data_width 128 \
  c_m_axis_mm2s_tdata_width 64 \
  c_s_axis_s2mm_tdata_width 64 \
  c_mm2s_burst_size 16 \
  c_s2mm_burst_size 16 \
]

## ---------------------------------------------------------------------------
## TX glue, timestamp FIFOs and clock domain crossing
## ---------------------------------------------------------------------------

create_bd_cell -type module -reference sfp10g_ptp_tx_glue sfp_ptp_tx_glue
create_bd_cell -type module -reference sfp10g_ptp_rx_glue sfp_ptp_rx_glue

# TX control words + TX timestamps (driver: "axififo-connected")
ad_ip_instance axi_fifo_mm_s axi_sfp_txts_fifo [list \
  C_USE_TX_DATA 1 \
  C_USE_TX_CTRL 0 \
  C_USE_RX_DATA 1 \
  C_TX_FIFO_DEPTH 512 \
  C_RX_FIFO_DEPTH 512 \
]

# RX timestamps (driver: "xlnx,rxtsfifo")
ad_ip_instance axi_fifo_mm_s axi_sfp_rxts_fifo [list \
  C_USE_TX_DATA 0 \
  C_USE_TX_CTRL 0 \
  C_USE_RX_DATA 1 \
  C_RX_FIFO_DEPTH 2048 \
]

# sys_cpu_clk -> sfp_core_clk (TX control words)
ad_ip_instance axis_clock_converter sfp_txctl_cdc [list \
  TDATA_NUM_BYTES 4 \
  HAS_TLAST 1 \
]
# sfp_core_clk -> sys_cpu_clk (TX timestamps)
ad_ip_instance axis_clock_converter sfp_txts_cdc [list \
  TDATA_NUM_BYTES 4 \
  HAS_TLAST 1 \
]
# sfp_core_clk (= rx_core_clk) -> sys_cpu_clk (RX timestamps)
ad_ip_instance axis_clock_converter sfp_rxts_cdc [list \
  TDATA_NUM_BYTES 4 \
  HAS_TLAST 1 \
]

## frame data path : DMA -> glue -> MAC, MAC -> DMA

ad_connect axi_sfp_dma/M_AXIS_MM2S  sfp_ptp_tx_glue/s_axis_tx
ad_connect sfp_ptp_tx_glue/m_axis_tx xxv_ethernet_0/axis_tx_0
ad_connect xxv_ethernet_0/axis_rx_0 axi_sfp_dma/S_AXIS_S2MM

## glue clocks / resets

ad_connect sfp_core_clk    sfp_ptp_tx_glue/tx_clk
ad_connect sfp_core_resetn sfp_ptp_tx_glue/tx_resetn
# PG210: rx_ptp_tstamp_out / rx_ptp_tstamp_valid_out are in the rx_core_clk
# domain (valid on the SOP cycle of axis_rx).  rx_core_clk_0 is tied to
# sfp_core_clk above, so the RX glue MUST run on sfp_core_clk.  (An earlier
# version clocked it from rx_clk_out, a different, asynchronous clock; that
# sampled the timestamp strobe in the wrong domain and corrupted the records.)
ad_connect sfp_core_clk    sfp_ptp_rx_glue/rx_clk
ad_connect sfp_core_resetn sfp_ptp_rx_glue/rx_resetn

## TX control words : FIFO (cpu clk) -> CDC -> glue (tx clk)

ad_connect axi_sfp_txts_fifo/AXI_STR_TXD sfp_txctl_cdc/S_AXIS
ad_connect sfp_txctl_cdc/M_AXIS          sfp_ptp_tx_glue/s_axis_txctl
ad_connect sys_cpu_clk     sfp_txctl_cdc/s_axis_aclk
ad_connect sys_cpu_resetn  sfp_txctl_cdc/s_axis_aresetn
ad_connect sfp_core_clk    sfp_txctl_cdc/m_axis_aclk
ad_connect sfp_core_resetn sfp_txctl_cdc/m_axis_aresetn

## TX timestamps : glue (tx clk) -> CDC -> FIFO (cpu clk)

ad_connect sfp_ptp_tx_glue/m_axis_txts   sfp_txts_cdc/S_AXIS
ad_connect sfp_txts_cdc/M_AXIS           axi_sfp_txts_fifo/AXI_STR_RXD
ad_connect sfp_core_clk    sfp_txts_cdc/s_axis_aclk
ad_connect sfp_core_resetn sfp_txts_cdc/s_axis_aresetn
ad_connect sys_cpu_clk     sfp_txts_cdc/m_axis_aclk
ad_connect sys_cpu_resetn  sfp_txts_cdc/m_axis_aresetn

## RX timestamps : glue (rx_core_clk = sfp_core_clk) -> CDC -> FIFO (cpu clk)

ad_connect sfp_ptp_rx_glue/m_axis_rxts   sfp_rxts_cdc/S_AXIS
ad_connect sfp_rxts_cdc/M_AXIS           axi_sfp_rxts_fifo/AXI_STR_RXD
ad_connect sfp_core_clk    sfp_rxts_cdc/s_axis_aclk
ad_connect sfp_core_resetn sfp_rxts_cdc/s_axis_aresetn
ad_connect sys_cpu_clk     sfp_rxts_cdc/m_axis_aclk
ad_connect sys_cpu_resetn  sfp_rxts_cdc/m_axis_aresetn

## MAC 1588 side-band

ad_connect sfp_ptp_tx_glue/tx_ptp_1588op xxv_ethernet_0/tx_ptp_1588op_in_0
ad_connect sfp_ptp_tx_glue/tx_ptp_tag    xxv_ethernet_0/tx_ptp_tag_field_in_0
ad_connect xxv_ethernet_0/tx_ptp_tstamp_valid_out_0 sfp_ptp_tx_glue/ptp_tsval
ad_connect xxv_ethernet_0/tx_ptp_tstamp_tag_out_0   sfp_ptp_tx_glue/ptp_tstag
ad_connect xxv_ethernet_0/tx_ptp_tstamp_out_0       sfp_ptp_tx_glue/ptp_tsdat
ad_connect xxv_ethernet_0/rx_ptp_tstamp_valid_out_0 sfp_ptp_rx_glue/ptp_tsval
ad_connect xxv_ethernet_0/rx_ptp_tstamp_out_0       sfp_ptp_rx_glue/ptp_tsdat

## ---------------------------------------------------------------------------
## IEEE 1588 timer + time-of-day distribution
## ---------------------------------------------------------------------------

# ptp_xilinx.c (ADI linux) hard-codes a 4 ns timer period -> 250 MHz = pl_clk1.
# zcu102_system_bd.tcl already connects pl_clk1 to net sys_250m_clk. The AD9083
# block design disconnects that pin (it drives sys_250m_clk from a clock wizard
# instead). This project has no AD9083 block, so pl_clk1 stays on sys_250m_clk.
# connect_bd_net of a new net onto that pin fails with BD 41-72.
#
# CORE_CONFIGURATION / RESYNC_CLK_PERIOD follow the AMD reference (PG210,
# "Software Driver Initialization", step 6, soft XXV Ethernet):
#   CORE_CONFIGURATION 1   port timers are kept continuously in sync with the
#                          system timer (0 = port timers free-run: they drift
#                          4..9 ppm against the system timer, measured)
#   RESYNC_CLK_PERIOD 6400 resync clock period in ps; 6400 = 156.25 MHz, the
#                          10G / 64-bit MAC clock
ad_ip_instance ptp_1588_timer_syncer ptp_1588_timer_syncer_0 [list \
  TS_CLK_PERIOD 4.000 \
  CORE_CONFIGURATION 1 \
]

# The syncer is a hidden IP and the property set differs between Vivado
# releases: set these only if they exist, and print what we ended up with so
# the build log shows it.
set sfp_syncer [get_bd_cells ptp_1588_timer_syncer_0]
if {[lsearch -exact [list_property $sfp_syncer] CONFIG.RESYNC_CLK_PERIOD] >= 0} {
  set_property CONFIG.RESYNC_CLK_PERIOD 6400 $sfp_syncer
} else {
  puts "WARNING: SFP-PTP: ptp_1588_timer_syncer has no CONFIG.RESYNC_CLK_PERIOD in this Vivado release (wanted 6400)"
}
foreach sfp_p {CORE_CONFIGURATION RESYNC_CLK_PERIOD CORE_MODE NUM_PORTS TIMER_FORMAT ENABLE_EXT_TOD_BUS TS_CLK_PERIOD AXI4LITE_FREQ} {
  if {[lsearch -exact [list_property $sfp_syncer] CONFIG.$sfp_p] >= 0} {
    puts "SFP-PTP: ptp_1588_timer_syncer_0 CONFIG.$sfp_p = [get_property CONFIG.$sfp_p $sfp_syncer]"
  }
}

ad_ip_instance proc_sys_reset sfp_ptp_ts_rstgen
ad_connect sys_250m_clk                     sfp_ptp_ts_rstgen/slowest_sync_clk
ad_connect sys_ps8/pl_resetn0               sfp_ptp_ts_rstgen/ext_reset_in
ad_connect sys_250m_clk                     ptp_1588_timer_syncer_0/ts_clk
ad_connect sfp_ptp_ts_rstgen/peripheral_reset ptp_1588_timer_syncer_0/ts_rst

# port-side clocks / resets / clock periods (sampled by the syncer)
ad_connect sfp_core_clk                   ptp_1588_timer_syncer_0/tx_phy_clk_0
ad_connect sfp_rx_clk                     ptp_1588_timer_syncer_0/rx_phy_clk_0
ad_connect xxv_ethernet_0/user_tx_reset_0 ptp_1588_timer_syncer_0/tx_phy_rst_0
ad_connect xxv_ethernet_0/user_rx_reset_0 ptp_1588_timer_syncer_0/rx_phy_rst_0
ad_connect xxv_ethernet_0/tx_period_ns_0  ptp_1588_timer_syncer_0/core_tx0_period_0
ad_connect xxv_ethernet_0/rx_period_ns_0  ptp_1588_timer_syncer_0/core_rx0_period_0

# time of day {sec[47:0], ns[31:0]} from the syncer into the MAC (TX and RX)
ad_ip_instance xlconcat sfp_tx_tod_concat [list NUM_PORTS 2 IN0_WIDTH 32 IN1_WIDTH 48]
ad_ip_instance xlconcat sfp_rx_tod_concat [list NUM_PORTS 2 IN0_WIDTH 32 IN1_WIDTH 48]

ad_connect ptp_1588_timer_syncer_0/tx_tod_ns_0  sfp_tx_tod_concat/In0
ad_connect ptp_1588_timer_syncer_0/tx_tod_sec_0 sfp_tx_tod_concat/In1
ad_connect sfp_tx_tod_concat/dout               xxv_ethernet_0/ctl_tx_systemtimerin_0

ad_connect ptp_1588_timer_syncer_0/rx_tod_ns_0  sfp_rx_tod_concat/In0
ad_connect ptp_1588_timer_syncer_0/rx_tod_sec_0 sfp_rx_tod_concat/In1
ad_connect sfp_rx_tod_concat/dout               xxv_ethernet_0/ctl_rx_systemtimerin_0

## ---------------------------------------------------------------------------
## PS connections
## ---------------------------------------------------------------------------

# DMA memory side -> PS HP0 (156.25 MHz domain, same as the DMA)
ad_mem_hp0_interconnect sfp_core_clk sys_ps8/S_AXI_HP0_FPD
ad_mem_hp0_interconnect sfp_core_clk axi_sfp_dma/M_AXI_SG
ad_mem_hp0_interconnect sfp_core_clk axi_sfp_dma/M_AXI_MM2S
ad_mem_hp0_interconnect sfp_core_clk axi_sfp_dma/M_AXI_S2MM

# register maps (+0x40000000 on ZynqMP for the 0x44xxxxxx range, see ad_cpu_interconnect)
ad_cpu_interconnect 0x44B00000 xxv_ethernet_0
ad_cpu_interconnect 0x44B10000 ptp_1588_timer_syncer_0
ad_cpu_interconnect 0x44B20000 axi_sfp_txts_fifo
ad_cpu_interconnect 0x44B30000 axi_sfp_rxts_fifo
ad_cpu_interconnect 0x7c420000 axi_sfp_dma

# ad_cpu_interconnect cannot resolve the (multi-reset) ASSOCIATED_RESET of the
# AXI4-Stream FIFOs, connect their AXI-Lite reset explicitly
ad_connect sys_cpu_resetn axi_sfp_txts_fifo/s_axi_aresetn
ad_connect sys_cpu_resetn axi_sfp_rxts_fifo/s_axi_aresetn

# ps-14/15 -> PL IRQ 110 and 111. Keep these indexes; the device tree uses them.
ad_cpu_interrupt ps-14 mb-14 axi_sfp_dma/mm2s_introut
ad_cpu_interrupt ps-15 mb-15 axi_sfp_dma/s2mm_introut

## ---------------------------------------------------------------------------
## Hardware pulse scheduler (DS38 and J55 pin 1)
## ---------------------------------------------------------------------------

create_bd_cell -type module -reference ptp_pulse_sched ptp_pulse_sched_0

ad_connect sfp_core_clk    ptp_pulse_sched_0/tod_clk
ad_connect sfp_core_resetn ptp_pulse_sched_0/tod_resetn
ad_connect ptp_1588_timer_syncer_0/tx_tod_ns_0  ptp_pulse_sched_0/tod_ns
ad_connect ptp_1588_timer_syncer_0/tx_tod_sec_0 ptp_pulse_sched_0/tod_sec

create_bd_port -dir O ptp_hw_pulse
create_bd_port -dir O ptp_hw_pulse_en
connect_bd_net [get_bd_pins ptp_pulse_sched_0/pulse] [get_bd_ports ptp_hw_pulse]
connect_bd_net [get_bd_pins ptp_pulse_sched_0/pulse_en] [get_bd_ports ptp_hw_pulse_en]

if {[get_bd_intf_pins -quiet ptp_pulse_sched_0/s_axi] eq ""} {
  error "ptp_pulse_sched_0 has no s_axi interface. Interfaces: [get_bd_intf_pins -quiet ptp_pulse_sched_0/*]"
}
ad_cpu_interconnect 0x44B40000 ptp_pulse_sched_0
if {[get_bd_addr_segs -quiet sys_ps8/Data/SEG_data_ptp_pulse_sched_0] eq ""} {
  error "ptp_pulse_sched_0 was not mapped. Cell segments: [get_bd_addr_segs -quiet -of_objects [get_bd_cells ptp_pulse_sched_0]]"
}
