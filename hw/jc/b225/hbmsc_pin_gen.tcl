# hw/jc/b225/hbmsc_pin_gen.tcl -- generate an hbm_sc pin (Task 20d; build_b225.tcl -hbmsc-pin): the B gate's block design at -clocks 400/200,
# generate_target, read the SmartConnect slave numbering; if it is full_nb1's {1 2 3}, run
# hbm_sc's out-of-context synthesis only and store its output; otherwise exit 3 (the
# numbering is chosen per Vivado process, so the caller retries in a fresh process).
# No hardware.  vivado -mode batch -source pin_gen.tcl -tclargs <src> <proj> <pin_out>
set src [lindex $argv 0]
set bd [lindex $argv 1]
set out [lindex $argv 2]
set ::bd $bd
set ::b225_nb_eng 1
set ::b225_creq conv
set ::b225_aclk_mhz 400
set ::b225_bclk_mhz 200
proc b2_fail {msg} { puts "PING_FAIL $msg"; exit 1 }
set fh [open $src/hw/jc/b225/build_b225.tcl]; set t [read $fh]; close $fh
regexp {set RTL08 \{(.*?)\n\}} $t -> RTL08
regexp {set RTL93 \{([^\}]*)\}} $t -> RTL93
create_project -force b225 $bd -part xcvu35p-fsvh2104-2L-e
foreach f $RTL08 { add_files -norecurse $src/$f; set_property file_type {VHDL 2008} [get_files $src/$f] }
foreach f $RTL93 { add_files -norecurse $src/$f }
update_compile_order -fileset sources_1
set here $src/hw/jc/b225
source $here/b225_bd.tcl
generate_target all [get_files b225.bd]
set g [glob $bd/b225.gen/sources_1/bd/b225/ip/b225_hbm_sc_0]
set j [glob $g/bd_0/*.bd]
set mep [exec python3 -c "import json,sys; c=json.load(open(sys.argv\[1\]))\['design'\]\['components'\]; print(' '.join(c\['s0%d_entry_pipeline'%i\]\['components'\]\['s0%d_transaction_regulator'%i\]\['parameters'\]\['MEP_IDENTIFIER'\]\['value'\] for i in range(3)))" $j]
puts "PING_MEP $mep"
if {$mep ne "1 2 3"} { puts "PING_RETRY"; exit 3 }
if {[llength [get_runs -quiet b225_hbm_sc_0_synth_1]] == 0} { create_ip_run [get_files b225.bd] }
puts "PING_RUNS [get_runs]"
launch_runs b225_hbm_sc_0_synth_1 -jobs 1
wait_on_run b225_hbm_sc_0_synth_1
if {[get_property PROGRESS [get_runs b225_hbm_sc_0_synth_1]] ne "100%"} { b2_fail "hbm_sc synth [get_property STATUS [get_runs b225_hbm_sc_0_synth_1]]" }
file mkdir $out
foreach f {b225_hbm_sc_0.dcp b225_hbm_sc_0_stub.v b225_hbm_sc_0_stub.vhdl} { file copy -force $g/$f $out/$f }
file copy -force [get_files -all -filter {NAME =~ */b225_hbm_sc_0.xci}] $out/b225_hbm_sc_0.xci
file copy -force $j $out/[file tail $j]
puts "PING_DONE $out"
