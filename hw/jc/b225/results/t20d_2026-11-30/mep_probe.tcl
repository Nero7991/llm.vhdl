# READ-ONLY probe (no hardware, no synthesis): does regenerating hbm_sc's output products in
# one process change the SmartConnect's slave numbering (MEP_IDENTIFIER of s00..s02)?
set src [lindex $argv 0]
set bd [lindex $argv 1]
set ::bd $bd
set ::b225_nb_eng 1
set ::b225_creq conv
proc b2_fail {msg} { puts "MEPP_FAIL $msg"; exit 1 }
set fh [open $src/hw/jc/b225/build_b225.tcl]; set t [read $fh]; close $fh
regexp {set RTL08 \{(.*?)\n\}} $t -> RTL08
regexp {set RTL93 \{([^\}]*)\}} $t -> RTL93
create_project -force mepp $bd -part xcvu35p-fsvh2104-2L-e
foreach f $RTL08 { add_files -norecurse $src/$f; set_property file_type {VHDL 2008} [get_files $src/$f] }
foreach f $RTL93 { add_files -norecurse $src/$f }
update_compile_order -fileset sources_1
set here $src/hw/jc/b225
source $here/b225_bd.tcl
proc mep {tag} {
  set x [glob -nocomplain $::bd/*.gen/sources_1/bd/b225/ip/b225_hbm_sc_0/bd_0/*.bd]
  if {[llength $x] != 1} { return "no-bd ([llength $x])" }
  file copy -force [lindex $x 0] $::bd/../mep_$tag.bd
  return "copied mep_$tag.bd"
}
generate_target all [get_files b225.bd]
puts "MEPP gen0 [mep gen0]"
for {set n 1} {$n <= 4} {incr n} {
  reset_target all [get_files b225.bd]
  generate_target all [get_files b225.bd]
  puts "MEPP regen_bd$n [mep bd$n]"
}
puts "MEPP_DONE"
