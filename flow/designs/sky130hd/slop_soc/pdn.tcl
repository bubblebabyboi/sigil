# slop_soc_top on sky130hd: power grid (PDN_TCL in config.mk).
#
# The standard-cell grid is the platform one (platforms/sky130hd/
# pdn.tcl): met1 rails, met4 vertical and met5 horizontal stripes.
# The platform macro grids do not fit the OpenRAM macros used here
# (sky130ram sky130_sram_1rw1r_{64x256,128x256,44x64}_8):
#  - their supply pins are named vdd/gnd, which the platform
#    global connections do not match;
#  - those pins are only small met3 squares (0.49 x 0.49 um), with
#    no met4 pins for the platform's met4-met5 macro connection.
#    In every one of the three macros the squares line up in two
#    groups of five full-height columns (the "left" and "right"
#    groups below; the two mixed vdd/gnd columns between them are
#    not used);
#  - the GDS has met4 (signal routing) in a strip along the bottom
#    edge that the LEF does not declare (LEF OBS stops at met3).
# So each macro gets its own grid of met4 straps placed exactly over
# its pin columns (via3 to the met3 pins, via4 to the core met5
# stripes), and a met4 routing obstruction over the undeclared strip,
# which also cuts the straps there. Strap edges are listed in the
# macro's own coordinates (pdngen applies the placed orientation to
# instance grids; the obstruction box is mirrored here).

####################################
# global connections
####################################
add_global_connection -net {VDD} -inst_pattern {.*} -pin_pattern {^VDD$} -power
add_global_connection -net {VDD} -inst_pattern {.*} -pin_pattern {^VDDPE$}
add_global_connection -net {VDD} -inst_pattern {.*} -pin_pattern {^VDDCE$}
add_global_connection -net {VDD} -inst_pattern {.*} -pin_pattern {VPWR}
add_global_connection -net {VDD} -inst_pattern {.*} -pin_pattern {VPB}
add_global_connection -net {VDD} -inst_pattern {.*} -pin_pattern {^vdd$}
add_global_connection -net {VSS} -inst_pattern {.*} -pin_pattern {^VSS$} -ground
add_global_connection -net {VSS} -inst_pattern {.*} -pin_pattern {^VSSE$}
add_global_connection -net {VSS} -inst_pattern {.*} -pin_pattern {VGND}
add_global_connection -net {VSS} -inst_pattern {.*} -pin_pattern {VNB}
add_global_connection -net {VSS} -inst_pattern {.*} -pin_pattern {^gnd$}
global_connect

####################################
# voltage domains
####################################
set_voltage_domain -name {CORE} -power {VDD} -ground {VSS}

####################################
# standard cell grid (platform)
####################################
define_pdn_grid -name {grid} -voltage_domains {CORE} -pins {met5}
add_pdn_stripe -grid {grid} -layer {met1} -width {0.48} -pitch {5.44} -offset {0} -followpins
add_pdn_stripe -grid {grid} -layer {met4} -width {1.600} -pitch {27.140} -offset {13.570}
add_pdn_stripe -grid {grid} -layer {met5} -width {1.600} -pitch {27.200} -offset {13.600}
add_pdn_connect -grid {grid} -layers {met1 met4}
add_pdn_connect -grid {grid} -layers {met4 met5}

####################################
# OpenRAM macro grids
####################################
source [file join [file dirname [info script]] sram_macros.tcl]

set slop_block [ord::get_db_block]
set slop_dbu [$slop_block getDbUnitsPerMicron]
set slop_met4 [[ord::get_db_tech] findLayer met4]
set slop_ngrid 0
foreach slop_inst [$slop_block getInsts] {
  set slop_master [$slop_inst getMaster]
  if { ![$slop_master isBlock] } { continue }
  set slop_mname [$slop_master getName]
  if { ![dict exists $slop_sram_pdn $slop_mname] } {
    utl::error PDN 9001 "slop pdn.tcl: no macro grid for master $slop_mname"
  }
  lassign [dict get $slop_sram_pdn $slop_mname] slop_a slop_b slop_obs
  set slop_orient [$slop_inst getOrient]
  set slop_bb [$slop_inst getBBox]
  set slop_llx [expr { double([$slop_bb xMin]) / $slop_dbu }]
  set slop_lly [expr { double([$slop_bb yMin]) / $slop_dbu }]
  set slop_w [expr { double([$slop_master getWidth]) / $slop_dbu }]
  set slop_h [expr { double([$slop_master getHeight]) / $slop_dbu }]
  switch $slop_orient {
    R0     { set slop_fx 0; set slop_fy 0 }
    MX     { set slop_fx 0; set slop_fy 1 }
    MY     { set slop_fx 1; set slop_fy 0 }
    R180   { set slop_fx 1; set slop_fy 1 }
    default {
      utl::error PDN 9002 "slop pdn.tcl: [$slop_inst getName] has orientation $slop_orient (only R0/MX/MY/R180 supported)"
    }
  }
  # met4 routing obstruction over the undeclared GDS met4 strip
  lassign $slop_obs ox1 oy1 ox2 oy2
  lassign [slop_mapx $ox1 $ox2] ax1 ax2
  lassign [slop_mapy $oy1 $oy2] ay1 ay2
  odb::dbObstruction_create $slop_block $slop_met4 \
    [expr { round($ax1 * $slop_dbu) }] [expr { round($ay1 * $slop_dbu) }] \
    [expr { round($ax2 * $slop_dbu) }] [expr { round($ay2 * $slop_dbu) }]

  set slop_g "slop_sram_grid_[incr slop_ngrid]"
  define_pdn_grid -name $slop_g -voltage_domains {CORE} -macro \
    -instances [list [slop_glob_quote [$slop_inst getName]]] \
    -halo {2.0 2.0 2.0 2.0}
  foreach {slop_org slop_straps} [list $slop_a $slop_sram_left $slop_b $slop_sram_right] {
    foreach slop_s $slop_straps {
      lassign $slop_s net x1 x2
      # pdngen places instance-grid stripes in the macro's own
      # (unrotated) frame, then applies the placed orientation;
      # -offset is the strap centre from the macro's left edge.
      add_pdn_stripe -grid $slop_g -layer {met4} -nets [list $net] \
        -width [format %.3f [expr { $x2 - $x1 }]] -pitch 5000 \
        -offset [format %.3f [expr { $slop_org + ($x1 + $x2) / 2.0 }]]
    }
  }
  add_pdn_connect -grid $slop_g -layers {met3 met4}
  add_pdn_connect -grid $slop_g -layers {met4 met5}
}
