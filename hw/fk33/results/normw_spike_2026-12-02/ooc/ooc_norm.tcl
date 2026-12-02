# OOC area/timing: rmsnorm_bf_mem at N=5120, narrow L4 (today) vs WIDE_IO L8 (the lever).
# NO HARDWARE: synth/opt/place/route/report only.
set part xcvu35p-fsvh2104-2L-e
set period 4.0
set rtl /mnt/storage/fk33_builds/scratch/normw/ooc/rtl
foreach cfg {{4 false} {8 true}} {
  lassign $cfg L W
  set tag "L${L}_w${W}"
  create_project -in_memory -part $part
  foreach f {util_pkg fixed_luts_pkg fixed_pkg vec_mem rmsnorm_bf_mem} {
    read_vhdl -vhdl2008 [file join $rtl $f.vhd]
  }
  synth_design -mode out_of_context -top rmsnorm_bf_mem -part $part \
     -generic N=5120 -generic LANES=$L -generic Q=12 -generic WIDE_IO=$W
  create_clock -period $period -name clk [get_ports clk]
  opt_design
  place_design
  route_design
  report_utilization -file /mnt/storage/fk33_builds/scratch/normw/ooc/util_$tag.rpt
  report_timing_summary -file /mnt/storage/fk33_builds/scratch/normw/ooc/timing_$tag.rpt
  puts "OOCNORM_DONE $tag"
  close_project
}
puts "OOCNORM_ALL_DONE"
