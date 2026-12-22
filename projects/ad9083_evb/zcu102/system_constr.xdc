
# ad9083

#input
set_property -dict {PACKAGE_PIN Y4 IOSTANDARD LVDS DIFF_TERM_ADV TERM_100 DQS_BIAS TRUE} [get_ports glblclk_p]
set_property -dict {PACKAGE_PIN Y3 IOSTANDARD LVDS DIFF_TERM_ADV TERM_100 DQS_BIAS TRUE} [get_ports glblclk_n]

set_property -dict {PACKAGE_PIN G8} [get_ports ref_clk0_p]
set_property -dict {PACKAGE_PIN G7} [get_ports ref_clk0_n]

set_property -dict {PACKAGE_PIN H2} [get_ports {rx_data_p[0]}]
set_property -dict {PACKAGE_PIN H1} [get_ports {rx_data_n[0]}]
set_property -dict {PACKAGE_PIN J4} [get_ports {rx_data_p[1]}]
set_property -dict {PACKAGE_PIN J3} [get_ports {rx_data_n[1]}]
set_property -dict {PACKAGE_PIN F2} [get_ports {rx_data_p[2]}]
set_property -dict {PACKAGE_PIN F1} [get_ports {rx_data_n[2]}]
set_property -dict {PACKAGE_PIN K2} [get_ports {rx_data_p[3]}]
set_property -dict {PACKAGE_PIN K1} [get_ports {rx_data_n[3]}]

set_property -dict {PACKAGE_PIN U4 IOSTANDARD LVCMOS18} [get_ports spi_csn_clk]
set_property -dict {PACKAGE_PIN V2 IOSTANDARD LVCMOS18} [get_ports spi_csn_adc]
set_property -dict {PACKAGE_PIN AB4 IOSTANDARD LVCMOS18} [get_ports spi_clk]
set_property -dict {PACKAGE_PIN AC4 IOSTANDARD LVCMOS18} [get_ports spi_sdio]

set_property -dict {PACKAGE_PIN V1 IOSTANDARD LVCMOS18} [get_ports pwdn]
set_property -dict {PACKAGE_PIN U5 IOSTANDARD LVCMOS18} [get_ports rstb]
set_property -dict {PACKAGE_PIN Y2 IOSTANDARD LVCMOS18} [get_ports refsel]

set_property -dict {PACKAGE_PIN AA2 IOSTANDARD LVDS} [get_ports rx_sync_p]
set_property -dict {PACKAGE_PIN AA1 IOSTANDARD LVDS} [get_ports rx_sync_n]

set_property -dict {PACKAGE_PIN V4 IOSTANDARD LVDS} [get_ports sysref_p]
set_property -dict {PACKAGE_PIN V3 IOSTANDARD LVDS} [get_ports sysref_n]

# clocks
create_clock -period 2.000 -name rx_ref_clk [get_ports ref_clk0_p]
create_clock -period 8.000 -name rx_ref_clk2 [get_ports glblclk_p]

set_input_delay -clock [get_clocks rx_ref_clk2] 8.000 [get_ports -regexp -filter { NAME =~  ".*sysref.*" && DIRECTION == "IN" }]

# ---------------------------------------------------------------------------
# ZCU102 SFP0 (10GbE) -- GTH quad 230 (GTHE4_CHANNEL_X1Y12), UG1182
# ---------------------------------------------------------------------------

# 156.25 MHz GT reference clock (MGTREFCLK0, quad 230) from U56 SI570 / U51
set_property PACKAGE_PIN C8 [get_ports sfp0_gt_ref_clk_clk_p]
set_property PACKAGE_PIN C7 [get_ports sfp0_gt_ref_clk_clk_n]
# NOTE: no create_clock here. The xxv_ethernet IP already creates the 6.400 ns
# clock on this port (clock 'sfp0_gt_ref_clk_clk_p'); defining it again gives a
# CRITICAL WARNING.

# SFP0 serial lane ("Right Top" cage)
set_property PACKAGE_PIN E4 [get_ports sfp0_gt_gtx_p]
set_property PACKAGE_PIN E3 [get_ports sfp0_gt_gtx_n]
set_property PACKAGE_PIN D2 [get_ports sfp0_gt_grx_p]
set_property PACKAGE_PIN D1 [get_ports sfp0_gt_grx_n]

# SFP0_TX_DISABLE: inverted by a transistor on the board, drive HIGH to enable the laser
set_property -dict {PACKAGE_PIN A12 IOSTANDARD LVCMOS33} [get_ports sfp0_tx_disable]

# PMOD0 J55 pin 1, bank 47, LVCMOS33 (UG1182 table 3-31, net PMOD0_0).
# DS38 stays on gpio_bd_o[0] (AG14) in zcu102_system_constr.xdc.
set_property -dict {PACKAGE_PIN A20 IOSTANDARD LVCMOS33 DRIVE 8 SLEW FAST} [get_ports pmod0_pin1]

# Command and status words cross clk_pl_0 (100 MHz) and sfp_core_clk (156.25 MHz).
# The wide words are stable for the whole handshake. The single-bit controls
# go through a 2FF synchronizer. XDC is not Tcl, so each path is its own command.
set_false_path -from [get_cells -hier -filter {NAME =~ *ptp_pulse_sched_0/inst/send_*reg*}]
set_false_path -from [get_cells -hier -filter {NAME =~ *ptp_pulse_sched_0/inst/cmd_arm_reg*}]
set_false_path -from [get_cells -hier -filter {NAME =~ *ptp_pulse_sched_0/inst/cmd_req_reg*}]
set_false_path -from [get_cells -hier -filter {NAME =~ *ptp_pulse_sched_0/inst/axi_out_en_reg*}]
set_false_path -from [get_cells -hier -filter {NAME =~ *ptp_pulse_sched_0/inst/stat_ack_axi_reg*}]
set_false_path -from [get_cells -hier -filter {NAME =~ *ptp_pulse_sched_0/inst/stat_send_reg*}]
set_false_path -from [get_cells -hier -filter {NAME =~ *ptp_pulse_sched_0/inst/cmd_ack_tod_reg*}]
set_false_path -from [get_cells -hier -filter {NAME =~ *ptp_pulse_sched_0/inst/stat_req_reg*}]


