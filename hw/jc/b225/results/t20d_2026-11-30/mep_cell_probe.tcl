# READ-ONLY: is the SmartConnect slave numbering visible on the linked netlist? Opens the IP's
# OOC dcp only (small).
open_checkpoint [lindex $argv 0]
foreach i {0 1 2} {
  set c [get_cells -quiet -hierarchical -filter "NAME =~ *s0${i}_transaction_regulator/inst"]
  puts "MEPC s0$i cells [llength $c] $c"
  foreach x $c {
    foreach p [list_property $x] { if {[string match -nocase *MEP* $p] || [string match -nocase *IDENT* $p]} { puts "MEPC s0$i $p = [get_property $p $x]" } }
  }
  set r [get_cells -quiet -hierarchical -filter "NAME =~ *s0${i}_transaction_regulator/*"]
  puts "MEPC s0$i subcells [llength $r]"
}
puts "MEPC_DONE"
