module msoc_top #(parameter integer BIT_CLKS = 2604, GAP_CLKS = 25000000)(
    input  clk,
    input  key_n,
    output uart_tx,
    output reg led_done_n,
    output reg led_pass_n,
    output reg led_fail_n
);
    localparam integer TIMEOUT_CLKS = 60000; // ~2.4ms @ 25MHz, > ~8726clk run

    // ------------- reset: power-on + key-low, synchronised release -------------
    reg [1:0] por_cnt  = 2'b00;
    reg [3:0] key_sync = 4'b0000;
    wire rst_n = por_cnt[1] & key_sync[3];
    always @(posedge clk) begin
        if (!por_cnt[1]) por_cnt <= por_cnt + 2'd1;
        key_sync <= {key_sync[2:0], key_n};
    end

    // ------------- BIST: held in reset between rounds, released for a run ------
    localparam [1:0] S_RUN = 2'd0, S_BUILD = 2'd1, S_WAIT = 2'd2, S_GAP = 2'd3;
    reg [1:0]  state;
    reg [31:0] gap_cnt;
    reg [7:0]  seq;
    reg        tx_start;
    reg [151:0] payload;
    reg        bist_rst_n = 1'b0;

    wire b_done, b_pass, b_fail, ev_valid, ev_injected;
    wire [7:0]  ev_index;
    wire [23:0] ev_observed;
    ehand_bist u_bist (
        .clk(clk), .rst_n(bist_rst_n),
        .done(b_done), .pass(b_pass), .fail(b_fail),
        .event_valid(ev_valid), .event_index(ev_index),
        .event_injected(ev_injected), .event_observed(ev_observed)
    );

    // ------------- per-round capture: events, bitmap, observed, clocks ---------
    reg [23:0] obs9, obs10, obs11;
    reg [15:0] bitmap;
    reg [7:0]  ev_count;
    reg [31:0] clk_cnt;
    reg        timeout;

    wire run = (state == S_RUN) & bist_rst_n;
    wire tx_idle = !tx_start && !tx_busy;
    wire round_end = (state == S_GAP) & (gap_cnt >= GAP_CLKS - 1) & tx_idle;

    // 每轮独立清空：bist 复位时（新一轮开始）以及一轮结束后再清一次
    wire clear_round = (!rst_n) ? 1'b0 : (run ? 1'b0 : (round_end | ~bist_rst_n));
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            obs9 <= 24'd0; obs10 <= 24'd0; obs11 <= 24'd0;
            bitmap <= 16'd0; ev_count <= 8'd0;
        end else if (run) begin
            if (ev_valid) begin
                ev_count <= ev_count + 8'd1;
                if (ev_injected) bitmap <= bitmap | (16'd1 << (ev_index - 8'd1));
                case (ev_index)
                    8'd9:   obs9  <= ev_observed;
                    8'd10:  obs10 <= ev_observed;
                    8'd11:  obs11 <= ev_observed;
                    default: ;
                endcase
            end
        end else if (clear_round) begin
            obs9 <= 24'd0; obs10 <= 24'd0; obs11 <= 24'd0;
            bitmap <= 16'd0; ev_count <= 8'd0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) clk_cnt <= 32'd0;
        else if (!run) clk_cnt <= 32'd0;
        else clk_cnt <= clk_cnt + 32'd1;
    end

    // ------------- frame TX -------------
    wire tx_busy;
    packet_tx #(.BIT_CLKS(BIT_CLKS)) u_tx (
        .clk(clk), .rst_n(rst_n), .start(tx_start),
        .payload(payload), .uart_tx(uart_tx), .busy(tx_busy)
    );

    reg frame_done, frame_pass, frame_fail;
    wire [7:0] flags = {5'b0, frame_fail, frame_pass, frame_done};
    wire done_now = b_done | timeout;
    wire fail_now = b_fail | timeout;          // b_fail 单独拉起即视为 fail
    wire pass_now = b_done & b_pass & ~fail_now;
    wire end_now  = done_now | b_fail;         // b_fail 立即作为结束条件

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_RUN; gap_cnt <= 32'd0; seq <= 8'd0;
            tx_start <= 1'b0; payload <= 152'd0; timeout <= 1'b0;
            bist_rst_n <= 1'b0;
            frame_done <= 1'b0; frame_pass <= 1'b0; frame_fail <= 1'b0;
            led_done_n <= 1'b1; led_pass_n <= 1'b1; led_fail_n <= 1'b1;
        end else begin
            tx_start <= 1'b0;
            case (state)
            S_RUN: begin
                bist_rst_n <= 1'b1;
                if (!timeout && clk_cnt >= TIMEOUT_CLKS) timeout <= 1'b1;
                if (end_now) begin
                    timeout <= 1'b0;
                    frame_done <= b_done;
                    frame_pass <= pass_now;
                    frame_fail <= fail_now;
                    led_done_n <= ~b_done;
                    led_pass_n <= ~pass_now;
                    led_fail_n <= ~fail_now;
                    state <= S_BUILD;
                end
            end
            S_BUILD: begin
                // 19 字节：magic(3) seq flags count bitmap(2) obs(9) clk(2)，校验由 packet_tx 追加
                payload <= {8'h45, 8'h48, 8'h01, seq, flags, ev_count, bitmap,
                            obs9, obs10, obs11, clk_cnt[15:0]};
                state <= S_WAIT;
            end
            S_WAIT: begin
                if (tx_idle) begin
                    tx_start <= 1'b1;
                    state <= S_GAP;
                    gap_cnt <= 32'd0;
                end
            end
            S_GAP: begin
                if (tx_idle) begin
                    if (gap_cnt >= GAP_CLKS - 1) begin
                        seq <= seq + 8'd1;
                        bist_rst_n <= 1'b0;
                        state <= S_RUN;
                    end else gap_cnt <= gap_cnt + 32'd1;
                end
            end
            endcase
        end
    end
endmodule
