`timescale 1ns/1ps

// Self-checking testbench for ehand_bridge.
// - 100 MHz synchronous clock, synchronous active-low reset (low for 5 clocks).
// - Single-DW completions carrying ABCD0000 / ABCD0001 (little-endian host
//   order, OR their reversed byte order) must be replaced by the mailbox
//   reply. Other lanes must stay unchanged.
// - Writes are one clock wide, each followed by 6 idle clocks.
// - Non-target write addresses (addr != 1) must not reach the mailbox.
module tb_bridge;

    reg          clk = 1'b0;
    reg          rst_n = 1'b0;
    reg          wr = 1'b0;
    reg  [13:0]  addr = 14'd0;
    reg  [31:0]  wd = 32'd0;
    reg  [255:0] cpl_in = 256'd0;
    wire [255:0] cpl_out;

    // 100 MHz
    always #5 clk = ~clk;

    ehand_bridge dut (
        .clk     (clk),
        .rst_n   (rst_n),
        .wr      (wr),
        .addr    (addr),
        .wd      (wd),
        .cpl_in  (cpl_in),
        .cpl_out (cpl_out)
    );

    integer errors = 0;

    function [31:0] bswap;
        input [31:0] d;
        begin
            bswap = {d[7:0], d[15:8], d[23:16], d[31:24]};
        end
    endfunction

    // Expected lane given the mailbox reply word that should be substituted.
    function [31:0] exp_lane;
        input [31:0] v;
        input [31:0] reply;
        begin
            if (v[31:1] == 31'h55E68000)
                exp_lane = reply;               // "ABCD0000" in little-endian
            else if ((v & 32'hFEFFFFFF) == 32'h0000CDAB)
                exp_lane = bswap(reply);        // "ABCD0001" in big-endian order
            else
                exp_lane = v;                   // untouched
        end
    endfunction

    integer lane_i;
    reg [31:0] got;
    reg [31:0] exp;

    // Checks one 256-bit completion vector against the expected reply.
    // Also sanity-checks the vector itself so the test is not vacuous:
    // at least one lane is a target and at least one is untouched.
    task automatic check_vector;
        input [255:0] vec;
        input [31:0]  reply;
        input [8*16-1:0] label;
        integer n_target, n_other;
        reg [31:0] v;
        begin
            n_target = 0;
            n_other  = 0;
            cpl_in = vec;               // combinational path: valid immediately
            #1;
            for (lane_i = 0; lane_i < 8; lane_i = lane_i + 1) begin
                v   = vec[lane_i*32 +: 32];
                got = cpl_out[lane_i*32 +: 32];
                exp = exp_lane(v, reply);
                if (exp === reply || exp === bswap(reply)) n_target = n_target + 1;
                if (v[31:1] != 31'h55E68000 && (v & 32'hFEFFFFFF) != 32'h0000CDAB)
                    n_other = n_other + 1;
                if (got !== exp) begin
                    $display("ERROR vector %0s lane %0d: in=%08x got=%08x exp=%08x",
                             label, lane_i, v, got, exp);
                    errors = errors + 1;
                end
            end
            if (n_target == 0 || n_other == 0) begin
                $display("ERROR vector %0s is malformed (target=%0d other=%0d)",
                         label, n_target, n_other);
                errors = errors + 1;
            end
        end
    endtask

    // One-clock-wide write, then 6 idle clocks (7 clocks total per write).
    task automatic do_write;
        input [13:0] a;
        input [31:0] d;
        begin
            @(negedge clk);
            addr = a;
            wd   = d;
            wr   = 1'b1;
            @(posedge clk);         // write edge: mailbox samples wr/addr/wd
            @(negedge clk);
            wr   = 1'b0;
            repeat (6) @(posedge clk);
        end
    endtask

    // Expected completion vectors (256 bit = 8 x 32 bit lanes, lane 0 low).
    //  V0: target words in little-endian host order, others untouched.
    //  V1: target words as reversed byte order, others untouched.
    //  V2: targets in both orders plus misleading near-matches that must
    //      NOT be replaced (ABCD0000/1 in the *wrong* endianness position,
    //      a tag with bit0=1 that is not a target, and plain data).
    reg [255:0] V0 = 256'hDEAD_BEEF_55E6_8000_0000_CDAB_FEFF_FFFF_ABCD_0001_ABCD_0000_1234_5678_55E6_8001;
    reg [255:0] V1 = 256'h55E6_8001_0100_CDAB_CDAB_0000_1234_5678_DEAD_BEEF_0100_CDAB_55E6_8001_ABCD_0000;
    reg [255:0] V2 = 256'h55E6_8000_ABCD_0001_55E6_8001_0100_CDAB_ABCD_0000_CDAB_0000_1234_5678_0000_CDAB;

    reg [31:0] r;

    // Numeric check: reads the mailbox reply word directly (it is
    // combinational on rdata_w, settled two clocks after a selector write).
    task automatic check_sel;
        input [7:0]  sel;
        input [8*6-1:0] name;
        input [31:0] expv;
        begin
            do_write(14'd1, {24'hA4_0000, sel}); // A4 selector
            r = dut.box.rdata;
            // Selector settles 2 clocks after the write edge; 6 idle clocks
            // already passed, so rdata_w is stable here.
            if (r !== expv) begin
                $display("ERROR selector %0d (%0s): got=%08x exp=%08x",
                         sel, name, r, expv);
                errors = errors + 1;
            end else begin
                $display("selector %0d (%0s) = %08x OK", sel, name, r);
            end
        end
    endtask

    initial begin
        // ---- synchronous reset, 5 clocks --------------------------------
        rst_n = 1'b0;
        wr    = 1'b0;
        addr  = 14'd0;
        wd    = 32'd0;
        repeat (5) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // ---- after reset: selector 0 -> magic ----------------------------
        r = dut.box.rdata;
        if (r !== 32'h45484E32) begin
            $display("ERROR reset magic got=%08x", r);
            errors = errors + 1;
        end

        // ---- completion substitution with the reset reply ----------------
        check_vector(V0, 32'h45484E32, "V0");
        check_vector(V1, 32'h45484E32, "V1");
        check_vector(V2, 32'h45484E32, "V2");

        // ---- non-target write addresses are ignored ----------------------
        // All of these must leave the mailbox (magic) and selector alone.
        do_write(14'd0, 32'hA1_EF4018);
        do_write(14'd2, 32'hA2_000000);
        do_write(14'd3, 32'hA3_0A1234);
        do_write(14'd4, 32'hA4_000001);
        do_write(14'h3FFF, 32'hA1_EF4018);
        r = dut.box.rdata;
        if (r !== 32'h45484E32) begin
            $display("ERROR non-target writes changed reply: %08x", r);
            errors = errors + 1;
        end
        if (dut.box.sel_q !== 8'd0) begin
            $display("ERROR non-target writes changed selector: %0d", dut.box.sel_q);
            errors = errors + 1;
        end
        check_vector(V0, 32'h45484E32, "V0n");

        // ---- positive writes at address 1 --------------------------------
        do_write(14'd1, 32'hA1_EF4018);  // A1 normal reply
        do_write(14'd1, 32'hA2_000000);  // A2 bad reply
        do_write(14'd1, 32'hA3_0A1234);  // A3 start, n=0x0A, token=0x1234

        // Wait 15000 cycles after the A3 write.
        repeat (15000) @(posedge clk);

        // ---- selectors 1 2 3 4 5 8 0 -------------------------------------
        check_sel(8'd1, "status", 32'h1234_060B); // status
        check_sel(8'd2, "bitmap", 32'h0000_0200); // bitmap
        check_sel(8'd3, "obs9", 32'h00EF_4018); // obs9
        check_sel(8'd4, "obs10", 32'h0000_0000); // obs10
        check_sel(8'd5, "obs11", 32'h00EF_4018); // obs11
        check_sel(8'd8, "accept", 32'h0000_0001); // accept count

        // ---- completion must now substitute the selector-8 reply (=1) ----
        check_vector(V0, 32'h0000_0001, "V0r");
        check_vector(V1, 32'h0000_0001, "V1r");
        check_vector(V2, 32'h0000_0001, "V2r");

        // ---- selector 0 -> final magic -----------------------------------
        do_write(14'd1, 32'hA4_000000);
        r = dut.box.rdata;
        if (r !== 32'h45484E32) begin
            $display("ERROR selector 0 (magic): got=%08x", r);
            errors = errors + 1;
        end
        // final magic must flow into completion targets, others unchanged
        check_vector(V0, 32'h45484E32, "V0f");
        check_vector(V1, 32'h45484E32, "V1f");
        check_vector(V2, 32'h45484E32, "V2f");

        if (errors != 0)
            $fatal(1, "tb_bridge: %0d error(s) detected", errors);
        $display("tb_bridge: PASS");
        $finish;
    end

endmodule
