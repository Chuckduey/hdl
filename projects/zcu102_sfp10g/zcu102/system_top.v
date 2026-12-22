// ***************************************************************************
// ***************************************************************************
// Copyright (C) 2022-2023 Analog Devices, Inc. All rights reserved.
//
// In this HDL repository, there are many different and unique modules, consisting
// of various HDL (Verilog or VHDL) components. The individual modules are
// developed independently, and may be accompanied by separate and unique license
// terms.
//
// The user should read each of these license terms, and understand the
// freedoms and responsibilities that he or she has by using this source/core.
//
// This core is distributed in the hope that it will be useful, but WITHOUT ANY
// WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
// A PARTICULAR PURPOSE.
//
// Redistribution and use of source or resulting binaries, with or without modification
// of this file, are permitted under one of the following two license terms:
//
//   1. The GNU General Public License version 2 as published by the
//      Free Software Foundation, which can be found in the top level directory
//      of this repository (LICENSE_GPL2), and also online at:
//      <https://www.gnu.org/licenses/old-licenses/gpl-2.0.html>
//
// OR
//
//   2. An ADI specific BSD license, which can be found in the top level directory
//      of this repository (LICENSE_ADIBSD), and also on-line at:
//      https://github.com/analogdevicesinc/hdl/blob/master/LICENSE_ADIBSD
//      This will allow to generate bit files and not release the source code,
//      as long as it attaches to an ADI device.
//
// ***************************************************************************
// ***************************************************************************

`timescale 1ns/100ps

module system_top (

  input       [12:0]      gpio_bd_i,
  output      [ 7:0]      gpio_bd_o,
  // PMOD0 J55 pin 1 (UG1182 table 3-31, FPGA ball A20). Same pulse as DS38.
  output                  pmod0_pin1,

  // SFP0 10GbE (GTH quad 230)
  input                   sfp0_gt_ref_clk_clk_p,
  input                   sfp0_gt_ref_clk_clk_n,
  output                  sfp0_gt_gtx_p,
  output                  sfp0_gt_gtx_n,
  input                   sfp0_gt_grx_p,
  input                   sfp0_gt_grx_n,
  output                  sfp0_tx_disable
);

  wire    [94:0]  gpio_i;
  wire    [94:0]  gpio_o;
  wire            ptp_hw_pulse;
  wire            ptp_hw_pulse_en;

  assign gpio_i[94:21] = gpio_o[94:21];
  assign gpio_i[20: 8] = gpio_bd_i;
  assign gpio_i[ 7: 0] = gpio_o[ 7: 0];

  // DS38 is gpio_bd_o[0] (AG14, GPIO_LED_0). Software GPIO owns it until the
  // scheduler sets pulse_en; then both DS38 and J55.1 follow the pulse.
  assign gpio_bd_o[7:1] = gpio_o[7:1];
  assign gpio_bd_o[0]   = ptp_hw_pulse_en ? ptp_hw_pulse : gpio_o[0];
  assign pmod0_pin1     = ptp_hw_pulse_en & ptp_hw_pulse;

  // SFP0_TX_DISABLE is inverted on the ZCU102: HIGH enables the transmitter
  assign sfp0_tx_disable = 1'b1;

  system_wrapper i_system_wrapper (
    .gpio_i (gpio_i),
    .gpio_o (gpio_o),
    .gpio_t (),
    .spi0_csn (1'b1),
    .spi0_miso (1'b0),
    .spi0_mosi (),
    .spi0_sclk (),
    .spi1_csn (1'b1),
    .spi1_miso (1'b0),
    .spi1_mosi (),
    .spi1_sclk (),
    .sfp0_gt_ref_clk_clk_p (sfp0_gt_ref_clk_clk_p),
    .sfp0_gt_ref_clk_clk_n (sfp0_gt_ref_clk_clk_n),
    .sfp0_gt_gtx_p (sfp0_gt_gtx_p),
    .sfp0_gt_gtx_n (sfp0_gt_gtx_n),
    .sfp0_gt_grx_p (sfp0_gt_grx_p),
    .sfp0_gt_grx_n (sfp0_gt_grx_n),
    .ptp_hw_pulse (ptp_hw_pulse),
    .ptp_hw_pulse_en (ptp_hw_pulse_en));

endmodule
