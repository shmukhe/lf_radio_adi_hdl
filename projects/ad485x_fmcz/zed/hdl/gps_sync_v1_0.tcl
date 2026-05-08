# Definitional proc to organize widgets for parameters.
proc init_gui { IPINST } {
  catch {ipgui::add_param $IPINST -name "Component_Name"}
  catch {ipgui::add_page  $IPINST -name "Page 0"}
}
