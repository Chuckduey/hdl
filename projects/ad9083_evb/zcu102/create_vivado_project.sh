#!/bin/bash
# Create ad9083_evb_zcu102.xpr on this machine and stop before synthesis.
# The project, system.bd, system_wrapper.v and checkpoints stay local.
# A project created on Windows points at C:/fpga_work and will not open here.
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v vivado >/dev/null 2>&1; then
  if [ -f /tools/Xilinx/Vivado/2022.2/settings64.sh ]; then
    # shellcheck disable=SC1091
    source /tools/Xilinx/Vivado/2022.2/settings64.sh
  elif [ -f /opt/Xilinx/Vivado/2022.2/settings64.sh ]; then
    # shellcheck disable=SC1091
    source /opt/Xilinx/Vivado/2022.2/settings64.sh
  else
    echo "Vivado is not on PATH. Source settings64.sh, then run this again."
    exit 1
  fi
fi

export ADI_MAX_OOC_JOBS="${ADI_MAX_OOC_JOBS:-1}"
export ADI_SKIP_SYNTHESIS=1

echo "Building ADI IP libraries..."
make lib

echo "Removing any previous project in this directory..."
rm -f ad9083_evb_zcu102.xpr reference.dcp
rm -rf ad9083_evb_zcu102.srcs ad9083_evb_zcu102.cache ad9083_evb_zcu102.runs \
       ad9083_evb_zcu102.gen ad9083_evb_zcu102.hw ad9083_evb_zcu102.ip_user_files \
       ad9083_evb_zcu102.sim ad9083_evb_zcu102.data .Xil

echo "Creating the project (block design and system_wrapper, no bitstream)..."
vivado -mode batch -source system_project.tcl -notrace

test -f ad9083_evb_zcu102.xpr
test -f ad9083_evb_zcu102.srcs/sources_1/bd/system/system.bd
test -f ad9083_evb_zcu102.srcs/sources_1/imports/hdl/system_wrapper.v
echo "Project ready: $(pwd)/ad9083_evb_zcu102.xpr"
echo "Open it with:  vivado ad9083_evb_zcu102.xpr"
