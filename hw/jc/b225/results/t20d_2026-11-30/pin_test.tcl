# READ-ONLY on a COPY of full3's project: replace hbm_sc's OOC dcp with the pinned one, then
# open_run synth_1 and read the SmartConnect numbering from the linked netlist.
set pin [lindex $argv 1]
open_project [lindex $argv 0]
set g [glob [file dirname [lindex $argv 0]]/b225.gen/sources_1/bd/b225/ip/b225_hbm_sc_0]
set r [glob [file dirname [lindex $argv 0]]/b225.runs/b225_hbm_sc_0_synth_1]
foreach f {b225_hbm_sc_0.dcp b225_hbm_sc_0_stub.v b225_hbm_sc_0_stub.vhdl} { file copy -force $pin/$f $g/$f }
file copy -force $pin/b225_hbm_sc_0.dcp $r/b225_hbm_sc_0.dcp
puts "PINT synth_1 status [get_property STATUS [get_runs synth_1]] needs_refresh [get_property NEEDS_REFRESH [get_runs synth_1]]"
open_run synth_1 -name synth_1
foreach i {0 1 2} {
  set c [get_cells -quiet -hierarchical -filter "NAME =~ */hbm_sc/inst/s0${i}_entry_pipeline/s0${i}_transaction_regulator/inst"]
  puts "PINT s0$i [llength $c] [get_property C_MEP_IDENTIFIER $c]"
}
puts "PINT_DONE"
