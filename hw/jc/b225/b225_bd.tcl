# hw/jc/b225/b225_bd.tcl -- block design of the B gate design (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 20, spec 3.5 step 5 and 2.4 to
# 2.6).  Sourced by build_b225.tcl.  hw/jc/a450/a450_bd.tcl's design with the card's B
# levers shape in place of the a450 gate's two B/C pool traffic generators:
#
#   sysclk (200 MHz LVDS) -> clk_wiz_0: clk_out1 100 (HBM APB), clk_out2 200 (HBM ref),
#   clk_out3 125 (clk_core) -> clk_wiz_a (from clk_out2): clk_out1 450 (aclk_a), clk_out2
#   225 (bclk, ruling R17: one MMCM, so aclk_a and bclk are RELATED clocks).
#   lock_and, aclk_reset, core_reset (descending from aclk_reset), apb_rst: the a450 fix's
#   reset tree, unchanged.  No new proc_sys_reset (R29).
#   top  (b225_atop): A as the a450 gate builds it, m00..m26 on gen_pcieep.ENG_PORT_MAP's
#        first 27 SAXI; its loader (0), descriptor fetch (29), ctl and tok (16) masters
#        behind the card's converters, slices and smartconnect.
#   card (b225_top): the card's B and C faces under the card's names: card/clk on
#        clk_core, card/b_aclk on aclk_a, card/b_bclk on bclk, card/rst from core_reset.
#   bcgrant (fk33_bc_grant, the card's grant wrapper) on aclk_a, rstn on aclk_reset;
#        m0, m1 -> bc_rs0, bc_rs1 -> SAXI_30, SAXI_31, no converter (the grant is on the
#        HBM ports' clock).  B joins it pin by pin from card/bst_*.
#   bc_cc0, bc_cc1, bc_ccw: C's three axi_clock_converters, AXI4 (MEASURED, Task 16's
#        probe: AXI3 cannot join the card's AXI4 kv masters), S on clk_core joined to
#        card/kv0, kv1, kv by interface, M on aclk_a joined to the grant's c0_*, c1_*, c_*
#        BY NET (the join hw/jc/card/results/cprobe_2026-11-26/cprobe.txt records as
#        `CPROBE_JOIN_AXI4_S net ok`, and the one gen_jc_card.py builds; this file does not
#        probe, pre-flight ruling P6).
#   b_req_or, c_req_or0, c_req_or1: the grant's requests (gen_pcieep._card_grant_lines).
#        c_req is the OR of the converters' M-side VALIDs on aclk_a (R28): the converters
#        ARE the synchroniser.  ::b225_creq selects it:
#          conv    (default) the card's wiring;
#          nosync  THE CDC TEETH (R28, spec 3.4): c_req from card/kv0_arvalid,
#                  card/kv1_arvalid, card/kv_awvalid on clk_core, bypassing the converters,
#                  so the grant's request flop samples a clk_core level raw on aclk_a.
#                  report_cdc must flag it (build_b225.tcl -cdc-only nosync).
# The grant's pin lists (GRANT_B, GRANT_CRD, GRANT_CWR) and the converters' names, protocol
# and modes are gen_pcieep.py's and gen_jc_card.py's (test_b225.py pins them equal).
# Every CONFIG this file sets is read back.  Sentinels: B225BD_CFG, B225BD_CJOIN,
# B225BD_CREQ, B225BD_RESET, B225BD_DONE; failures are Tcl errors.
create_bd_design b225
# NOTE: sourced at global scope by build_b225.tcl, so no loop variable here may reuse a
# name the build uses afterwards (src, bd, here: MEASURED, a loop over `src` clobbered the
# build's source-tree path)

if {![info exists ::b225_creq]} { set ::b225_creq conv }
if {$::b225_creq ni {conv nosync}} { error "B225BD FAIL: ::b225_creq '$::b225_creq' is not conv or nosync" }

proc b2_want {cell key want} {
  set got [get_property CONFIG.$key [get_bd_cells $cell]]
  if {[string toupper $got] ne [string toupper $want]} {
    error "B225BD_CFG FAIL $cell.$key is \"$got\", not \"$want\""
  }
  puts "B225BD_CFG $cell.$key = $got"
}

set PORTMAP {1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 17 18 19 20 21 22 23 24 25 26 27 28}
# A's other masters: {source interface, converter, register slice, SAXI} (a450_bd.tcl's
# IP_CHAIN without the two pool rows, which the grant takes)
set IP_CHAIN {
  top/x_ld_axi  ld_cdc  ld_rs  0
  top/x_d_axi   d_cdc   d_rs   29
}
set SC_SAXI 16
# the grant's pool (gen_pcieep.CARD_SAXI)
set POOL_SAXI {30 31}
# gen_pcieep.GRANT_B, GRANT_CRD, GRANT_CWR
set GRANT_B   {arvalid arready araddr arlen rvalid rready rdata rlast awvalid awready awaddr awlen wvalid wready wdata wlast bvalid bready}
set GRANT_CRD {arvalid arready araddr arlen rvalid rready rdata rlast}
set GRANT_CWR {awvalid awready awaddr awlen wvalid wready wdata wlast bvalid bready}
# gen_jc_card.C_CC, C_CC_PROTOCOL, C_CC_RW
set C_CC {bc_cc0 kv0 bc_cc1 kv1 bc_ccw kv}
set C_CC_PROTOCOL AXI4
set C_CC_RW {bc_cc0 READ_ONLY bc_cc1 READ_ONLY bc_ccw WRITE_ONLY}

create_bd_cell -type ip -vlnv xilinx.com:ip:util_ds_buf:2.2 sysclk_buf
set_property CONFIG.C_BUF_TYPE {IBUFDS} [get_bd_cells sysclk_buf]
make_bd_intf_pins_external [get_bd_intf_pins sysclk_buf/CLK_IN_D]
set_property name sysclk [get_bd_intf_ports CLK_IN_D_0]
set_property CONFIG.FREQ_HZ 200000000 [get_bd_intf_ports sysclk]

create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0
set_property -dict [list CONFIG.PRIM_IN_FREQ.VALUE_SRC USER] [get_bd_cells clk_wiz_0]
set_property -dict [list CONFIG.PRIM_SOURCE {No_buffer} CONFIG.PRIM_IN_FREQ {200.000} \
  CONFIG.USE_RESET {false} \
  CONFIG.CLKOUT1_USED {true} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {100.000} \
  CONFIG.CLKOUT2_USED {true} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {200.000} \
  CONFIG.CLKOUT3_USED {true} CONFIG.CLKOUT3_REQUESTED_OUT_FREQ {125.000}] [get_bd_cells clk_wiz_0]
foreach {k v} {PRIM_SOURCE No_buffer USE_RESET false CLKOUT1_REQUESTED_OUT_FREQ 100.000
               CLKOUT2_REQUESTED_OUT_FREQ 200.000 CLKOUT3_REQUESTED_OUT_FREQ 125.000} {
  b2_want clk_wiz_0 $k $v
}
connect_bd_net [get_bd_pins sysclk_buf/IBUF_OUT] [get_bd_pins clk_wiz_0/clk_in1]

# aclk_a and bclk: one MMCM, two outputs (R17; gen_jc_card.py under JC_B_LEVERS=1).
# ::b225_aclk_mhz / ::b225_bclk_mhz (build_b225.tcl -clocks): 400/200 by default, the levers
# card's clocks (spec rev 4 section 2.8, gen_jc_card.aclk_a_mhz/bclk_mhz); 450/225 stays
# selectable for the claw-back.  2:1 is required (rtl/gdn_bsplit.vhd: bclk = aclk / 2).
if {![info exists ::b225_aclk_mhz]} { set ::b225_aclk_mhz 400 }
if {![info exists ::b225_bclk_mhz]} { set ::b225_bclk_mhz 200 }
if {[list $::b225_aclk_mhz $::b225_bclk_mhz] ni {{400 200} {450 225}}} {
  error "B225BD FAIL: clocks $::b225_aclk_mhz/$::b225_bclk_mhz are not 400/200 or 450/225"
}
set fa [format %.3f $::b225_aclk_mhz]
set fb [format %.3f $::b225_bclk_mhz]
create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_a
set_property -dict [list CONFIG.PRIM_IN_FREQ.VALUE_SRC USER] [get_bd_cells clk_wiz_a]
set_property -dict [list CONFIG.PRIM_SOURCE {Global_buffer} CONFIG.PRIM_IN_FREQ {200.000} \
  CONFIG.USE_RESET {false} \
  CONFIG.CLKOUT1_USED {true} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ $fa \
  CONFIG.CLKOUT2_USED {true} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ $fb] [get_bd_cells clk_wiz_a]
foreach {k v} [list PRIM_SOURCE Global_buffer USE_RESET false CLKOUT1_REQUESTED_OUT_FREQ $fa \
               CLKOUT2_USED true CLKOUT2_REQUESTED_OUT_FREQ $fb] {
  b2_want clk_wiz_a $k $v
}
# the MMCM's achieved frequencies, read back and refused unless equal to the request with
# the VCO in MMCME4's 800..1600 MHz (MEASURED, clk_wiz 6.0: 400/200 = 1200 MHz /3 /6,
# 450/225 = 1125 MHz /2.5 /5; b225_3_2026-11-29/mmcm_probe)
proc b225_mmcm {cell fin f1 f2} {
  set c [get_bd_cells $cell]
  set d [get_property CONFIG.MMCM_DIVCLK_DIVIDE $c]
  set m [get_property CONFIG.MMCM_CLKFBOUT_MULT_F $c]
  set o0 [get_property CONFIG.MMCM_CLKOUT0_DIVIDE_F $c]
  set o1 [get_property CONFIG.MMCM_CLKOUT1_DIVIDE $c]
  set vco [expr {$fin * $m / $d}]
  set a1 [expr {$vco / $o0}]
  set a2 [expr {$vco / $o1}]
  puts "B225BD_MMCM $cell vco [format %.3f $vco] divclk $d mult $m clkout1 [format %.3f $a1] (/$o0) clkout2 [format %.3f $a2] (/$o1) want $f1 $f2"
  if {$vco < 800.0 || $vco > 1600.0 || abs($a1 - $f1) > 0.001 || abs($a2 - $f2) > 0.001} {
    error "B225BD_MMCM FAIL $cell achieved $a1/$a2 MHz (VCO $vco), requested $f1/$f2"
  }
}
b225_mmcm clk_wiz_a 200.0 $::b225_aclk_mhz $::b225_bclk_mhz
connect_bd_net [get_bd_pins clk_wiz_0/clk_out2] [get_bd_pins clk_wiz_a/clk_in1]

create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 one
set_property -dict [list CONFIG.CONST_VAL {1} CONFIG.CONST_WIDTH {1}] [get_bd_cells one]
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 core_reset
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 aclk_reset
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 apb_rst
# THE RESET TREE: a450_bd.tcl's (the split-on card's), unchanged
create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 lock_and
set_property -dict [list CONFIG.C_SIZE {1} CONFIG.C_OPERATION {and}] [get_bd_cells lock_and]
foreach {k v} {C_SIZE 1 C_OPERATION and} { b2_want lock_and $k $v }
connect_bd_net [get_bd_pins clk_wiz_0/locked] [get_bd_pins lock_and/Op1]
connect_bd_net [get_bd_pins clk_wiz_a/locked] [get_bd_pins lock_and/Op2]
connect_bd_net [get_bd_pins lock_and/Res] [get_bd_pins aclk_reset/dcm_locked]
connect_bd_net [get_bd_pins one/dout] [get_bd_pins aclk_reset/ext_reset_in]
connect_bd_net [get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins core_reset/ext_reset_in]
connect_bd_net [get_bd_pins one/dout] [get_bd_pins core_reset/dcm_locked]
connect_bd_net [get_bd_pins clk_wiz_0/locked] [get_bd_pins apb_rst/dcm_locked]
connect_bd_net [get_bd_pins one/dout] [get_bd_pins apb_rst/ext_reset_in]
connect_bd_net [get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins core_reset/slowest_sync_clk]
connect_bd_net [get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins aclk_reset/slowest_sync_clk]
connect_bd_net [get_bd_pins clk_wiz_0/clk_out1] [get_bd_pins apb_rst/slowest_sync_clk]

create_bd_cell -type ip -vlnv xilinx.com:ip:hbm:1.0 hbm
set_property -dict [list CONFIG.USER_HBM_DENSITY {8GB} CONFIG.USER_HBM_STACK {2} \
  CONFIG.USER_MEMORY_DISPLAY {8192}] [get_bd_cells hbm]
set_property -dict [list CONFIG.USER_HBM_REF_CLK_0 {200} CONFIG.USER_HBM_REF_CLK_1 {200} \
  CONFIG.USER_AXI_INPUT_CLK_FREQ $::b225_aclk_mhz CONFIG.USER_AXI_INPUT_CLK1_FREQ $::b225_aclk_mhz] [get_bd_cells hbm]
set_property -dict [list CONFIG.USER_SWITCH_ENABLE_00 {TRUE} CONFIG.USER_SWITCH_ENABLE_01 {TRUE}] [get_bd_cells hbm]
set SAXI_ON $PORTMAP
foreach {- - - n} $IP_CHAIN { lappend SAXI_ON $n }
lappend SAXI_ON $SC_SAXI
foreach n $POOL_SAXI { lappend SAXI_ON $n }
set SAXI_ON [lsort -integer $SAXI_ON]
if {[llength $SAXI_ON] != 32 || [llength [lsort -unique $SAXI_ON]] != 32} {
  error "B225BD FAIL: SAXI enabled {$SAXI_ON} is not the 32 distinct ports"
}
for {set i 0} {$i < 32} {incr i} {
  set_property [format CONFIG.USER_SAXI_%02d $i] true [get_bd_cells hbm]
}
set_property CONFIG.USER_APB_EN {false} [get_bd_cells hbm]
# the switch clocks: the card's (AXI_00, AXI_16), asked for after the enables (a450_bd.tcl)
set_property -dict [list CONFIG.USER_CLK_SEL_LIST0 {AXI_00_ACLK} CONFIG.USER_CLK_SEL_LIST1 {AXI_16_ACLK}] [get_bd_cells hbm]
b2_want hbm USER_CLK_SEL_LIST0 AXI_00_ACLK
b2_want hbm USER_CLK_SEL_LIST1 AXI_16_ACLK
foreach {k v} [list USER_HBM_DENSITY 8GB USER_HBM_STACK 2 USER_HBM_REF_CLK_0 200 USER_HBM_REF_CLK_1 200 \
               USER_AXI_INPUT_CLK_FREQ $::b225_aclk_mhz USER_AXI_INPUT_CLK1_FREQ $::b225_aclk_mhz \
               USER_SWITCH_ENABLE_00 TRUE USER_SWITCH_ENABLE_01 TRUE \
               USER_APB_EN false] {
  b2_want hbm $k $v
}
for {set i 0} {$i < 32} {incr i} { b2_want hbm [format USER_SAXI_%02d $i] true }
connect_bd_net [get_bd_pins clk_wiz_0/clk_out1] [get_bd_pins hbm/APB_0_PCLK]
connect_bd_net [get_bd_pins clk_wiz_0/clk_out1] [get_bd_pins hbm/APB_1_PCLK]
connect_bd_net [get_bd_pins apb_rst/peripheral_aresetn] [get_bd_pins hbm/APB_0_PRESET_N]
connect_bd_net [get_bd_pins apb_rst/peripheral_aresetn] [get_bd_pins hbm/APB_1_PRESET_N]
connect_bd_net [get_bd_pins clk_wiz_0/clk_out2] [get_bd_pins hbm/HBM_REF_CLK_0]
connect_bd_net [get_bd_pins clk_wiz_0/clk_out2] [get_bd_pins hbm/HBM_REF_CLK_1]
# every SAXI on aclk_a and aclk_reset: A's, the IP chains' and the pool's (R29: AXI_30/31
# on the engine ports' reset net, with bcgrant/rstn)
foreach i $SAXI_ON {
  connect_bd_net [get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins [format hbm/AXI_%02d_ACLK $i]]
  connect_bd_net [get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins [format hbm/AXI_%02d_ARESET_N $i]]
}

# ---- A (a450_bd.tcl's `top`, the entity b225_atop) ---------------------------------------
create_bd_cell -type module -reference b225_atop top
set busif {}
for {set m 0} {$m < 27} {incr m} { lappend busif [format m%02d_axi $m] }
set busif [join $busif :]
set got [get_property CONFIG.ASSOCIATED_BUSIF [get_bd_pins top/aclk_a]]
if {$got ne $busif} {
  set_property CONFIG.ASSOCIATED_BUSIF $busif [get_bd_pins top/aclk_a]
  set got [get_property CONFIG.ASSOCIATED_BUSIF [get_bd_pins top/aclk_a]]
}
if {$got ne $busif} { error "B225BD FAIL: top/aclk_a ASSOCIATED_BUSIF is \"$got\"" }
puts "B225BD ASSOCIATED_BUSIF top/aclk_a = 27 interfaces"
connect_bd_net [get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins top/clk_core]
connect_bd_net [get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins top/core_rstn]
connect_bd_net [get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins top/aclk_a]
connect_bd_net [get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins top/hbm_aresetn]
proc b2_seg32 {sp n} {
  for {set g 0} {$g < 32} {incr g} {
    assign_bd_address -target_address_space [get_bd_addr_spaces $sp] \
      -offset [format 0x%X [expr {$g * 0x10000000}]] -range 256M \
      [get_bd_addr_segs [format "hbm/SAXI_%02d/HBM_MEM%02d" $n $g]]
  }
  set k [llength [get_bd_addr_segs -quiet -of_objects [get_bd_addr_spaces $sp]]]
  if {$k != 32} { error "B225BD FAIL: $sp maps $k segments, not 32" }
}
for {set m 0} {$m < 27} {incr m} {
  set s [lindex $PORTMAP $m]
  connect_bd_intf_net [get_bd_intf_pins [format top/m%02d_axi $m]] [get_bd_intf_pins [format hbm/SAXI_%02d $s]]
  b2_seg32 [format top/m%02d_axi $m] $s
}
puts "B225BD PORTMAP $PORTMAP"

proc b2_rs {name} {
  create_bd_cell -type ip -vlnv xilinx.com:ip:axi_register_slice:2.1 $name
  set_property -dict [list CONFIG.PROTOCOL {AXI3} CONFIG.REG_AW {1} CONFIG.REG_AR {1} CONFIG.REG_W {1} CONFIG.REG_R {1} CONFIG.REG_B {1}] [get_bd_cells $name]
  foreach {k v} {PROTOCOL AXI3 REG_AW 1 REG_AR 1 REG_W 1 REG_R 1 REG_B 1} { b2_want $name $k $v }
  connect_bd_net [get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins $name/aclk]
  connect_bd_net [get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins $name/aresetn]
}
set busc [get_property CONFIG.ASSOCIATED_BUSIF [get_bd_pins top/clk_core]]
foreach i {x_ld_axi x_d_axi x_ctl_axi x_tok_axi} {
  if {[lsearch -exact [split $busc :] $i] < 0} { error "B225BD FAIL: top/clk_core ASSOCIATED_BUSIF \"$busc\" lacks $i" }
}
foreach {isrc cc rs n} $IP_CHAIN {
  create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 $cc
  set pr [get_property CONFIG.PROTOCOL [get_bd_intf_pins $isrc]]
  set_property CONFIG.PROTOCOL $pr [get_bd_cells $cc]
  b2_want $cc PROTOCOL $pr
  if {$pr ne "AXI3"} { error "B225BD FAIL: $isrc PROTOCOL is $pr, not AXI3" }
  connect_bd_intf_net [get_bd_intf_pins $isrc] [get_bd_intf_pins $cc/S_AXI]
  connect_bd_net [get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins $cc/s_axi_aclk]
  connect_bd_net [get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins $cc/s_axi_aresetn]
  connect_bd_net [get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins $cc/m_axi_aclk]
  connect_bd_net [get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins $cc/m_axi_aresetn]
  b2_rs $rs
  connect_bd_intf_net [get_bd_intf_pins $cc/M_AXI] [get_bd_intf_pins $rs/S_AXI]
  connect_bd_intf_net [get_bd_intf_pins $rs/M_AXI] [get_bd_intf_pins [format hbm/SAXI_%02d $n]]
  b2_seg32 $isrc $n
  puts "B225BD IP $isrc -> $cc -> $rs -> SAXI_[format %02d $n]"
}
create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi jtag_hbm
set_property -dict [list CONFIG.M_AXI_DATA_WIDTH {64} CONFIG.M_AXI_ADDR_WIDTH {64}] [get_bd_cells jtag_hbm]
b2_want jtag_hbm M_AXI_ADDR_WIDTH 64
connect_bd_net [get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins jtag_hbm/aclk]
connect_bd_net [get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins jtag_hbm/aresetn]
create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 hbm_sc
set_property -dict [list CONFIG.NUM_SI {3} CONFIG.NUM_MI {1} CONFIG.NUM_CLKS {2}] [get_bd_cells hbm_sc]
foreach {k v} {NUM_SI 3 NUM_MI 1 NUM_CLKS 2} { b2_want hbm_sc $k $v }
connect_bd_intf_net [get_bd_intf_pins jtag_hbm/M_AXI] [get_bd_intf_pins hbm_sc/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins top/x_ctl_axi] [get_bd_intf_pins hbm_sc/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins top/x_tok_axi] [get_bd_intf_pins hbm_sc/S02_AXI]
connect_bd_net [get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins hbm_sc/aclk]
connect_bd_net [get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins hbm_sc/aresetn]
connect_bd_net [get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins hbm_sc/aclk1]
b2_rs sc_rs
connect_bd_intf_net [get_bd_intf_pins hbm_sc/M00_AXI] [get_bd_intf_pins sc_rs/S_AXI]
connect_bd_intf_net [get_bd_intf_pins sc_rs/M_AXI] [get_bd_intf_pins [format hbm/SAXI_%02d $SC_SAXI]]
foreach sp {jtag_hbm/Data top/x_ctl_axi top/x_tok_axi} { b2_seg32 $sp $SC_SAXI }
puts "B225BD IP jtag_hbm,top/x_ctl_axi,top/x_tok_axi -> hbm_sc -> sc_rs -> SAXI_[format %02d $SC_SAXI]"

# ---- B and C: the card face, the grant, C's converters (gen_jc_card.py, JC_B_LEVERS=1) ----
create_bd_cell -type module -reference b225_top card
# B's engine count (::b225_nb_eng, run_b225.sh --nb-eng; default 3), set and read back
if {![info exists ::b225_nb_eng]} { set ::b225_nb_eng 3 }
set_property CONFIG.NB_ENG $::b225_nb_eng [get_bd_cells card]
b2_want card NB_ENG $::b225_nb_eng
create_bd_cell -type module -reference fk33_bc_grant bcgrant
foreach c {card bcgrant} {
  foreach i [get_bd_intf_pins -quiet $c/*] { puts "B225BD INTF $c [file tail $i]" }
}
foreach i {bst kv0 kv1 kv} {
  if {[llength [get_bd_intf_pins -quiet card/$i]] != 1} { error "B225BD FAIL: card/$i was not inferred as an interface" }
}
# CLOCKS: the card on clk_core; its split B on b_aclk (aclk_a) and b_bclk (bclk); the grant
# on aclk_a
connect_bd_net [get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins card/clk]
connect_bd_net [get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins bcgrant/clk]
connect_bd_net [get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins card/b_aclk]
connect_bd_net [get_bd_pins clk_wiz_a/clk_out2] [get_bd_pins card/b_bclk]
# RESETS (gen_pcieep._card_reset_lines(grant_rstn=aclk_reset/peripheral_aresetn))
set_property CONFIG.POLARITY ACTIVE_HIGH [get_bd_pins card/rst]
set_property CONFIG.POLARITY ACTIVE_LOW  [get_bd_pins bcgrant/rstn]
connect_bd_net [get_bd_pins core_reset/peripheral_reset]   [get_bd_pins card/rst]
connect_bd_net [get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins bcgrant/rstn]
# C behind three clock converters (gen_jc_card.c_cc_lines)
foreach {cc intf} $C_CC {
  set cp [get_property CONFIG.PROTOCOL [get_bd_intf_pins card/$intf]]
  if {$cp ne $C_CC_PROTOCOL} { error "B225BD FAIL: card/$intf PROTOCOL is $cp, not $C_CC_PROTOCOL" }
  create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 $cc
  set_property -dict [list CONFIG.PROTOCOL $C_CC_PROTOCOL] [get_bd_cells $cc]
  b2_want $cc PROTOCOL $C_CC_PROTOCOL
  connect_bd_net [get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins $cc/s_axi_aclk]
  connect_bd_net [get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins $cc/s_axi_aresetn]
  connect_bd_net [get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins $cc/m_axi_aclk]
  connect_bd_net [get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins $cc/m_axi_aresetn]
  connect_bd_intf_net [get_bd_intf_pins card/$intf] [get_bd_intf_pins $cc/S_AXI]
}
# B and C onto the grant (gen_pcieep._card_grant_lines(c_src=bc_cc*/m_axi_)): B pin by pin
# from the card, C pin by pin from the converters' M side (the net join)
foreach sig $GRANT_B {
  connect_bd_net [get_bd_pins bcgrant/b_$sig] [get_bd_pins card/bst_$sig]
}
foreach {i csrc} {0 bc_cc0/m_axi_ 1 bc_cc1/m_axi_} {
  foreach sig $GRANT_CRD { connect_bd_net [get_bd_pins bcgrant/c${i}_$sig] [get_bd_pins $csrc$sig] }
}
foreach sig $GRANT_CWR { connect_bd_net [get_bd_pins bcgrant/c_$sig] [get_bd_pins bc_ccw/m_axi_$sig] }
puts "B225BD_CJOIN net"
# THE REQUESTS (gen_pcieep._card_grant_lines): a master's own VALID is its request
create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 b_req_or
set_property -dict [list CONFIG.C_SIZE {1} CONFIG.C_OPERATION {or}] [get_bd_cells b_req_or]
connect_bd_net [get_bd_pins card/bst_arvalid] [get_bd_pins b_req_or/Op1]
connect_bd_net [get_bd_pins card/bst_awvalid] [get_bd_pins b_req_or/Op2]
connect_bd_net [get_bd_pins b_req_or/Res]   [get_bd_pins bcgrant/b_req]
if {$::b225_creq eq "conv"} {
  set rq {bc_cc0/m_axi_arvalid bc_cc1/m_axi_arvalid bc_ccw/m_axi_awvalid}
} else {
  # THE TEETH: C's clk_core VALIDs straight into the aclk_a grant
  set rq {card/kv0_arvalid card/kv1_arvalid card/kv_awvalid}
}
create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 c_req_or0
set_property -dict [list CONFIG.C_SIZE {1} CONFIG.C_OPERATION {or}] [get_bd_cells c_req_or0]
connect_bd_net [get_bd_pins [lindex $rq 0]] [get_bd_pins c_req_or0/Op1]
connect_bd_net [get_bd_pins [lindex $rq 1]] [get_bd_pins c_req_or0/Op2]
create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 c_req_or1
set_property -dict [list CONFIG.C_SIZE {1} CONFIG.C_OPERATION {or}] [get_bd_cells c_req_or1]
connect_bd_net [get_bd_pins c_req_or0/Res]  [get_bd_pins c_req_or1/Op1]
connect_bd_net [get_bd_pins [lindex $rq 2]] [get_bd_pins c_req_or1/Op2]
connect_bd_net [get_bd_pins c_req_or1/Res]  [get_bd_pins bcgrant/c_req]
puts "B225BD_CREQ $::b225_creq [join $rq ,]"
# the grant's pool onto SAXI_30/31, no converter (gen_jc_card.pool_split_lines)
foreach i {0 1} n $POOL_SAXI {
  set gp [get_property CONFIG.PROTOCOL [get_bd_intf_pins bcgrant/m$i]]
  if {$gp ne "AXI3"} { error "B225BD FAIL: bcgrant/m$i PROTOCOL is $gp, not AXI3" }
  b2_rs bc_rs$i
  connect_bd_intf_net [get_bd_intf_pins bcgrant/m$i] [get_bd_intf_pins bc_rs$i/S_AXI]
  connect_bd_intf_net [get_bd_intf_pins bc_rs$i/M_AXI] [get_bd_intf_pins [format hbm/SAXI_%02d $n]]
  b2_seg32 bcgrant/m$i $n
  puts "B225BD POOL bcgrant/m$i -> bc_rs$i -> SAXI_$n"
}

create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 led_x
set_property -dict [list CONFIG.C_SIZE {1} CONFIG.C_OPERATION {xor}] [get_bd_cells led_x]
connect_bd_net [get_bd_pins top/led] [get_bd_pins led_x/Op1]
connect_bd_net [get_bd_pins card/led] [get_bd_pins led_x/Op2]
create_bd_port -dir O led
connect_bd_net [get_bd_pins led_x/Res] [get_bd_ports led]
validate_bd_design
foreach r {core_reset aclk_reset} {
  set erh [get_property CONFIG.C_EXT_RESET_HIGH [get_bd_cells $r]]
  if {$erh ne "0"} { error "B225BD_RESET FAIL $r CONFIG.C_EXT_RESET_HIGH is \"$erh\", not 0" }
  puts "B225BD_RESET $r C_EXT_RESET_HIGH $erh"
}
# C's converters after validation (gen_jc_card.c_cc_check_lines): the M side joins the grant
# by net, so a 32-bit address here would truncate silently
foreach {cc mode} $C_CC_RW {
  foreach {k v} [list ADDR_WIDTH 33 DATA_WIDTH 256 READ_WRITE_MODE $mode] { b2_want $cc $k $v }
}
save_bd_design
puts "B225BD_DONE"
