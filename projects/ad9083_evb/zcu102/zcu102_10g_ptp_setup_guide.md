# ZCU102 10Gb SFP+ with IEEE 1588 PTP Integration Guide
**Target Board:** Xilinx Zynq UltraScale+ ZCU102 Evaluation Board (XCZU9EG-2FFVB1156E)  
**Tools:** AMD/Xilinx Vivado 2022.2 / ADI HDL (`ad9083_evb_zcu102`)  
**Operating System:** ADI-Kuiper Linux (Debian-based)  
**Target Port:** SFP Port 0 (Bottom-Left Cage, Connector J32)  
**Transceiver Location:** Bank 230, Channel 0 (`GTHE4_CHANNEL_X0Y12`)  

---

## 1. Overview of Architecture

On the ZCU102, SFP+ cages connect exclusively to the Programmable Logic (PL) GTH transceivers (Bank 230). Unlike the onboard 1Gb RJ-45 copper port (wired directly to PS GEM3 hard silicon), the 10Gb interface requires:
1. **10G/25G Ethernet Subsystem (`xxv_ethernet_0`)**: Handles 10GBASE-R PCS/PMA and MAC with hardware timestamping.
2. **PTP 1588 Timer & Syncer (`ptp_1588_timer_syncer_0`)**: Maintains the Time-of-Day (TOD) accumulator and clock phase synchronization.
3. **AXI Direct Memory Access (`axi_dma_0`)**: Transfers Ethernet packets between the PL AXI4-Stream interfaces and PS DDR memory using Scatter-Gather DMA.
4. **Utility Buffer (`IBUFDS_GTE4`)**: Converts the external differential 156.25 MHz reference clock from the Si570 oscillator (`U56`) into the reference clock for Quad 230.

---

## 2. Block Design (BD) Modifications

### Step 2.1: Add Missing IP Cores

1. **Add AXI Direct Memory Access (`axi_dma`)**:
   - Double-click to configure:
     - **Enable Scatter Gather Engine**: Enabled (Checked).
     - **Width of Buffer Length Register**: `23`.
     - **Read Channel (TX)**:
       - Enabled.
       - Memory Map Data Width: `64` (or `32`).
       - Stream Data Width: `64`.
     - **Write Channel (RX)**:
       - Enabled.
       - Memory Map Data Width: `64` (or `32`).
       - Stream Data Width: `64`.

2. **Add Utility Buffer (`util_ds_buf`)**:
   - Rename to `ibufds_gte4_sfp_refclk`.
   - Set **C_BUF_TYPE** to `IBUFDSGTE`.

---

### Step 2.2: Transceiver Reference Clock Connections

1. On `ibufds_gte4_sfp_refclk`:
   - Right-click `CLK_IN_D` $\rightarrow$ **Make External** (Rename port to `mgt_refclk_sfp`).
   - Connect `ibufds_gte4_sfp_refclk/IBUF_OUT` $\rightarrow$ `xxv_ethernet_0/gt_ref_clk`.
2. Serial I/O:
   - On `xxv_ethernet_0`, right-click `gt_serial_port` $\rightarrow$ **Make External** (Rename port to `sfp0_gt_serial`).

---

### Step 2.3: Data Path (Streaming) Connections

| Source Pin / Port | Destination Pin / Port | Notes |
| :--- | :--- | :--- |
| `axi_dma_0/M_AXIS_MM2S` | `xxv_ethernet_0/axis_tx_0` | TX packet data stream (memory to MAC) |
| `xxv_ethernet_0/axis_rx_0` | `axi_dma_0/S_AXIS_S2MM` | RX packet data stream (MAC to memory) |

---

### Step 2.4: Control & Memory Mapped (AXI) Connections

Open `axi_cpu_interconnect` (AXI SmartConnect routing from `sys_ps8/M_AXI_HPM0_LPD` or `FPD`) and increase the master port count by 3:

1. **CPU Register Access (AXI-Lite, Clocked to `pl_clk0` 100 MHz):**
   - `axi_cpu_interconnect/Mxx_AXI` $\rightarrow$ `xxv_ethernet_0/s_axi_0`
   - `axi_cpu_interconnect/Myy_AXI` $\rightarrow$ `ptp_1588_timer_syncer_0/s_axi`
   - `axi_cpu_interconnect/Mzz_AXI` $\rightarrow$ `axi_dma_0/S_AXI_LITE`
   - Connect all corresponding `s_axi_aclk` inputs to `sys_ps8/pl_clk0`.
   - Connect all corresponding `s_axi_aresetn` inputs to `sys_rstgen/peripheral_aresetn`.

2. **DMA Packet Buffering to DDR:**
   - Route `axi_dma_0/M_AXI_SG`, `M_AXI_MM2S`, and `M_AXI_S2MM` into an available high-performance slave port on `sys_ps8` (e.g., `S_AXI_HP0_FPD` or `S_AXI_HPC0_FPD`) via an AXI SmartConnect.

---

### Step 2.5: PTP Timer & Clock Wiring

| Pin on Block | Connect To | Description |
| :--- | :--- | :--- |
| **`ptp_1588_timer_syncer_0/tx_phy_clk_0`** | `xxv_ethernet_0/tx_clk_out_0` | 156.25 MHz TX PHY domain clock |
| **`ptp_1588_timer_syncer_0/rx_phy_clk_0`** | `xxv_ethernet_0/rxrecclkout_0` | Recovered RX PHY domain clock |
| **`ptp_1588_timer_syncer_0/tx_phy_rst_0`** | `xxv_ethernet_0/user_tx_reset_0` | TX domain reset |
| **`ptp_1588_timer_syncer_0/rx_phy_rst_0`** | `xxv_ethernet_0/user_rx_reset_0` | RX domain reset |
| **`ptp_1588_timer_syncer_0/ts_clk`** | Dedicated 125 MHz or 156.25 MHz clock | Timestamp counter clock (from `dma_clk_generator` or MMCM) |
| **`ptp_1588_timer_syncer_0/ts_rst`** | Reset synchronized to `ts_clk` | Timestamp counter reset |
| **`ptp_1588_timer_syncer_0/tod_intr`** | Unused `InX` on `sys_concat_intc_0` | Route PTP interrupt to ARM GIC |
| **`ptp_1588_timer_syncer_0/tx_tod_*`** | *Unconnected / Floating* | Not needed for register-based TOD capture |
| **`ptp_1588_timer_syncer_0/rx_tod_*`** | *Unconnected / Floating* | Not needed for register-based TOD capture |
| **`ptp_1588_timer_syncer_0/sys_timer_1pps_out`** | *Unconnected* (or route to external LED/SMA) | 1 PPS monitor signal |

---

### Step 2.6: Clocks and Constant Pin Tying on `xxv_ethernet_0`

- **`rx_core_clk_0`**: Connect to `xxv_ethernet_0/tx_clk_out_0`.
- **DMA Streaming Clocks**: Connect `axi_dma_0/m_axi_mm2s_aclk`, `m_axi_s2mm_aclk`, `s_axis_s2mm_aclk`, and `m_axis_mm2s_aclk` to `xxv_ethernet_0/tx_clk_out_0`.
- **`txoutclksel_in_0[2:0]`**: Connect to Constant `3'b101`.
- **`rxoutclksel_in_0[2:0]`**: Connect to Constant `3'b101`.
- **`gtwiz_reset_tx_datapath_0` & `gtwiz_reset_rx_datapath_0`**: Connect to Constant `1'b0`.
- **`pm_tick_0`**: Connect to Constant `1'b0`.
- **`tx_reset_0` & `rx_reset_0`**: Connect to Constant `1'b0`.
- **`qpllreset_in_0`**: Connect to Constant `1'b0`.
- **`tx_preamblein_0[55:0]`**: Connect to Constant `56'h55555555555555`.
- **`ptp_2step_ctl_if_0`**: Expand bundle:
  - `tx_ptp_1588op_in[1:0]`: Connect to Constant `2'b10` (Enables 2-step timestamping).
  - `tx_ptp_tag_field_in[15:0]`: Connect to Constant `16'h0000`.

---

## 3. Physical Constraints File (`system_constr.xdc`)

Append the following lines to your project's `.xdc` constraint file:

```tcl
# ==============================================================================
# ZCU102 10G SFP+ Constraints (Bank 230, Channel 0 - Port 0 Bottom-Left Cage)
# ==============================================================================

# Si570 User MGT Reference Clock (U56, default 156.25 MHz) -> Quad 230 MGTREFCLK0
set_property PACKAGE_PIN C8 [get_ports mgt_refclk_sfp_clk_p]
set_property PACKAGE_PIN C7 [get_ports mgt_refclk_sfp_clk_n]
create_clock -period 6.400 -name mgt_refclk_sfp [get_ports mgt_refclk_sfp_clk_p]

# Transceiver High-Speed Differential Serial Lanes
# TX Differential Pair (GTH Channel 0, Bank 230)
set_property PACKAGE_PIN E4 [get_ports {sfp0_gt_serial_tx_p[0]}]
set_property PACKAGE_PIN E3 [get_ports {sfp0_gt_serial_tx_n[0]}]

# RX Differential Pair (GTH Channel 0, Bank 230)
set_property PACKAGE_PIN D2 [get_ports {sfp0_gt_serial_rx_p[0]}]
set_property PACKAGE_PIN D1 [get_ports {sfp0_gt_serial_rx_n[0]}]

# Transceiver Location Placement Lock
set_property LOC GTHE4_CHANNEL_X0Y12 [get_cells -hierarchical -filter {NAME =~ *xxv_ethernet_0*/*gthe4_channel_gen.gen_gthe4_channel_inst[0].GTHE4_CHANNEL_PRIM_INST}]


Step 1: Add the Missing Data Engine (AXI DMA)
Linux cannot transmit or receive packets through xxv_ethernet_0 because axis_tx_0 and axis_rx_0 are floating. You must add an AXI DMA to move Ethernet frames between DDR memory and the 10G streaming ports:

Click + (Add IP) and add AXI Direct Memory Access (AXI DMA).
In the configuration:
Enable Scatter Gather Engine: Checked (required by the Linux network driver).
Width of Buffer Length Register: Set to 23.
Read Channel (TX): Enabled, Stream Data Width 64.
Write Channel (RX): Enabled, Stream Data Width 64.
Connect the streaming data lines:
Connect axi_dma_0/M_AXIS_MM2S $\rightarrow$ xxv_ethernet_0/axis_tx_0.
Connect xxv_ethernet_0/axis_rx_0 $\rightarrow$ axi_dma_0/S_AXIS_S2MM.
Connect the DMA Memory Master interfaces to memory:
Route axi_dma_0/M_AXI_SG, M_AXI_MM2S, and M_AXI_S2MM into an available high-performance slave port on sys_ps8 (such as S_AXI_HP0_FPD or S_AXI_HPC0_FPD) via an AXI SmartConnect.
Connect DMA clocks:
Connect m_axi_mm2s_aclk, m_axi_s2mm_aclk, s_axis_s2mm_aclk, and m_axis_mm2s_aclk to xxv_ethernet_0/tx_clk_out_0 (156.25 MHz).
Step 2: Connect the AXI Control Ports (CPU Access)
Both blocks must be mapped to the CPU memory space so the Linux kernel driver can read and write their registers:

Look at axi_cpu_interconnect (AXI SmartConnect) at the top of your diagram:
Double-click it and increase the number of Master interfaces (M07_AXI, M08_AXI, etc.).
Connect:
An open master port on axi_cpu_interconnect $\rightarrow$ xxv_ethernet_0/s_axi_0.
Another open master port on axi_cpu_interconnect $\rightarrow$ ptp_1588_timer_syncer_0/s_axi.
A third open master port on axi_cpu_interconnect $\rightarrow$ axi_dma_0/S_AXI_LITE.
Step 3: Connect ptp_1588_timer_syncer_0 Remaining Signals
Here is where the unconnected pins on your PTP block go:

Pin	Connect To	Description
s_axi	axi_cpu_interconnect/Mxx_AXI	CPU register interface
s_axi_aclk	sys_ps8/pl_clk0 (100 MHz)	AXI-Lite clock
s_axi_aresetn	sys_rstgen/peripheral_aresetn	AXI-Lite active-low reset
ts_clk	Output from dma_clk_generator (125 MHz or 156.25 MHz)	Stable timestamp counter reference clock
ts_rst	Active-high reset from reset block for ts_clk	Timestamp counter reset
tx_phy_rst_0	xxv_ethernet_0/user_tx_reset_0	PHY TX reset line
rx_phy_rst_0	xxv_ethernet_0/user_rx_reset_0	PHY RX reset line
tod_intr	An unused InX on sys_concat_intc_0 or 1	PTP interrupt to the ARM GIC
tx_tod_* / rx_tod_*	Leave unconnected	Not needed for register-based PTP readout
sys_timer_1pps_out	Leave unconnected (or route to an external pin/LED)	1 PPS output
Step 4: What to Do with ptp_2step_usrif_0 and ptp_2step_ctl_if_0
Click the + symbol next to ptp_2step_usrif_0 and ptp_2step_ctl_if_0 on xxv_ethernet_0 to expand them into individual signals:

ptp_2step_ctl_if_0 (Inputs to MAC):
tx_ptp_1588op_in[1:0]: Controls timestamping per packet (2'b00 = No operation, 2'b10 = 2-step timestamp).
For testing: Tie this to Constant 2'b10 so every transmitted packet triggers an egress timestamp capture.
tx_ptp_tag_field_in[15:0]: Sequence tag identifier. Tie to Constant 16'h0000.
ptp_2step_usrif_0 (Outputs from MAC):
Contains tx_ptp_tstamp_valid_out, tx_ptp_tstamp_tag_out, and tx_ptp_tstamp_out[79:0].
If you want the PTP timer to capture these timestamps into registers for Linux, wire tx_ptp_tstamp_out and valid to the timestamp capture inputs on the PTP block (if exposed) or leave open if using the standard driver's internal PHY clock correction counters.
ctl_tx_0 (Control input bus):
In 10G mode with AXI control enabled, tie ctl_tx_send_lfi, ctl_tx_send_rfi, and ctl_tx_send_idle to 0 (Constant 1'b0).
Step 5: External Transceiver Ports (Bank 230)
gt_ref_clk on xxv_ethernet_0:
Instantiate an Utility Buffer (IBUFDS_GTE4) IP.
Set buffer type to IBUFDSGTE.
Make the differential inputs IBUF_DS_P and IBUF_DS_N external and assign them in your .xdc to pins C8 / C7 (the Si570 156.25 MHz clock).
Connect the output IBUF_OUT $\rightarrow$ xxv_ethernet_0/gt_ref_clk.
gt_serial_port on xxv_ethernet_0:
Right-click gt_serial_port $\rightarrow$ Make External.
In your .xdc, assign gt_txp_out / gt_txn_out to E4 / E3 and gt_rxp_in / gt_rxn_in to D2 / D1.
Once these blocks are wired in, click Designer Assistance: Run Connection Automation to let Vivado auto-route the remaining clock and reset nets, then press F6 to validate the block design.



X
D
Sources

write up the things I need to do including adding the connections in the constraints. One Markdown file that I can down load and work off line.
Here is your comprehensive offline guide covering block design connections, constraints, device tree entries, and boot packaging.

Here's your file - download it below:


zcu102_10g_ptp_setup_guide.md
Markdown · 6.8 KB
Download
4. Device Tree Modifications (system.dts)
Decompile your SD card's current system.dtb:

bash

Download

Copy
dtc -I dtb -O dts -o system.dts system.dtb
4.1: Enable the Laser (TX_DISABLE via I2C Expander U22)
The SFP cage hardware has its TX_DISABLE line routed to I2C I/O expander U22 behind switch U34 Channel 3. Ensure this node exists to enable the laser on boot:

dts

Copy
&i2c1 {
    i2c-switch@75 {
        i2c@3 { /* Channel 3 */
            #address-cells = <1>;
            #size-cells = <0>;
            reg = <3>;

            tca6416_u22: gpio@21 {
                compatible = "ti,tca6416";
                reg = <0x21>;
                gpio-controller;
                #gpio-cells = <2>;

                sfp0_tx_disable {
                    gpio-hog;
                    gpios = <0 0>;         /* Pin P00 = SFP0_TX_DISABLE */
                    output-low;            /* 0 = Laser Active */
                    line-name = "sfp0_tx_disable";
                };
            };
        };
    };
};
4.2: Add Ethernet, DMA, and PTP Timer Nodes
Add the nodes under the &amba block. Match register addresses with Vivado's Address Editor tab:

dts

Copy
&amba {
    /* PTP Hardware Timer / Accumulator */
    ptp_timer_0: timer@80010000 {
        compatible = "xlnx,ptp-timer";
        reg = <0x0 0x80010000 0x0 0x10000>;
        interrupt-parent = <&gic>;
        interrupts = <0 92 4>; /* Verify IRQ index against sys_concat_intc */
        clocks = <&zynqmp_clk 71>;
    };

    /* AXI DMA Engine */
    axi_dma_0: dma@80020000 {
        compatible = "xlnx,axi-dma-7.1", "xlnx,axi-dma-1.00.a";
        reg = <0x0 0x80020000 0x0 0x10000>;
        #dma-cells = <1>;
        interrupt-parent = <&gic>;
        interrupts = <0 89 4>, <0 90 4>;
        clocks = <&zynqmp_clk 71>, <&zynqmp_clk 71>, <&zynqmp_clk 71>, <&zynqmp_clk 71>;
        clock-names = "s_axi_lite_aclk", "m_axi_sg_aclk", "m_axi_mm2s_aclk", "m_axi_s2mm_aclk";
        xlnx,addrwidth = <32>;
        xlnx,include-sg;
    };

    /* 10G/25G Subsystem */
    xxv_ethernet_0: ethernet@80000000 {
        compatible = "xlnx,xxv-ethernet-1.0";
        reg = <0x0 0x80000000 0x0 0x10000>;
        phy-mode = "10gbase-r";
        dmas = <&axi_dma_0 0>, <&axi_dma_0 1>;
        dma-names = "tx_chan0", "rx_chan0";
        xlnx,has-ptp = <1>;
        xlnx,ptp-timer = <&ptp_timer_0>;
        clocks = <&misc_clk_0>, <&misc_clk_1>, <&zynqmp_clk 71>;
        clock-names = "rx_core", "drp", "s_axi";
    };
};
Recompile the .dtb:

bash

Download

Copy
dtc -I dts -O dtb -o system.dtb system.dts
5. Generating SD Card Boot Files
Step 5.1: Build Bitstream & Export Hardware
Run Generate Bitstream in Vivado.
Export Hardware: File $\rightarrow$ Export $\rightarrow$ Export Hardware (select Include bitstream). Save as system_top.xsa.
Locate the generated bitstream file: ad9083_evb_zcu102.runs/impl_1/system_top.bit
Step 5.2: Create BOOT.BIN
On your x86 host machine, create bootgen.bif:

text

Copy
the_ROM_image:
{
    [fsbl_config] a53_x64
    [bootloader] zynqmp_fsbl.elf
    [pmufw_image] pmufw.elf
    [destination_device = pl] system_top.bit
    [destination_cpu = a53-0, exception_level = el-3, trustzone] bl31.elf
    [destination_cpu = a53-0, exception_level = el-2] u-boot.elf
}
(Retrieve zynqmp_fsbl.elf, pmufw.elf, bl31.elf, and u-boot.elf from your existing Kuiper /boot partition or build output).

Run bootgen:

bash

Download

Copy
bootgen -arch zynqmp -image bootgen.bif -o BOOT.BIN -w
Step 5.3: Transfer to SD Card
Mount Partition 1 (FAT32) of the ADI-Kuiper SD card.
Back up original files:
bash

Download

Copy
cp /media/$USER/BOOT/BOOT.BIN /media/$USER/BOOT/BOOT.BIN.orig
cp /media/$USER/BOOT/system.dtb /media/$USER/BOOT/system.dtb.orig
Copy new files:
bash

Download

Copy
cp BOOT.BIN /media/$USER/BOOT/
cp system.dtb /media/$USER/BOOT/
sync
6. Target Board Verification (Kuiper Linux)
Insert optical transceiver or DAC cable into Port 0 (Bottom-Left cage).
Boot ZCU102.
Verify interface detection and link:
bash

Download

Copy
ip link show
sudo ip link set dev eth1 up
sudo ip addr add 192.168.10.50/24 dev eth1
Verify PTP Hardware Clock registration:
bash

Download

Copy
ls -l /dev/ptp*
ethtool -T eth1
Verify that SOF_TIMESTAMPING_TX_HARDWARE and SOF_TIMESTAMPING_RAW_HARDWARE are listed.
Run Hardware PTP Sync:
bash

Download

Copy
sudo ptp4l -i eth1 -m -H

Copy

```choices
Validate Block Design now
Add IBUFDS_GTE4 clock buffer
Create bootgen.bif script






Gemini 3.8

