`timescale 1ns/1ps
// -----------------------------------------------------------------------------
// tb_mailbox - self-checking BAR0 mailbox regression for ehand_mailbox.
//
// See README.md for the Icarus Verilog command.
// The bench drives only the BAR0 host port (wr, wdata) and reads only rdata.
// Every command write is followed by a 6-clock wait (5 idle edges + the edge
// that presents the next command) and then a read with selector 0..8.
// Status layout: {token[15:0], 5'b0, pass, done, busy, count[7:0]}.
// Bitmap: bit0 = frame 1 .. bit10 = frame 11, so injection at frame 10 = 0200.
// -----------------------------------------------------------------------------
module tb_mailbox;

    localparam real CLK_PERIOD = 10.0;          // 100 MHz
    localparam integer WR_WAIT = 5;             // idle edges after the write edge

    localparam [31:0] MAGIC = 32'h45484E32;
    localparam [7:0]  OP_NORMAL = 8'hA1;
    localparam [7:0]  OP_BAD    = 8'hA2;
    localparam [7:0]  OP_START  = 8'hA3;
    localparam [7:0]  OP_SELECT = 8'hA4;

    localparam [7:0]  SEL_CONST  = 8'd0;
    localparam [7:0]  SEL_STATUS = 8'd1;
    localparam [7:0]  SEL_BITMAP = 8'd2;
    localparam [7:0]  SEL_OBS9   = 8'd3;
    localparam [7:0]  SEL_OBS10  = 8'd4;
    localparam [7:0]  SEL_OBS11  = 8'd5;
    localparam [7:0]  SEL_REPLY  = 8'd6;
    localparam [7:0]  SEL_BAD    = 8'd7;
    localparam [7:0]  SEL_ACCEPT = 8'd8;

    // Status bits and their positions inside rdata.
    localparam integer B_COUNT = 0;
    localparam integer B_BUSY  = 8;
    localparam integer B_DONE  = 9;
    localparam integer B_PASS  = 10;

    localparam integer POLL_GAP   = 16;         // clocks between status polls
    localparam integer POLL_LIMIT = 2500;       // > 11 frames * ~750 clocks

    reg         clk = 1'b0;
    reg         rst_n = 1'b0;
    reg         wr = 1'b0;
    reg  [31:0] wdata = 32'd0;
    wire [31:0] rdata;
    wire [31:0] rd;

    always #(CLK_PERIOD/2.0) clk = ~clk;

    ehand_mailbox dut (
        .clk   (clk),
        .rst_n (rst_n),
        .wr    (wr),
        .wdata (wdata),
        .rdata (rdata)
    );

    // The single read port: a BAR0+0 flush read always returns the registered
    // response word, so rdata is sampled directly.
    assign rd = rdata;

    integer checks = 0;
    integer errors = 0;
    integer frames = 0;                         // accepted A3 packets launched

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------
    function automatic [31:0] cmd(input [7:0] op, input [23:0] payload);
        cmd = {op, payload};
    endfunction

    function automatic [31:0] sel_word(input [7:0] sel);
        sel_word = {OP_SELECT, 16'd0, sel};
    endfunction

    function automatic [31:0] st_word(
        input [15:0] token, input pass, input done, input busy, input [7:0] count
    );
        st_word = {token, 5'b0, pass, done, busy, count};
    endfunction

    task automatic check(input logic cond, input string what);
        begin
            checks = checks + 1;
            if (cond !== 1'b1) begin
                errors = errors + 1;
                $display("[FAIL] %s (t=%0t rdata=%08h)", what, $time, rd);
            end
        end
    endtask

    task automatic expect32(input string tag, input [31:0] actual, input [31:0] expected);
        begin
            checks = checks + 1;
            if (actual !== expected) begin
                errors = errors + 1;
                $display("[FAIL] %s got=%08h expected=%08h t=%0t", tag, actual, expected, $time);
            end
        end
    endtask

    // Write one command word on a rising edge and flush-read 6 clocks later.
    task automatic bus_wr(input [31:0] word);
        begin
            @(negedge clk);
            wr    = 1'b1;
            wdata = word;
            @(negedge clk);                     // rising edge N sampled the write
            wr    = 1'b0;
            wdata = 32'd0;
            repeat (WR_WAIT) @(negedge clk);    // rising edges N+1 .. N+5
            // The next command call presents its word before rising edge N+6
            // and samples rdata at negedge N+6: 6 clocks after the write edge.
            #0.5;                               // settle past any edge delta
        end
    endtask

    // Select and read one response word.
    task automatic rd_sel(input [7:0] sel, output [31:0] val);
        begin
            bus_wr(sel_word(sel));
            val = rd;
        end
    endtask

    task automatic expect_sel(input string tag, input [7:0] sel, input [31:0] expected);
        reg [31:0] v;
        begin
            rd_sel(sel, v);
            checks = checks + 1;
            if (v !== expected) begin
                errors = errors + 1;
                $display("[FAIL] %s sel=%0d got=%08h expected=%08h t=%0t", tag, sel, v, expected, $time);
            end
        end
    endtask

    // Poll status (selector 1) until done or the poll limit expires.
    // Returns the last status word; completes only once all expected fields
    // hold, so a failure report never races a still-running packet.
    task automatic wait_done(output [31:0] st, output integer polls);
        reg [31:0] s;
        integer guard;
        begin
            polls = 0;
            s = 32'd0;
            while ((polls < POLL_LIMIT) && (s[B_DONE] !== 1'b1)) begin
                repeat (POLL_GAP) @(negedge clk);
                rd_sel(SEL_STATUS, s);
                polls = polls + 1;
            end
            if (s[B_DONE] !== 1'b1) begin
                errors = errors + 1;
                $display("[FAIL] packet timed out after %0d polls status=%08h t=%0t", polls, s, $time);
                // Keep polling past a bounded window only to report the state.
                guard = 0;
                while ((s[B_BUSY] === 1'b1) && (guard < 2000)) begin
                    repeat (POLL_GAP) @(negedge clk);
                    rd_sel(SEL_STATUS, s);
                    guard = guard + 1;
                end
                $display("[FAIL] packet after timeout drain status=%08h", s);
            end
            st = s;
        end
    endtask

    // Expected selector-6/7 values: the work configuration latched by the
    // LAST accepted A3 (reset: 0).  A1/A2 writes alone never change them.
    function automatic [23:0] exp_latched(
        input integer run_started, input [23:0] lat_rep, input [23:0] lat_bad,
        input integer which
    );
        if (run_started == 0) exp_latched = 24'd0;
        else exp_latched = (which == 6) ? lat_rep : lat_bad;
    endfunction

    // Work configuration: explicitly write A1 and A2 before every start.
    task automatic set_cfg(input [23:0] rep, input [23:0] bad);
        begin
            bus_wr(cmd(OP_NORMAL, rep));
            bus_wr(cmd(OP_BAD, bad));
        end
    endtask

    // Expected per-frame value and bitmap for a run configuration.
    function automatic [23:0] exp_frame(input [23:0] rep, input [23:0] bad, input [7:0] n, input [7:0] k);
        exp_frame = (n[7:0] == k) ? bad : rep;
    endfunction

    function automatic [31:0] exp_bitmap(input [7:0] n);
        begin
            case (n)
                8'd9:   exp_bitmap = 32'h0000_0100;
                8'd10:  exp_bitmap = 32'h0000_0200;
                8'd11:  exp_bitmap = 32'h0000_0400;
                default: exp_bitmap = 32'h0000_0000;
            endcase
        end
    endfunction

    // Launch a valid A3 (injection 0/9/10/11, non-zero token) and verify the
    // full response through selectors 0..8.  n=0 means no injection.
    task automatic run_packet(
        input string tag,
        input [23:0] rep, input [23:0] bad, input [7:0] n, input [15:0] token,
        input integer exp_accept,
        input [23:0] lat_rep, input [23:0] lat_bad, input integer run_started
    );
        reg [31:0] st, v;
        integer polls;
        reg [31:0] ebitmap;
        begin
            if (exp_accept != 15) set_cfg(rep, bad); // run 15 uses settings staged while busy
            frames = frames + 1;
            bus_wr(cmd(OP_START, {n, token}));
            // Immediate status: token latched, busy, done/pass clear, count 0.
            expect32({tag, ": accept status busy"}, rd, st_word(token, 1'b0, 1'b0, 1'b1, 8'd0));
            expect_sel({tag, ": accepted increment"}, SEL_ACCEPT, exp_accept);

            wait_done(st, polls);
            expect32({tag, ": final status"}, st, st_word(token, 1'b1, 1'b1, 1'b0, 8'd11));
            check(polls > 0 && polls < POLL_LIMIT, {tag, ": completed by poll"});

            ebitmap = exp_bitmap(n);
            expect_sel({tag, ": selector 0 magic"}, SEL_CONST, MAGIC);
            expect_sel({tag, ": selector 1 status"}, SEL_STATUS, st_word(token, 1'b1, 1'b1, 1'b0, 8'd11));
            expect_sel({tag, ": selector 2 bitmap"}, SEL_BITMAP, ebitmap);
            expect_sel({tag, ": selector 3 obs9"}, SEL_OBS9, {8'd0, exp_frame(rep, bad, n, 8'd9)});
            expect_sel({tag, ": selector 4 obs10"}, SEL_OBS10, {8'd0, exp_frame(rep, bad, n, 8'd10)});
            expect_sel({tag, ": selector 5 obs11"}, SEL_OBS11, {8'd0, exp_frame(rep, bad, n, 8'd11)});
            expect_sel({tag, ": selector 6 reply"}, SEL_REPLY,
                       {8'd0, exp_latched(run_started, lat_rep, lat_bad, 6)});
            expect_sel({tag, ": selector 7 bad"}, SEL_BAD,
                       {8'd0, exp_latched(run_started, lat_rep, lat_bad, 7)});
            expect_sel({tag, ": selector 8 accepted"}, SEL_ACCEPT, exp_accept);
            expect_sel({tag, ": unknown selector 9 magic"}, 8'd9, MAGIC);
            if (errors == 0)
                $display("[PASS] %-30s n=%0d token=%04h bitmap=%08h count=%0d obs=%06h/%06h/%06h accept=%0d",
                         tag, n, token, ebitmap,
                         st[7:0],
                         exp_frame(rep, bad, n, 8'd9),
                         exp_frame(rep, bad, n, 8'd10),
                         exp_frame(rep, bad, n, 8'd11), exp_accept);
            else
                $display("[FAIL] %-30s n=%0d token=%04h errors=%0d", tag, n, token, errors);
        end
    endtask

    // Rejected A3: must not start, count, or disturb token/status.
    task automatic reject_start(input string tag, input [7:0] n, input [15:0] token);
        reg [31:0] before_st, after_st;
        reg [31:0] before_acc, after_acc;
        reg [31:0] before_bm, after_bm;
        begin
            rd_sel(SEL_STATUS, before_st);
            rd_sel(SEL_ACCEPT, before_acc);
            rd_sel(SEL_BITMAP, before_bm);
            bus_wr(cmd(OP_START, {n, token}));
            expect32({tag, ": reject status unchanged"}, rd, before_st);
            expect_sel({tag, ": reject accepted unchanged"}, SEL_ACCEPT, before_acc);
            expect_sel({tag, ": reject bitmap unchanged"}, SEL_BITMAP, before_bm);
            expect_sel({tag, ": reject status re-read"}, SEL_STATUS, before_st);
            rd_sel(SEL_ACCEPT, after_acc);
            rd_sel(SEL_STATUS, after_st);
            expect32({tag, ": reject no count change"}, after_acc, before_acc);
            check(after_st === before_st, {tag, ": reject token/status unchanged"});
            $display("[PASS] %-30s rejected n=%0d token=%04h", tag, n, token);
        end
    endtask

    // -------------------------------------------------------------------------
    // Main sequence
    // -------------------------------------------------------------------------
    reg [31:0] v, st, acc;
    integer i, polls;
    reg [23:0] rep [0:3];
    reg [23:0] bad [0:7];
    reg [15:0] tok [0:7];

    initial begin
        $display("EHAND mailbox regression start (100 MHz, %0d clocks per command)", WR_WAIT + 1);

        // ---------------- reset values ----------------
        rst_n = 1'b0;
        wr = 1'b0;
        wdata = 32'd0;
        repeat (4) @(negedge clk);
        expect32("reset default rdata=MAGIC", rd, MAGIC);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);
        expect32("default response after reset", rd, MAGIC);

        expect_sel("initial status", SEL_STATUS, 32'd0);
        expect_sel("initial bitmap", SEL_BITMAP, 32'd0);
        expect_sel("initial obs9", SEL_OBS9, 32'd0);
        expect_sel("initial obs10", SEL_OBS10, 32'd0);
        expect_sel("initial obs11", SEL_OBS11, 32'd0);
        expect_sel("initial reply", SEL_REPLY, 32'd0);
        expect_sel("initial bad", SEL_BAD, 32'd0);
        expect_sel("initial accepted", SEL_ACCEPT, 32'd0);
        expect_sel("selector 0 magic", SEL_CONST, MAGIC);
        expect_sel("selector 9 magic", 8'd9, MAGIC);
        expect_sel("selector 255 magic", 8'hFF, MAGIC);
        expect_sel("selector 01 vs 1", 8'd1, 32'd0);

        // ---------------- A1 / A2 work configuration, multiple values ------
        rep[0] = 24'hEF4018;  bad[0] = 24'hA5C33C;
        rep[1] = 24'h000000;  bad[1] = 24'hFFFFFF;
        rep[2] = 24'hFFFFFF;  bad[2] = 24'h000000;
        rep[3] = 24'h5AC3E1;  bad[3] = 24'hD1A2B4;
        bad[4] = 24'h800001;
        bad[5] = 24'h7FFFFE;
        bad[6] = 24'h123456;
        bad[7] = 24'hABCDEF;

        // A1 writes: selector returns to status (reads 0 before any start).
        // Selectors 6/7 only expose the last accepted A3's latched config, so
        // they stay 0 here: A1/A2 are work configuration only.
        for (i = 0; i < 4; i = i + 1) begin
            bus_wr(cmd(OP_NORMAL, rep[i]));
            expect32("A1 reply auto-selects status", rd, 32'd0);
            expect_sel("A1 keeps latched sel6 at 0", SEL_REPLY, 32'd0);
            expect_sel("A1 does not count", SEL_ACCEPT, 32'd0);
            expect_sel("A1 leaves status idle", SEL_STATUS, 32'd0);
        end
        // A2 writes.
        for (i = 0; i < 8; i = i + 1) begin
            bus_wr(cmd(OP_BAD, bad[i]));
            expect32("A2 bad auto-selects status", rd, 32'd0);
            expect_sel("A2 keeps latched sel7 at 0", SEL_BAD, 32'd0);
            expect_sel("A2 does not count", SEL_ACCEPT, 32'd0);
            expect_sel("A2 leaves status idle", SEL_STATUS, 32'd0);
        end
        // A1/A2 never touch the last run results: accepted still 0, all obs 0.
        expect_sel("config writes leave sel6", SEL_REPLY, 32'd0);
        expect_sel("config writes leave sel7", SEL_BAD, 32'd0);
        expect_sel("config writes leave bitmap", SEL_BITMAP, 32'd0);
        expect_sel("config writes leave obs9", SEL_OBS9, 32'd0);

        // ---------------- injection position 0: no Injection ----------------
        // No accepted A3 since reset: selectors 6/7 still show 0.
        run_packet("inject0 no-injection", rep[0], bad[0], 8'd0, 16'h00A0, 1,
                   rep[0], bad[0], 1);

        // ---------------- injection 10: bitmap 0200 --------------------------
        run_packet("inject10 canonical", 24'hEF4018, 24'hA5C33C, 8'd10, 16'hBEEF, 2,
                   24'hEF4018, 24'hA5C33C, 1);
        run_packet("inject10 token0001", 24'h123456, 24'hABCDEF, 8'd10, 16'h0001, 3,
                   24'h123456, 24'hABCDEF, 1);
        run_packet("inject10 tokenFFFF", 24'h000000, 24'hFFFFFF, 8'd10, 16'hFFFF, 4,
                   24'h000000, 24'hFFFFFF, 1);

        // ---------------- injection 9 --------------------------------------
        run_packet("inject9 canonical", rep[0], bad[0], 8'd9, 16'h1111, 5,
                   rep[0], bad[0], 1);
        run_packet("inject9 zero-reply bad-max", rep[1], bad[1], 8'd9, 16'h8000, 6,
                   rep[1], bad[1], 1);

        // ---------------- injection 11 -------------------------------------
        run_packet("inject11 canonical", rep[2], bad[2], 8'd11, 16'h2222, 7,
                   rep[2], bad[2], 1);
        run_packet("inject11 max-reply bad-zero", rep[1], bad[1], 8'd11, 16'h7FFF, 8,
                   rep[1], bad[1], 1);
        run_packet("inject11 alt values", 24'h0F0F0F, 24'hF0F0F0, 8'd11, 16'hCAFE, 9,
                   24'h0F0F0F, 24'hF0F0F0, 1);

        // ---------------- one packet per injection point, fresh config ------
        run_packet("fresh cfg inject9", rep[3], bad[3], 8'd9, 16'h5A5A, 10,
                   rep[3], bad[3], 1);
        run_packet("fresh cfg inject10", rep[3], bad[3], 8'd10, 16'hA5A5, 11,
                   rep[3], bad[3], 1);
        run_packet("fresh cfg inject11", rep[3], bad[3], 8'd11, 16'h09F0, 12,
                   rep[3], bad[3], 1);
        run_packet("fresh cfg inject0", rep[3], bad[3], 8'd0, 16'h0F09, 13,
                   rep[3], bad[3], 1);

        // ---------------- illegal start position / zero token ---------------
        // Prime a completed packet: token CAFE, no injection.
        reject_start("reject n=1", 8'd1, 16'h1111);
        reject_start("reject n=8", 8'd8, 16'h2222);
        reject_start("reject n=12", 8'd12, 16'h3333);
        reject_start("reject n=255", 8'd255, 16'h4444);
        reject_start("reject n=0 token=0000", 8'd0, 16'h0000);
        reject_start("reject n=9 token=0000", 8'd9, 16'h0000);
        reject_start("reject n=10 token=0000", 8'd10, 16'h0000);
        reject_start("reject n=11 token=0000", 8'd11, 16'h0000);
        // An illegal A3 leaves the previous results intact: token 0F09.
        expect_sel("after rejects status", SEL_STATUS, st_word(16'h0F09, 1'b1, 1'b1, 1'b0, 8'd11));
        expect_sel("after rejects accepted", SEL_ACCEPT, 32'd13);
        expect_sel("after rejects bitmap", SEL_BITMAP, 32'd0);
        expect_sel("after rejects obs9", SEL_OBS9, {8'd0, rep[3]});
        expect_sel("after rejects reply", SEL_REPLY, {8'd0, rep[3]});
        expect_sel("after rejects bad", SEL_BAD, {8'd0, bad[3]});

        // ---------------- busy: A3 ignored, A1/A2/A4 still live ------------
        // Start a run at injection 10 with rep[0]/bad[0] and token 0x1234.
        bus_wr(cmd(OP_NORMAL, rep[0]));
        bus_wr(cmd(OP_BAD, bad[0]));
        frames = frames + 1;
        bus_wr(cmd(OP_START, {8'd10, 16'h1234}));
        expect32("busy run accept status", rd, st_word(16'h1234, 1'b0, 1'b0, 1'b1, 8'd0));
        expect_sel("busy run accepted=14", SEL_ACCEPT, 32'd14);

        // Let the packet run, then hit it with starts while busy.
        repeat (120) @(negedge clk);
        reject_start("busy A3 n9", 8'd9, 16'h9999);
        reject_start("busy A3 n0", 8'd0, 16'hAAAA);
        reject_start("busy A3 zero token", 8'd10, 16'h0000);

        // A1/A2 during the run modify only the work configuration.
        bus_wr(cmd(OP_NORMAL, 24'hDEADB0));
        bus_wr(cmd(OP_BAD, 24'hAD00D0));
        expect_sel("A1 during run readback", SEL_REPLY, 32'h00EF4018);
        expect_sel("A2 during run readback", SEL_BAD, 32'h00A5C33C);
        reject_start("busy A3 after A1/A2", 8'd11, 16'h5555);

        wait_done(st, polls);
        // Run configuration was copied at the accepted A3: old rep[0]/bad[0].
        expect32("busy run final status", st, st_word(16'h1234, 1'b1, 1'b1, 1'b0, 8'd11));
        expect_sel("busy run accepted still 14", SEL_ACCEPT, 32'd14);
        expect_sel("busy run bitmap 0200", SEL_BITMAP, 32'h0000_0200);
        expect_sel("busy run obs9 old rep", SEL_OBS9, {8'd0, rep[0]});
        expect_sel("busy run obs10 old bad", SEL_OBS10, {8'd0, bad[0]});
        expect_sel("busy run obs11 old rep", SEL_OBS11, {8'd0, rep[0]});
        expect_sel("busy run holds latched reply", SEL_REPLY, 32'h00EF4018);
        expect_sel("busy run holds latched bad", SEL_BAD, 32'h00A5C33C);

        // ---------------- next packet picks up the new work configuration --
        run_packet("after busy new cfg inject9", 24'hDEADB0, 24'hAD00D0, 8'd9, 16'h4321, 15,
                   24'hDEADB0, 24'hAD00D0, 1);
        run_packet("after busy new cfg inject0", 24'hDEADB0, 24'hAD00D0, 8'd0, 16'h8765, 16,
                   24'hDEADB0, 24'hAD00D0, 1);

        // ---------------- back-to-back A3 while the first is still starting -
        // A1 then A3 one cycle apart: the A3 must snapshot the new work reply.
        @(negedge clk);
        wr = 1'b1; wdata = cmd(OP_NORMAL, 24'h5AC3E1);
        @(negedge clk);
        wdata = cmd(OP_START, {8'd10, 16'h0102});
        @(negedge clk);
        wr = 1'b0; wdata = 32'd0;
        repeat (WR_WAIT) @(negedge clk);
        #0.5;
        expect32("A1->A3 back-to-back busy", rd, st_word(16'h0102, 1'b0, 1'b0, 1'b1, 8'd0));
        frames = frames + 1;
        wait_done(st, polls);
        expect32("A1->A3 back-to-back final", st, st_word(16'h0102, 1'b1, 1'b1, 1'b0, 8'd11));
        expect_sel("A1->A3 accepted 17", SEL_ACCEPT, 32'd17);
        expect_sel("A1->A3 bitmap 0200", SEL_BITMAP, 32'h0000_0200);
        expect_sel("A1->A3 obs9 new reply", SEL_OBS9, 32'h005AC3E1);
        expect_sel("A1->A3 obs10 old bad", SEL_OBS10, 32'h00AD00D0);
        expect_sel("A1->A3 obs11 new reply", SEL_OBS11, 32'h005AC3E1);
        expect_sel("A1->A3 sel6 new reply", SEL_REPLY, 32'h005AC3E1);
        expect_sel("A1->A3 sel7 old bad", SEL_BAD, 32'h00AD00D0);

        // A3 then A3 one cycle apart: second is ignored (first one still owns
        // the start pulse), only the first token/position is accepted.
        @(negedge clk);
        wr = 1'b1; wdata = cmd(OP_START, {8'd9, 16'h1111});
        @(negedge clk);
        wdata = cmd(OP_START, {8'd11, 16'h2222});
        @(negedge clk);
        wr = 1'b0; wdata = 32'd0;
        repeat (WR_WAIT) @(negedge clk);
        #0.5;
        expect32("A3/A3 first token busy", rd, st_word(16'h1111, 1'b0, 1'b0, 1'b1, 8'd0));
        frames = frames + 1;
        wait_done(st, polls);
        expect32("A3/A3 final uses first token", st, st_word(16'h1111, 1'b1, 1'b1, 1'b0, 8'd11));
        expect_sel("A3/A3 accepted 18", SEL_ACCEPT, 32'd18);
        expect_sel("A3/A3 bitmap uses frame9", SEL_BITMAP, 32'h0000_0100);
        expect_sel("A3/A3 obs9 uses bad", SEL_OBS9, 32'h00AD00D0);
        expect_sel("A3/A3 obs11 uses reply", SEL_OBS11, 32'h005AC3E1);

        // ---------------- illegal write opcodes / frames --------------------
        // Unknown opcode returns status only and never changes config/results.
        bus_wr(32'h55FFFFFF);
        expect32("unknown opcode selects status", rd, st_word(16'h1111, 1'b1, 1'b1, 1'b0, 8'd11));
        expect_sel("unknown opcode keeps reply", SEL_REPLY, 32'h005AC3E1);
        expect_sel("unknown opcode keeps bad", SEL_BAD, 32'h00AD00D0);
        expect_sel("unknown opcode keeps accepted", SEL_ACCEPT, 32'd18);
        // A4 with a non-zero payload upper bits: low 8 bits select.
        expect_sel("selector with high garbage", 8'hFF, MAGIC);
        bus_wr(cmd(OP_SELECT, 24'hABCD01));
        expect32("A4 low byte selects status", rd, st_word(16'h1111, 1'b1, 1'b1, 1'b0, 8'd11));

        // 0x9F is the SPI command, not a mailbox opcode: status selected only.
        bus_wr(cmd(8'h9F, 24'h000000));
        expect32("0x9F treated as unknown op", rd, st_word(16'h1111, 1'b1, 1'b1, 1'b0, 8'd11));
        expect_sel("0x9F keeps reply", SEL_REPLY, 32'h005AC3E1);

        // ---------------- reset in flight clears everything ------------------
        bus_wr(cmd(OP_START, {8'd10, 16'h2222}));
        frames = frames + 1;
        repeat (200) @(negedge clk);
        rst_n = 1'b0;
        @(negedge clk);
        expect32("mid-run reset returns MAGIC", rd, MAGIC);
        wr = 1'b0;
        repeat (3) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);
        expect32("post-reset default MAGIC", rd, MAGIC);
        expect_sel("reset clears accepted", SEL_ACCEPT, 32'd0);
        expect_sel("reset clears reply", SEL_REPLY, 32'd0);
        expect_sel("reset clears bad", SEL_BAD, 32'd0);
        expect_sel("reset clears status", SEL_STATUS, 32'd0);
        expect_sel("reset clears bitmap", SEL_BITMAP, 32'd0);
        expect_sel("reset clears obs9", SEL_OBS9, 32'd0);
        expect_sel("reset clears obs10", SEL_OBS10, 32'd0);
        expect_sel("reset clears obs11", SEL_OBS11, 32'd0);
        expect_sel("reset re-arms sel6 initial 0", SEL_REPLY, 32'd0);
        expect_sel("reset re-arms sel7 initial 0", SEL_BAD, 32'd0);

        // Fresh packet after reset still works.
        bus_wr(cmd(OP_NORMAL, 24'hEF4018));
        bus_wr(cmd(OP_BAD, 24'h000000));
        // Reset cleared the accepted count: the first accepted A3 is 1 again.
        run_packet("post-reset canonical", 24'hEF4018, 24'h000000, 8'd10, 16'hBEEF, 1,
                   24'hEF4018, 24'h000000, 1);

        $display("SUMMARY checks=%0d errors=%0d frames=%0d", checks, errors, frames);
        if (errors == 0) begin
            $display("PASS: tb_mailbox regression");
            $finish;
        end else begin
            $display("FAIL: %0d errors", errors);
            $fatal(1);
        end
    end

endmodule
