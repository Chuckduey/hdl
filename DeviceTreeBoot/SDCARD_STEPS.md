# ZCU102 + AD9083 + SFP0 10GbE/PTP : Kuiper SD card update

> **SUPERSEDED (2026-12-10):** use `REBUILD_GUIDE_PTP.md` in the repo root. It includes the corrected `xsct`
> BOOT.BIN steps (this file's `hsi` commands do not work on Vitis 2022.2 here), the kernel patches
> and the verification checklist. Kept only for reference.

Three things on the SD card boot partition change:

| file            | why                                                                 |
|-----------------|---------------------------------------------------------------------|
| `BOOT.BIN`      | new bitstream + FSBL/PMUFW from the NEW `system_top.xsa` (pl_clk1 250 MHz, HP0 port) |
| `system.dtb`    | stock `system.dtb` + overlay(s) for the 10G MAC, DMA, FIFOs, PTP timer |
| `Image`         | current Kuiper kernel lacks XILINX_DMA / XILINX_AXI_EMAC / HWTSTAMP / PTP_1588_CLOCK_XILINX |

Everything below runs on the Ubuntu machine (Vivado/Vitis 2022.2 + `device-tree-compiler`
+ `gcc-aarch64-linux-gnu`). Do NOT reuse the `fsbl.elf`/`pmufw.elf`/`system_top.bit`/`system_top.xsa`
in `bootgen_sysfiles/` - those are the stock ones (dated July 2026) and do not know about the new design.

---------------------------------------------------------------------------
## 0. Back up (on the SD card, /boot partition)

```
cd /boot            (or the FAT partition mounted on your PC)
cp BOOT.BIN  BOOT.BIN.orig
cp system.dtb system.dtb.orig
cp Image     Image.orig
```
Rollback = copy the `.orig` files back over the three names.

---------------------------------------------------------------------------
## 1. BOOT.BIN

```
source /tools/Xilinx/Vitis/2022.2/settings64.sh      # adjust path

mkdir -p ~/bootgen_new && cd ~/bootgen_new
cp  <hdl>/projects/ad9083_evb/zcu102/ad9083_evb_zcu102.runs/impl_1/system_top.bit .
cp  <hdl>/projects/ad9083_evb/zcu102/system_top.xsa .
cp  <hdl>/DeviceTreeBoot/bootgen_sysfiles/{bl31.elf,u-boot_xilinx_zynqmp_zcu102_revA.elf,regs.init,zynqmp.bif} .
```

(use the .bit and .xsa from the same build)

Regenerate FSBL and PMUFW from the new xsa - `gen_boot_elfs.tcl`:

```
open_hw_design system_top.xsa
generate_app -hw [current_hw_design] -os standalone -proc psu_cortexa53_0 -app zynqmp_fsbl  -compile -sw fsbl  -dir fsbl_proj
generate_app -hw [current_hw_design] -os standalone -proc psu_pmu_0       -app zynqmp_pmufw -compile -sw pmufw -dir pmufw_proj
close_hw_design [current_hw_design]
```
```
hsi -mode batch -source gen_boot_elfs.tcl
cp fsbl_proj/executable.elf  fsbl.elf
cp pmufw_proj/executable.elf pmufw.elf
bootgen -arch zynqmp -image zynqmp.bif -w on -o BOOT.BIN
```
`zynqmp.bif` is the stock one, unchanged (init regs.init, pmufw, fsbl, bit, bl31, u-boot).

---------------------------------------------------------------------------
## 2. Device tree

Two overlays, applied on top of the stock `system.dtb` that is on the card:

```
cd <hdl>/DeviceTreeBoot
dtc -@ -I dts -O dtb -o sfp10g.dtbo     sfp10g.dtso
dtc -@ -I dts -O dtb -o sfp10g_ptp.dtbo sfp10g_ptp.dtso

# stage A : link + data only (no PTP)
fdtoverlay -i system.dtb -o system_A.dtb sfp10g.dtbo
# stage B : + PTP
fdtoverlay -i system.dtb -o system_B.dtb sfp10g.dtbo sfp10g_ptp.dtbo
```
`system.dtb` here must be the binary `/boot/system.dtb` copied from the card (not a dtb recompiled
from a `.dts` without `-@`). It must contain `__symbols__` with `fpga_axi` and `zynqmp_clk`
(the Kuiper one does; check with `fdtdump system.dtb | grep -A3 fpga_axi`).

The .dtso files were written on a Windows PC without dtc, so they have not been compiled.
If dtc or fdtoverlay complains, send me the exact message.

What the overlay assumes (all derived from `sfp_10g_ptp_bd.tcl`):

* MAC 0x84B00000, PTP timer 0x84B10000, TX-ts FIFO 0x84B20000, RX-ts FIFO 0x84B30000, DMA 0x9C420000
* DMA IRQs: SPI 110 (mm2s), 111 (s2mm)
* `s_axi_aclk` and `dclk` = pl_clk0 (`zynqmp_clk 71`), `rx_core_clk` = 156.25 MHz fixed clock

---------------------------------------------------------------------------
## 3. Kernel (`Image`)

Build exactly the commit the card runs (`6.12.77-g4b2e305bc496`), same release string, with the
four options built in (=y, so no module/vermagic issues):

```
git clone --depth 1 https://github.com/analogdevicesinc/linux.git   # or reuse your clone
cd linux
git fetch --depth 1 origin 4b2e305bc4964aedcb2fc9f4eadf2fe4046f3b82
git checkout 4b2e305bc4964aedcb2fc9f4eadf2fe4046f3b82

export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
# best: use the exact config of the running kernel (on the board: zcat /proc/config.gz > config.running ; scp it over)
cp config.running .config
scripts/config --enable XILINX_DMA \
               --enable XILINX_AXI_EMAC \
               --enable XILINX_AXI_EMAC_HWTSTAMP \
               --enable PTP_1588_CLOCK_XILINX
make olddefconfig
grep -E "XILINX_DMA|XILINX_AXI_EMAC|PTP_1588_CLOCK_XILINX" .config    # all =y
make -j$(nproc) Image
make kernelrelease      # must print 6.12.77-g4b2e305bc496  (no -dirty)
```
Result: `arch/arm64/boot/Image`. Do not edit tracked files in the tree (that adds `-dirty`);
`.config` is untracked so it is fine. Because the options are built in, the existing
`/lib/modules/6.12.77-...` on the card stays valid.

If `make olddefconfig` silently turns an option off, run `make menuconfig` and check
`Device Drivers -> DMA Engine support -> Xilinx AXI DMAS Engine`, then
`Network device support -> Xilinx devices`.

---------------------------------------------------------------------------
## 4. Copy to the SD card

Copy to the /boot partition root:

```
BOOT.BIN                       (from step 1)
Image                          (from step 3)
system.dtb  <- system_A.dtb    (start with stage A; later system_B.dtb)
```
Also copy the same three files into `zynqmp-zcu102-rev10-ad9083-fmc-ebz/` on the card, so that the
Kuiper config-menu / `uEnv.txt` flow does not restore the old ones.
`cat /boot/uEnv.txt` afterwards - if it points at a different dtb name, use that name.

Hardware: SFP+ module (or DAC) in the **SFP0** cage (silkscreen "SFP0"), cabled to a 10G NIC on a PC.

---------------------------------------------------------------------------
## 5. Bring-up checks on the board

Stage A (system_A.dtb):
```
dmesg | grep -iE "xxv|axienet|xilinx_emac|ptp|xlnx"      # probe messages, no errors
ip -br link                                              # new ethN (eth0 is the PS GEM)
ethtool ethN                                             # Speed 10000Mb/s, Link detected: yes (cable connected)
ip addr add 192.168.10.2/24 dev ethN ; ip link set ethN up ; ping 192.168.10.1
iperf3 -c 192.168.10.1
```
Stage B (system_B.dtb):
```
ls /dev/ptp*                      # new PHC from the PTP timer
ethtool -T ethN                   # hardware-transmit/receive, PTP Hardware Clock: N
phc_ctl /dev/ptpN get ; sleep 10 ; phc_ctl /dev/ptpN get      # must advance by exactly 10 s (+-ppm)
ptp4l -i ethN -m -2 -H            # peer: another IEEE-1588 device / PC with HW-timestamping NIC
```
Rate check of the PHC against CLOCK_REALTIME with `testptp -d /dev/ptpN -k 10` (or ptp4l `master offset` converging).
If the PHC runs at the wrong rate, the timer period constants in `drivers/ptp/ptp_xilinx.c` (it hard-codes 4 ns, which
matches the 250 MHz pl_clk1 used here) need a look - send me the measurement.

Known limits: DMA addr width is 32 bit (HP0 low DDR only), so Linux bounce-buffers anything above 4 GB;
tod_intr (1 PPS) is not wired, only polled timestamps.
