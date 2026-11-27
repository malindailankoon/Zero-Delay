package require -exact qsys 21.1
create_system jtagMasterIP
set_project_property DEVICE_FAMILY "Cyclone IV E"
set_project_property DEVICE EP4CE115F29C7
add_instance master_0 altera_jtag_avalon_master 21.1
set_instance_parameter_value master_0 USE_PLI 0
add_interface clk clock sink
set_interface_property clk EXPORT_OF master_0.clk
add_interface clk_reset reset sink
set_interface_property clk_reset EXPORT_OF master_0.clk_reset
add_interface master avalon master
set_interface_property master EXPORT_OF master_0.master
add_interface master_reset reset source
set_interface_property master_reset EXPORT_OF master_0.master_reset
save_system jtagMasterIP.qsys
