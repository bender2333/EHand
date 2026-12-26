"""Stage an unmodified OPi MSOC chapter-2.10.2-pcie_dma_demo tree privately."""
import sys, shutil, re
from pathlib import Path
vendor, dest = map(Path,sys.argv[1:3])
here=Path(__file__).resolve().parent
src=vendor/'src'
assert (src/'top.v').is_file()
dest.mkdir(exist_ok=False)
shutil.copytree(src,dest/'src')
top=dest/'src/top.v'
s=top.read_bytes().decode('latin1')
s=s.replace('`include "top_define.v"','`include "src/include/top_define.v"')
# Avoid auto-placement of unused scope outputs.
s=re.sub(r'(?m)^,\s*output\s+(?:\[6:0\]\s+)?(?:test_o|tp0|tp1)\b[^\n]*','',s)
s=s.replace('localparam PCIE_DLY','wire tp0,tp1; wire [6:0] test_o;\nlocalparam PCIE_DLY',1)
# Leave the LED bank and dual-purpose SSPI pins untouched.
s=re.sub(r'(?m)^,\s*output\s+\[3:0\]\s+led\b[^\n]*','',s)
s=re.sub(r'(?m)^assign\s+led\[[0-3]\][^\n]*','',s)
cst=dest/'src/pcie_dma_demo.cst'
cst.write_bytes(b''.join(x for x in cst.read_bytes().splitlines(True) if b'led[' not in x))
pattern=r'\{cc_mem_rd_data\s*,\s*cc_ctrl_rd_data\s*\}'
assert len(re.findall(pattern,s))==1
s=re.sub(pattern,'{cc_mem_rd_data, ehand_cpl}',s)
# The mailbox alone receives the host's write data. Never pass command
# payloads to the demo's channel switches / DMA registers.
s,count=re.subn(r'\.req_tlp_reg_data\s*\(rx_ctrl_tlp_reg_data\s*\)', ".req_tlp_reg_data(32'd0)",s)
assert count==1
i=s.index('wire [256*2-1:0]')
s=s[:i]+"""
wire [255:0] ehand_cpl;
ehand_bridge u_ehand (
    .clk(tlp_clk), .rst_n(!tlp_rst),
    .wr(rx_ctrl_tlp_reg_data_en), .addr(rx_ctrl_tlp_addr_l[13:0]),
    .wd(rx_ctrl_tlp_reg_data), .cpl_in(cc_ctrl_rd_data),
    .cpl_out(ehand_cpl));
"""+s[i:]
top.write_bytes(s.encode('latin1'))
files=['arb/arbiter_encryption.v','gowin_pll/gowin_pll.v','include/top_define.v','pcie/tlp_dec_encrypt.v','serdes/pcie_controller/pcie_controller.v','serdes/serdes.v','top.v']
for name in ['ehand_engine.v','ehand_command.v','ehand_config_bist.v','ehand_mailbox.v','ehand_bridge.v']:
    path=here/name if name!='ehand_engine.v' else here.parent/'rtl'/name
    shutil.copyfile(path,dest/'src'/name)
    files.append(name)
tcl='set_device GW5AT-LV138PG484AC1/I0 -device_version B\n'
tcl+=''.join('add_file -type verilog src/'+f+'\n' for f in files)
tcl+="""
add_file -type cst src/pcie_dma_demo.cst
add_file -type sdc src/pcie_dma_demo.sdc
set_csr src/serdes/serdes.csr
set_option -top_module top
set_option -output_base_name ehand_pcie
set_option -place_option 2
set_option -timing_driven 1
run all
"""
if '--alt-place' in sys.argv[3:]:
    tcl=tcl.replace('-place_option 2','-place_option 3')
(dest/'build.tcl').write_text(tcl)
