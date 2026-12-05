#!/bin/bash
cd /mnt/storage/fk33_builds/idlepwr_n2a
exec /tools/Xilinx/2023.2/Vivado/2023.2/bin/vivado -mode batch -nojournal -log /mnt/storage/fk33_builds/idlepwr_n2a/pwr.log -source /mnt/storage/fk33_builds/idlepwr_n2a/pwr.tcl
