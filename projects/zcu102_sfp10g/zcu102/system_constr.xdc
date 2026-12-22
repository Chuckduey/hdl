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
