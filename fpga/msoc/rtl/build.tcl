set_device GW5AT-LV138PG484AC1/I0 -device_version B

add_file -type verilog ehand_engine.v
add_file -type verilog ehand_bist.v
add_file -type verilog packet_tx.v
add_file -type verilog msoc_top.v
add_file -type cst msoc.cst
add_file -type sdc msoc.sdc

set_option -top_module msoc_top
set_option -output_base_name ehand_msoc

run all
