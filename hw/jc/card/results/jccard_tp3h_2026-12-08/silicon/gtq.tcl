open_checkpoint /mnt/storage/fk33_builds/jccard_tp3h/proj/jc_card_routed.dcp
foreach c [lsort [get_cells -hier -filter {REF_NAME == GTYE4_CHANNEL}]] {
  set loc [get_property LOC $c]
  foreach p {TXDIFFCTRL[0] TXDIFFCTRL[3] TXDIFFCTRL[4] TXPOSTCURSOR[2] TXPRECURSOR[0] RXLPMEN TXPOLARITY} {
    set pin [get_pins -quiet $c/$p]
    if {$pin eq ""} { puts "GTQ $loc $p NOPIN"; continue }
    set n [get_nets -quiet -of $pin]
    if {$n eq ""} { puts "GTQ $loc $p NONET"; continue }
    set drv [get_pins -quiet -of $n -filter {DIRECTION == OUT && IS_LEAF}]
    set dc [expr {$drv eq "" ? "" : [get_cells -of $drv]}]
    set rt [expr {$dc eq "" ? "" : [get_property REF_NAME $dc]}]
    puts "GTQ $loc $p net=[get_property TYPE $n] drv=$rt [lindex $drv 0]"
  }
}
puts GTQ_DONE
