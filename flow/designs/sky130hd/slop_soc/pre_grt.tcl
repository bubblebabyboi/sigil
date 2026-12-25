# PRE_GLOBAL_ROUTE_TCL for slop_soc_top on sky130hd.
#
# 1. Re-apply ROUTING_LAYER_ADJUSTMENT. ORFS applies it only in
#    floorplan.tcl, so without this a change to it only takes effect
#    from a new floorplan.
set_global_routing_layer_adjustment \
  $::env(MIN_ROUTING_LAYER)-$::env(MAX_ROUTING_LAYER) $::env(ROUTING_LAYER_ADJUSTMENT)

# 2. Block met1-met3 over the OpenRAM macro arrays. The sky130ram LEF
#    OBS is the macros' detailed met1-met3 geometry (tens of thousands
#    of rectangles covering only 6-14 % of the macro), so global and
#    detailed routing both treat the gaps inside the macro as routing
#    space: with only the LEF OBS, detailed routing reached ~1M
#    violations (mostly met1/met2 shorts) after its first iteration.
#    The blockage covers each macro minus an edge band deep enough to
#    keep all signal pins (and their LEF OBS) reachable: per master,
#    the deepest signal-pin extent from each edge (measured from the
#    LEF) plus 2-3 um. On met3 it also leaves out the two columns of
#    met4 power straps from pdn.tcl, whose via3s land on the met3
#    vdd/gnd pins.
#    master {left bottom right top} edge bands (um), macro coordinates
source [file join [file dirname [info script]] sram_macros.tcl]
set slop_sram_band {
  sky130_sram_1rw1r_64x256_8  {78 76 77 19}
  sky130_sram_1rw1r_128x256_8 {127 76 3 29}
  sky130_sram_1rw1r_44x64_8   {58 51 57 29}
}
# met3 keep-out x ranges around the strap groups (relative to the
# group origins in pdn.tcl: straps span a-0.555..a+7.2, b-1.0..b+8.6)
set slop_strap_keepout { {-2.5 9.5} {-3.0 10.5} }

set slop_obs_block [ord::get_db_block]
set slop_obs_dbu [$slop_obs_block getDbUnitsPerMicron]
set slop_obs_n 0
foreach slop_inst [$slop_obs_block getInsts] {
  set slop_master [$slop_inst getMaster]
  if { ![$slop_master isBlock] } { continue }
  set slop_mname [$slop_master getName]
  lassign [dict get $slop_sram_band $slop_mname] bl bb br bt
  lassign [dict get $slop_sram_pdn $slop_mname] slop_a slop_b
  set slop_bbox [$slop_inst getBBox]
  set slop_llx [expr { double([$slop_bbox xMin]) / $slop_obs_dbu }]
  set slop_lly [expr { double([$slop_bbox yMin]) / $slop_obs_dbu }]
  set slop_w [expr { double([$slop_master getWidth]) / $slop_obs_dbu }]
  set slop_h [expr { double([$slop_master getHeight]) / $slop_obs_dbu }]
  switch [$slop_inst getOrient] {
    R0   { set slop_fx 0; set slop_fy 0 }
    MX   { set slop_fx 0; set slop_fy 1 }
    MY   { set slop_fx 1; set slop_fy 0 }
    R180 { set slop_fx 1; set slop_fy 1 }
    default { utl::error PDN 9003 "pre_grt.tcl: unsupported orientation for [$slop_inst getName]" }
  }
  set x1 $bl; set x2 [expr { $slop_w - $br }]
  set y1 $bb; set y2 [expr { $slop_h - $bt }]
  # met3 pieces: [x1,x2] minus the strap keep-outs (macro coordinates)
  lassign $slop_strap_keepout ka kb
  set cuts [list [list [expr { $slop_a + [lindex $ka 0] }] [expr { $slop_a + [lindex $ka 1] }]] \
                 [list [expr { $slop_b + [lindex $kb 0] }] [expr { $slop_b + [lindex $kb 1] }]]]
  set met3_x {}
  set cur $x1
  foreach c [lsort -real -index 0 $cuts] {
    lassign $c c1 c2
    if { $c1 > $cur } { lappend met3_x [list $cur [expr { min($c1, $x2) }]] }
    set cur [expr { max($cur, $c2) }]
  }
  if { $cur < $x2 } { lappend met3_x [list $cur $x2] }
  foreach {layer xs} [list met1 [list [list $x1 $x2]] met2 [list [list $x1 $x2]] met3 $met3_x] {
    set tl [[ord::get_db_tech] findLayer $layer]
    foreach xr $xs {
      lassign [slop_mapx {*}$xr] ax1 ax2
      lassign [slop_mapy $y1 $y2] ay1 ay2
      odb::dbObstruction_create $slop_obs_block $tl \
        [expr { round($ax1 * $slop_obs_dbu) }] [expr { round($ay1 * $slop_obs_dbu) }] \
        [expr { round($ax2 * $slop_obs_dbu) }] [expr { round($ay2 * $slop_obs_dbu) }]
      incr slop_obs_n
    }
  }
}
utl::info PDN 9004 "pre_grt.tcl: $slop_obs_n met1-met3 routing blockages over the SRAM macros"
