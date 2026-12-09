open_checkpoint /mnt/storage/fk33_builds/jccard_tp3h/proj/jc_card_routed.dcp
foreach k {0 1 6} {
  foreach b {0 4 12 15} {
    set ff [get_cells u_bd/jcc_i/tpl/inst/gana[$k].ana_s1_reg[$b]]
    set d [get_pins $ff/D]
    set sp [all_fanin -quiet -flat -startpoints_only -only_cells $d]
    set n [get_nets -quiet -segments -of $d]
    set const [lsort -unique [get_property TYPE $n]]
    puts "GTQ4 gana[$k] bit $b D_net_types=$const startpoints=[llength $sp] [lrange $sp 0 2]"
  }
}
puts GTQ4_DONE
