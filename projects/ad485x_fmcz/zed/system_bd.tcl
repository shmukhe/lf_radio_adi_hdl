##############################################################################
## Copyright (C) 2023-2024 Analog Devices, Inc. All rights reserved.
### SPDX short identifier: ADIBSD
###############################################################################

source $ad_hdl_dir/projects/common/zed/zed_system_bd.tcl

# Add custom HDL sources so module references resolve during BD creation.
# adi_project_files runs after adi_project (which sources this file), so
# files in hdl/ must be added here, before ad485x_fmcz_bd.tcl is sourced.
add_files -norecurse -fileset sources_1 [file normalize "hdl/gps_sync.v"]

# Vivado 2025.1 requires the mref xgui scaffold to exist before
# create_bd_cell -type module -reference fires. It is not auto-generated
# on a clean build; use file copy (OS CopyFile) rather than open/puts/close
# to avoid corrupting Vivado's Tcl channel state.
set _pdir [get_property DIRECTORY [current_project]]
set _pname [current_project]
set _xdir "${_pdir}/${_pname}.gen/sources_1/bd/mref/gps_sync/xgui"
if {![file exists "${_xdir}/gps_sync_v1_0.tcl"]} {
  file mkdir ${_xdir}
  file copy [file normalize "hdl/gps_sync_v1_0.tcl"] ${_xdir}
}
unset _pdir _pname _xdir

source ../common/ad485x_fmcz_bd.tcl
source $ad_hdl_dir/projects/scripts/adi_pd.tcl

#system ID
ad_ip_parameter axi_sysid_0 CONFIG.ROM_ADDR_BITS 9
ad_ip_parameter rom_sys_0 CONFIG.PATH_TO_FILE "$mem_init_sys_file_path/mem_init_sys.txt"
ad_ip_parameter rom_sys_0 CONFIG.ROM_ADDR_BITS 9
set sys_cstring "LVDS_CMOS_N=$LVDS_CMOS_N, DEVICE=$DEVICE"
sysid_gen_sys_init_file $sys_cstring
