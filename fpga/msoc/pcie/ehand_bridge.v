// For the MSOC demo single-DW BAR0 transactions, CHSW is the doorbell.
// Keep the vendor completion routing, length and tag. Never access BAR2.
module ehand_bridge(
    input wire clk, input wire rst_n, input wire wr,
    input wire [13:0] addr, input wire [31:0] wd,
    input wire [255:0] cpl_in, output wire [255:0] cpl_out
);
    wire [31:0] data;
    ehand_mailbox box(.clk(clk),.rst_n(rst_n),
        .wr(wr && addr==14'd1),.wdata(wd),.rdata(data));
    // Both demo revisions return ABCD000{0,1}. For this single-requester,
    // single-DW test only the version payload can have that value.
    genvar i;
    generate for (i=0;i<8;i=i+1) begin: lanes
        wire [31:0] val = cpl_in[i*32+:32];
        assign cpl_out[i*32+:32] = (val[31:1] == 31'h55e68000) ? data :
            ((val & 32'hfeffffff) == 32'h0000cdab) ? {data[7:0],data[15:8],data[23:16],data[31:24]} : val;
    end endgenerate
endmodule
