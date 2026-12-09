open_checkpoint /mnt/storage/fk33_builds/jccard_tp3h/proj/jc_card_routed.dcp
foreach c [lsort [get_cells -hier -filter {REF_NAME == GTYE4_CHANNEL}]] {
  set loc [get_property LOC $c]
  foreach p {TXDIFFCTRL[0] TXDIFFCTRL[3] TXDIFFCTRL[4] TXPOSTCURSOR[2] RXLPMEN TXPOLARITY} {
    set pin [get_pins $c/$p]
    set drv [get_pins -quiet -leaf -of [get_nets -quiet -segments -of $pin] -filter {DIRECTION == OUT}]
    set dref [expr {$drv eq "" ? "-" : [get_property REF_NAME [get_cells -of [lindex $drv 0]]]}]
    set sp [all_fanin -quiet -flat -startpoints_only -only_cells $pin]
    set spr [lsort -unique [get_property REF_NAME $sp]]
    puts "GTQ2 $loc $p drv=$dref [lindex $drv 0] startpoints=[llength $sp] refs=$spr first=[lindex $sp 0]"
  }
}
puts GTQ2_DONE
