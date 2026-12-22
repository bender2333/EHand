module ehand_engine (
    input        clk,
    input        rst_n,
    input        enable,
    input        cfg_load,
    input  [7:0] cfg_cmd,
    input  [23:0] cfg_reply,
    input  [23:0] cfg_bad,
    input  [7:0] cfg_n,
    input        cs_n,
    input        sclk,
    input        mosi,
    input        miso_sense,
    output reg   miso,
    output reg   miso_oe,
    output reg   ready,
    output reg [7:0] match_count,
    output reg   event_valid,
    output reg [7:0] event_index,
    output reg   event_injected,
    output reg [23:0] event_observed,
    output reg [23:0] event_expected,
    output reg [31:0] event_tick
);

    /* Two-stage synchronizers for all board-side inputs. */
    reg cs_meta,   cs_sync;
    reg sclk_meta, sclk_sync;
    reg mosi_meta, mosi_sync;
    reg miso_meta, miso_sync;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cs_meta   <= 1'b1;
            cs_sync   <= 1'b1;
            sclk_meta <= 1'b0;
            sclk_sync <= 1'b0;
            mosi_meta <= 1'b0;
            mosi_sync <= 1'b0;
            miso_meta <= 1'b0;
            miso_sync <= 1'b0;
        end else begin
            cs_meta   <= cs_n;
            cs_sync   <= cs_meta;
            sclk_meta <= sclk;
            sclk_sync <= sclk_meta;
            mosi_meta <= mosi;
            mosi_sync <= mosi_meta;
            miso_meta <= miso_sense;
            miso_sync <= miso_meta;
        end
    end

    reg cs_prev;
    reg sclk_prev;

    wire cs_fall   = cs_prev   & ~cs_sync;
    wire sclk_rise = sclk_sync & ~sclk_prev;
    wire sclk_fall = ~sclk_sync & sclk_prev;

    /* Configuration is captured only by an accepted cfg_load. */
    reg [7:0]  cfg_cmd_r;
    reg [23:0] cfg_reply_r;
    reg [23:0] cfg_bad_r;
    reg [7:0]  cfg_n_r;

    localparam [2:0] ST_IDLE       = 3'd0;
    localparam [2:0] ST_CMD        = 3'd1;
    localparam [2:0] ST_WAIT_FALL  = 3'd2;
    localparam [2:0] ST_REPLY      = 3'd3;
    localparam [2:0] ST_WAIT_REL   = 3'd4;
    localparam [2:0] ST_DONE       = 3'd5;

    reg [2:0]  state;
    reg [7:0]  cmd_shift;
    reg [2:0]  cmd_bits;
    reg [23:0] reply_shift;
    reg [4:0]  reply_bits;
    reg [23:0] observed_shift;
    reg [7:0]  frame_index;
    reg        frame_injected;
    reg [23:0] frame_expected;

    reg [31:0] tick_counter;

    wire [7:0]  cmd_complete = {cmd_shift[6:0], mosi_sync};
    wire        cmd_matches  = (cmd_complete == cfg_cmd_r);
    wire        inject_hit   = cmd_matches &&
                               (cfg_n_r != 8'd0) &&
                               (match_count != 8'hff) &&
                               (match_count == (cfg_n_r - 8'd1));
    wire [23:0] reply_value  = inject_hit ? cfg_bad_r : cfg_reply_r;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cs_prev          <= 1'b1;
            sclk_prev        <= 1'b0;
            cfg_cmd_r        <= 8'd0;
            cfg_reply_r      <= 24'd0;
            cfg_bad_r        <= 24'd0;
            cfg_n_r          <= 8'd0;
            state            <= ST_IDLE;
            cmd_shift        <= 8'd0;
            cmd_bits         <= 3'd0;
            reply_shift      <= 24'd0;
            reply_bits       <= 5'd0;
            observed_shift   <= 24'd0;
            frame_index      <= 8'd0;
            frame_injected   <= 1'b0;
            frame_expected   <= 24'd0;
            tick_counter     <= 32'd0;
            ready            <= 1'b0;
            match_count      <= 8'd0;
            miso             <= 1'b0;
            miso_oe          <= 1'b0;
            event_valid      <= 1'b0;
            event_index      <= 8'd0;
            event_injected   <= 1'b0;
            event_observed   <= 24'd0;
            event_expected   <= 24'd0;
            event_tick       <= 32'd0;
        end else begin
            tick_counter <= tick_counter + 32'd1;
            cs_prev      <= cs_sync;
            sclk_prev    <= sclk_sync;
            event_valid  <= 1'b0;

            if (!enable) begin
                /* Disabling drops drive and invalidates the configuration.
                   The saturating match count is preserved until reload/reset. */
                ready       <= 1'b0;
                state       <= ST_IDLE;
                miso        <= 1'b0;
                miso_oe     <= 1'b0;
                cmd_shift   <= 8'd0;
                cmd_bits    <= 3'd0;
                reply_shift <= 24'd0;
                reply_bits  <= 5'd0;
            end else if (cs_sync) begin
                /* Deselected: release immediately and allow a new load only here. */
                state        <= ST_IDLE;
                miso         <= 1'b0;
                miso_oe      <= 1'b0;
                cmd_shift    <= 8'd0;
                cmd_bits     <= 3'd0;
                reply_shift  <= 24'd0;
                reply_bits   <= 5'd0;
                observed_shift <= 24'd0;

                /* Also qualify with the pin so a load presented immediately
                   after cs_n falls cannot slip through during sync latency. */
                if (cfg_load && cs_n) begin
                    cfg_cmd_r   <= cfg_cmd;
                    cfg_reply_r <= cfg_reply;
                    cfg_bad_r   <= cfg_bad;
                    cfg_n_r     <= cfg_n;
                    ready       <= 1'b1;
                    match_count <= 8'd0;
                end
            end else begin
                /* cs_sync is active-low.  cfg_load is deliberately ignored here. */
                case (state)
                    ST_IDLE: begin
                        miso_oe <= 1'b0;
                        if (cs_fall && ready) begin
                            state      <= ST_CMD;
                            cmd_shift  <= 8'd0;
                            cmd_bits   <= 3'd0;
                            reply_bits <= 5'd0;
                            observed_shift <= 24'd0;
                        end
                    end

                    ST_CMD: begin
                        if (sclk_rise) begin
                            if (cmd_bits == 3'd7) begin
                                cmd_shift <= cmd_complete;
                                if (cmd_matches) begin
                                    if (match_count != 8'hff)
                                        match_count <= match_count + 8'd1;

                                    frame_index <= (match_count == 8'hff) ?
                                                   8'hff :
                                                   (match_count + 8'd1);
                                    frame_injected <= inject_hit;
                                    frame_expected <= reply_value;
                                    reply_shift    <= reply_value;
                                    reply_bits     <= 5'd0;
                                    observed_shift <= 24'd0;
                                    state          <= ST_WAIT_FALL;
                                end else begin
                                    state <= ST_DONE;
                                end
                            end else begin
                                cmd_shift <= {cmd_shift[6:0], mosi_sync};
                                cmd_bits  <= cmd_bits + 3'd1;
                            end
                        end
                    end

                    ST_WAIT_FALL: begin
                        if (sclk_fall) begin
                            /* Eighth falling edge: drive reply bit 23. */
                            miso         <= reply_shift[23];
                            reply_shift  <= {reply_shift[22:0], 1'b0};
                            miso_oe      <= 1'b1;
                            state        <= ST_REPLY;
                        end
                    end

                    ST_REPLY: begin
                        if (sclk_fall) begin
                            /* Subsequent falling edges advance bits 22 through 0. */
                            miso        <= reply_shift[23];
                            reply_shift <= {reply_shift[22:0], 1'b0};
                            miso_oe     <= 1'b1;
                        end

                        if (sclk_rise) begin
                            /* Independent readback on each of the 24 reply edges. */
                            observed_shift <= {observed_shift[22:0], miso_sync};
                            if (reply_bits == 5'd23) begin
                                event_valid    <= 1'b1;
                                event_index    <= frame_index;
                                event_injected <= frame_injected;
                                event_expected <= frame_expected;
                                event_observed <= {observed_shift[22:0], miso_sync};
                                event_tick     <= tick_counter;
                                reply_bits     <= 5'd24;
                                state          <= ST_WAIT_REL;
                            end else begin
                                reply_bits <= reply_bits + 5'd1;
                            end
                        end
                    end

                    ST_WAIT_REL: begin
                        if (sclk_fall) begin
                            /* Falling edge following the 24th sampled bit. */
                            miso    <= 1'b0;
                            miso_oe <= 1'b0;
                            state   <= ST_DONE;
                        end
                    end

                    ST_DONE: begin
                        miso_oe <= 1'b0;
                    end

                    default: begin
                        state   <= ST_IDLE;
                        miso_oe <= 1'b0;
                    end
                endcase
            end
        end
    end

endmodule
