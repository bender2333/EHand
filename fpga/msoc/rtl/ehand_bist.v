// -----------------------------------------------------------------------------
// ehand_bist
// EHAND (engine self-test role C), synthesizable Verilog-2001.
//
// Only clk and active-low rst_n enter this block.  Three active-high,
// reset-cleared indications and the engine's observed event stream leave it.
// A low-speed SPI mode-0 host and the loopback checker live inside this block.
// The only data path is the on-chip miso -> miso_sense loopback.
//
// Program:  cmd=9F, good reply=EF4018, bad reply=000000, inject at match 10.
// Traffic:  11 matched frames.  Frames 1..9 are good, frame 10 is the single
//           injected bad reply, frame 11 is the recovery good reply.
//
// Host timing at 25 MHz (all counts are clk cycles):
//   SCLK low/high half period : 12  (SCLK = 25 MHz / 24 = 1.041667 MHz)
//   CS setup to first SCLK rise: 12
//   CS hold after last SCLK fall: 12
//   CS high / inter-frame gap  : at least 12
// -----------------------------------------------------------------------------
module ehand_bist (
    input  wire clk,
    input  wire rst_n,
    output reg  done,
    output reg  pass,
    output reg  fail,
    output wire event_valid,
    output wire [7:0] event_index,
    output wire event_injected,
    output wire [23:0] event_observed
);

    // -------------------------------------------------------------------------
    // Fixed first-round configuration.
    // cfg_n is a match ordinal, written in decimal here: the tenth match.
    // -------------------------------------------------------------------------
    localparam [7:0]  CFG_CMD   = 8'h9F;
    localparam [23:0] CFG_REPLY = 24'hEF4018;
    localparam [23:0] CFG_BAD   = 24'h000000;
    localparam [7:0]  CFG_N     = 8'd10;
    localparam [7:0]  LAST_FRAME = 8'd11;

    // -------------------------------------------------------------------------
    // SPI host timing and watchdog.
    // -------------------------------------------------------------------------
    localparam integer HALF_CLKS    = 12;
    localparam integer CS_SETUP     = 12;
    localparam integer CS_HOLD      = 12;
    localparam integer GAP_CLKS     = 12;      // inter-frame CS high, >= 10
    localparam [31:0]  TIMEOUT_CLKS = 32'd32768;

    // -------------------------------------------------------------------------
    // Host-to-engine and loopback signals.
    // -------------------------------------------------------------------------
    reg         eng_enable;
    reg         eng_cfg_load;
    reg         eng_cs_n;
    reg         eng_sclk;
    reg         eng_mosi;
    wire        loop_miso;

    wire        eng_miso_oe;
    wire        eng_ready;
    wire [7:0]  eng_match_count;
    wire        eng_event_valid;
    wire [7:0]  eng_event_index;
    wire        eng_event_injected;
    wire [23:0] eng_event_observed;
    wire [23:0] eng_event_expected;
    wire [31:0] eng_event_tick;

    // These taps are taken before the scoreboard, never from the expected ID.
    assign event_valid    = eng_event_valid;
    assign event_index    = eng_event_index;
    assign event_injected = eng_event_injected;
    assign event_observed = eng_event_observed;

    // The sole external data connection is this on-chip loopback.  The host
    // receiver observes loop_miso at its own SCLK rising edges; miso_oe is
    // checked separately so a floating/undriven line can never count as data.
    ehand_engine u_engine (
        .clk            (clk),
        .rst_n          (rst_n),
        .enable         (eng_enable),
        .cfg_load       (eng_cfg_load),
        .cfg_cmd        (CFG_CMD),
        .cfg_reply      (CFG_REPLY),
        .cfg_bad        (CFG_BAD),
        .cfg_n          (CFG_N),
        .cs_n           (eng_cs_n),
        .sclk           (eng_sclk),
        .mosi           (eng_mosi),
        .miso_sense     (loop_miso),
        .miso           (loop_miso),
        .miso_oe        (eng_miso_oe),
        .ready          (eng_ready),
        .match_count    (eng_match_count),
        .event_valid    (eng_event_valid),
        .event_index    (eng_event_index),
        .event_injected (eng_event_injected),
        .event_observed (eng_event_observed),
        .event_expected (eng_event_expected),
        .event_tick     (eng_event_tick)
    );

    // -------------------------------------------------------------------------
    // Host FSM states.
    // -------------------------------------------------------------------------
    localparam [3:0] ST_INIT          = 4'd0;
    localparam [3:0] ST_CFG           = 4'd1;
    localparam [3:0] ST_WAIT_READY    = 4'd2;
    localparam [3:0] ST_START_FRAME   = 4'd3;
    localparam [3:0] ST_CS_SETUP      = 4'd4;
    localparam [3:0] ST_CMD_HIGH      = 4'd5;
    localparam [3:0] ST_CMD_LOW       = 4'd6;
    localparam [3:0] ST_RESP_GAP      = 4'd7;
    localparam [3:0] ST_RESP_HIGH     = 4'd8;
    localparam [3:0] ST_RESP_LOW      = 4'd9;
    localparam [3:0] ST_RESP_RELEASE  = 4'd10;
    localparam [3:0] ST_CS_HOLD       = 4'd11;
    localparam [3:0] ST_DONE          = 4'd12;
    localparam [3:0] ST_FAIL          = 4'd13;

    reg [3:0]  state;
    reg [7:0]  frame_no;
    reg [2:0]  bit_cnt;
    reg [4:0]  rep_cnt;
    reg [5:0]  wait_cnt;
    reg [23:0] host_rx;
    reg [23:0] host_exp_shift;
    reg [31:0] watchdog;
    reg [31:0] prev_tick;
    reg        evt_window_open;

    // Event capture handshake.  evt_clear is a one-clk pulse generated by the
    // host before every frame; only the monitor writes the captured fields.
    reg        evt_clear;
    reg        evt_seen;
    reg        evt_multi;
    reg        evt_early;
    reg [7:0]  evt_index;
    reg        evt_injected;
    reg [23:0] evt_observed;
    reg [23:0] evt_expected;
    reg [31:0] evt_tick;

    wire [23:0] frame_expected;
    wire        frame_injected;
    wire        tick_ok;
    wire        event_ok;

    assign frame_expected = (frame_no == CFG_N) ? CFG_BAD : CFG_REPLY;
    assign frame_injected = (frame_no == CFG_N);

    assign tick_ok = (evt_tick != 32'd0) &&
                     ((frame_no == 8'd1) ? 1'b1 : (evt_tick > prev_tick));

    // event_expected is the selected wire value for this ordinal (bad value on
    // the injected frame), event_observed is what the engine independently
    // captured from miso_sense, and tick must be a strictly increasing clk time.
    assign event_ok = (evt_seen      == 1'b1)             &&
                      (evt_multi     == 1'b0)             &&
                      (evt_early     == 1'b0)             &&
                      (evt_index     == frame_no)         &&
                      (evt_injected  == frame_injected)   &&
                      (evt_expected  == frame_expected)   &&
                      (evt_observed  == frame_expected)   &&
                      tick_ok                              &&
                      (eng_match_count == frame_no)       &&
                      (eng_ready       == 1'b1)           &&
                      (host_rx         == frame_expected);

    // -------------------------------------------------------------------------
    // Event monitor.  The host keeps the receiver open from the 24th reply
    // rising edge until the frame is evaluated.  This detects early, repeated
    // or missing event_valid pulses.
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            evt_seen     <= 1'b0;
            evt_multi    <= 1'b0;
            evt_early    <= 1'b0;
            evt_index    <= 8'd0;
            evt_injected <= 1'b0;
            evt_observed <= 24'd0;
            evt_expected <= 24'd0;
            evt_tick     <= 32'd0;
        end else begin
            if (evt_clear) begin
                evt_seen     <= 1'b0;
                evt_multi    <= 1'b0;
                evt_early    <= 1'b0;
                evt_index    <= 8'd0;
                evt_injected <= 1'b0;
                evt_observed <= 24'd0;
                evt_expected <= 24'd0;
                evt_tick     <= 32'd0;
            end

            if (eng_event_valid == 1'b1) begin
                if (evt_window_open != 1'b1)
                    evt_early <= 1'b1;

                if (evt_seen == 1'b1) begin
                    evt_multi <= 1'b1;
                end else begin
                    evt_seen     <= 1'b1;
                    evt_index    <= eng_event_index;
                    evt_injected <= eng_event_injected;
                    evt_observed <= eng_event_observed;
                    evt_expected <= eng_event_expected;
                    evt_tick     <= eng_event_tick;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Host / checker.  SCLK is generated only as a registered data output of
    // clk; there is no generated or gated clock in this design.
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= ST_INIT;
            eng_enable      <= 1'b0;
            eng_cfg_load    <= 1'b0;
            eng_cs_n        <= 1'b1;
            eng_sclk        <= 1'b0;
            eng_mosi        <= 1'b0;
            frame_no        <= 8'd1;
            bit_cnt         <= 3'd0;
            rep_cnt         <= 5'd0;
            wait_cnt        <= 6'd0;
            host_rx         <= 24'd0;
            host_exp_shift  <= 24'd0;
            watchdog        <= 32'd0;
            prev_tick       <= 32'd0;
            evt_window_open <= 1'b0;
            evt_clear       <= 1'b0;
            done            <= 1'b0;
            pass            <= 1'b0;
            fail            <= 1'b0;
        end else if (state == ST_DONE) begin
            // Terminal pass: sticky until rst_n.
            done         <= 1'b1;
            pass         <= 1'b1;
            fail         <= 1'b0;
            eng_cfg_load <= 1'b0;
            eng_cs_n     <= 1'b1;
            eng_sclk     <= 1'b0;
            eng_mosi     <= 1'b0;
            evt_clear    <= 1'b0;
        end else if (state == ST_FAIL) begin
            // Terminal fail: locked until rst_n, never upgraded to done/pass.
            done         <= 1'b0;
            pass         <= 1'b0;
            fail         <= 1'b1;
            eng_enable   <= 1'b0;
            eng_cfg_load <= 1'b0;
            eng_cs_n     <= 1'b1;
            eng_sclk     <= 1'b0;
            eng_mosi     <= 1'b0;
            evt_clear    <= 1'b0;
        end else if (watchdog >= (TIMEOUT_CLKS - 32'd1)) begin
            // One global watchdog also bounds waiting for ready/event_valid.
            // Timeout is a latched fail.
            state         <= ST_FAIL;
            fail          <= 1'b1;
            done          <= 1'b0;
            pass          <= 1'b0;
            eng_enable    <= 1'b0;
            eng_cfg_load  <= 1'b0;
            eng_cs_n      <= 1'b1;
            eng_sclk      <= 1'b0;
            eng_mosi      <= 1'b0;
            evt_clear     <= 1'b0;
        end else begin
            watchdog     <= watchdog + 32'd1;
            eng_cfg_load <= 1'b0;
            evt_clear    <= 1'b0;

            case (state)
                // -------------------------------------------------------------
                // Automatic reset-time configuration.  enable and cfg_load are
                // presented on the same edge; cfg_load lasts exactly one clk.
                // -------------------------------------------------------------
                ST_INIT: begin
                    eng_enable   <= 1'b1;
                    eng_cfg_load <= 1'b1;
                    eng_cs_n     <= 1'b1;
                    eng_sclk     <= 1'b0;
                    eng_mosi     <= 1'b0;
                    wait_cnt     <= 6'd0;
                    state        <= ST_CFG;
                end

                ST_CFG: begin
                    // eng_cfg_load is deasserted by the default above.
                    wait_cnt <= 6'd0;
                    state    <= ST_WAIT_READY;
                end

                ST_WAIT_READY: begin
                    if (eng_ready == 1'b1) begin
                        if ((eng_match_count == 8'd0) &&
                            (eng_miso_oe     == 1'b0) &&
                            (eng_event_valid == 1'b0)) begin
                            evt_clear       <= 1'b1;
                            evt_window_open <= 1'b0;
                            wait_cnt        <= 6'd0;
                            state           <= ST_START_FRAME;
                        end else begin
                            fail  <= 1'b1;
                            done  <= 1'b0;
                            pass  <= 1'b0;
                            state <= ST_FAIL;
                        end
                    end
                end

                // -------------------------------------------------------------
                // Start one frame.  CS falls here; MOSI bit 7 is stable before
                // the first rising edge (CS_SETUP clocks later).
                // -------------------------------------------------------------
                ST_START_FRAME: begin
                    evt_window_open <= 1'b0;
                    eng_cs_n        <= 1'b0;
                    eng_sclk        <= 1'b0;
                    eng_mosi        <= CFG_CMD[7];
                    bit_cnt         <= 3'd0;
                    rep_cnt         <= 5'd0;
                    wait_cnt        <= 6'd0;
                    host_rx         <= 24'd0;
                    host_exp_shift  <= frame_expected;
                    state           <= ST_CS_SETUP;
                end

                // CS setup interval; MISO must stay high impedance.
                ST_CS_SETUP: begin
                    if (eng_miso_oe == 1'b1) begin
                        fail  <= 1'b1;
                        done  <= 1'b0;
                        pass  <= 1'b0;
                        state <= ST_FAIL;
                    end else if (wait_cnt == (CS_SETUP - 1)) begin
                        wait_cnt <= 6'd0;
                        eng_sclk <= 1'b1;
                        state    <= ST_CMD_HIGH;
                    end else begin
                        wait_cnt <= wait_cnt + 6'd1;
                    end
                end

                // Rising half of a command bit.  The engine samples MOSI on
                // the synchronized rising edge; during all command bits OE=0.
                ST_CMD_HIGH: begin
                    if (eng_miso_oe == 1'b1) begin
                        fail  <= 1'b1;
                        done  <= 1'b0;
                        pass  <= 1'b0;
                        state <= ST_FAIL;
                    end else if (wait_cnt == (HALF_CLKS - 1)) begin
                        wait_cnt <= 6'd0;
                        eng_sclk <= 1'b0;
                        if (bit_cnt == 3'd7) begin
                            eng_mosi <= 1'b0;
                            state    <= ST_RESP_GAP;
                        end else begin
                            // Next command bit changes on this falling edge.
                            bit_cnt  <= bit_cnt + 3'd1;
                            eng_mosi <= CFG_CMD[6 - bit_cnt];
                            state    <= ST_CMD_LOW;
                        end
                    end else begin
                        wait_cnt <= wait_cnt + 6'd1;
                    end
                end

                // Low half of a command bit, still no MISO drive.
                ST_CMD_LOW: begin
                    if (eng_miso_oe == 1'b1) begin
                        fail  <= 1'b1;
                        done  <= 1'b0;
                        pass  <= 1'b0;
                        state <= ST_FAIL;
                    end else if (wait_cnt == (HALF_CLKS - 1)) begin
                        wait_cnt <= 6'd0;
                        eng_sclk <= 1'b1;
                        state    <= ST_CMD_HIGH;
                    end else begin
                        wait_cnt <= wait_cnt + 6'd1;
                    end
                end

                // The 8th falling edge of SCLK has occurred.  Give the engine
                // a full low half-cycle to present reply bit 23, then sample it
                // at the first reply rising edge.
                ST_RESP_GAP: begin
                    if (wait_cnt == (HALF_CLKS - 1)) begin
                        wait_cnt       <= 6'd0;
                        eng_sclk       <= 1'b1;
                        host_rx        <= {host_rx[22:0], loop_miso};
                        host_exp_shift <= {host_exp_shift[22:0], 1'b0};
                        if ((eng_miso_oe == 1'b1) &&
                            (loop_miso == host_exp_shift[23])) begin
                            state <= ST_RESP_HIGH;
                        end else begin
                            fail  <= 1'b1;
                            done  <= 1'b0;
                            pass  <= 1'b0;
                            state <= ST_FAIL;
                        end
                    end else begin
                        wait_cnt <= wait_cnt + 6'd1;
                    end
                end

                // Reply bit high half-cycle.  The host sampled on entry.
                ST_RESP_HIGH: begin
                    if (eng_miso_oe == 1'b1) begin
                        if (wait_cnt == (HALF_CLKS - 1)) begin
                            wait_cnt <= 6'd0;
                            eng_sclk <= 1'b0;
                            if (rep_cnt == 5'd23) begin
                                // Falling edge following the 24th reply bit.
                                state <= ST_RESP_RELEASE;
                            end else begin
                                rep_cnt <= rep_cnt + 5'd1;
                                state   <= ST_RESP_LOW;
                            end
                        end else begin
                            wait_cnt <= wait_cnt + 6'd1;
                        end
                    end else begin
                        fail  <= 1'b1;
                        done  <= 1'b0;
                        pass  <= 1'b0;
                        state <= ST_FAIL;
                    end
                end

                // Reply low half-cycle; next bit is sampled on the next rise.
                ST_RESP_LOW: begin
                    if (eng_miso_oe == 1'b1) begin
                        if (wait_cnt == (HALF_CLKS - 1)) begin
                            wait_cnt       <= 6'd0;
                            eng_sclk       <= 1'b1;
                            host_rx        <= {host_rx[22:0], loop_miso};
                            host_exp_shift <= {host_exp_shift[22:0], 1'b0};
                            if (loop_miso == host_exp_shift[23]) begin
                                if (rep_cnt == 5'd23)
                                    evt_window_open <= 1'b1;
                                state <= ST_RESP_HIGH;
                            end else begin
                                fail  <= 1'b1;
                                done  <= 1'b0;
                                pass  <= 1'b0;
                                state <= ST_FAIL;
                            end
                        end else begin
                            wait_cnt <= wait_cnt + 6'd1;
                        end
                    end else begin
                        fail  <= 1'b1;
                        done  <= 1'b0;
                        pass  <= 1'b0;
                        state <= ST_FAIL;
                    end
                end

                // One full low half-cycle after the final falling edge: OE
                // must be released, count must include this match, and the
                // host-received 24-bit word must equal the selected reply.
                ST_RESP_RELEASE: begin
                    if (wait_cnt == (CS_HOLD - 1)) begin
                        if ((eng_miso_oe   == 1'b0) &&
                            (eng_ready     == 1'b1) &&
                            (eng_match_count == frame_no) &&
                            (host_rx == frame_expected)) begin
                            wait_cnt <= 6'd0;
                            eng_cs_n <= 1'b1;
                            state    <= ST_CS_HOLD;
                        end else begin
                            fail  <= 1'b1;
                            done  <= 1'b0;
                            pass  <= 1'b0;
                            state <= ST_FAIL;
                        end
                    end else begin
                        wait_cnt <= wait_cnt + 6'd1;
                    end
                end

                // CS high hold and inter-frame gap.  Once both the gap and the
                // captured event are present, validate every event field.
                ST_CS_HOLD: begin
                    if (eng_miso_oe == 1'b1) begin
                        fail  <= 1'b1;
                        done  <= 1'b0;
                        pass  <= 1'b0;
                        state <= ST_FAIL;
                    end else if (wait_cnt < (GAP_CLKS - 1)) begin
                        wait_cnt <= wait_cnt + 6'd1;
                    end else if (evt_seen == 1'b1) begin
                        if (event_ok) begin
                            prev_tick <= evt_tick;
                            if (frame_no == LAST_FRAME) begin
                                done  <= 1'b1;
                                pass  <= 1'b1;
                                fail  <= 1'b0;
                                state <= ST_DONE;
                            end else begin
                                frame_no        <= frame_no + 8'd1;
                                evt_clear       <= 1'b1;
                                evt_window_open <= 1'b0;
                                wait_cnt        <= 6'd0;
                                state           <= ST_START_FRAME;
                            end
                        end else begin
                            fail  <= 1'b1;
                            done  <= 1'b0;
                            pass  <= 1'b0;
                            state <= ST_FAIL;
                        end
                    end
                end

                default: begin
                    fail  <= 1'b1;
                    done  <= 1'b0;
                    pass  <= 1'b0;
                    state <= ST_FAIL;
                end
            endcase
        end
    end

endmodule
