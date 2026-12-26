module ehand_command (
    input  wire clk,
    input  wire rst_n,
    input  wire start,
    input  wire [23:0] reply_data,
    input  wire [23:0] bad_data,
    input  wire [7:0]  inject_at,
    output reg  busy,
    output reg  done,
    output reg  pass,
    output reg  [15:0] bitmap,
    output reg  [7:0]  count,
    output reg  [23:0] obs9,
    output reg  [23:0] obs10,
    output reg  [23:0] obs11
);

    // Fixed number of clocks the engine and self-tester are held in reset at
    // the beginning of every accepted start.

    wire complete, passed, failed, valid, injected;
    wire [7:0] idx;
    wire [23:0] observed;
    reg [23:0] good_q, bad_q;
    reg [7:0] n_q;
    reg release_bist;
    ehand_config_bist u_bist (
        .clk(clk), .rst_n(release_bist),
        .CFG_REPLY(good_q), .CFG_BAD(bad_q), .CFG_N(n_q),
        .done(complete), .pass(passed), .fail(failed),
        .event_valid(valid), .event_index(idx),
        .event_injected(injected), .event_observed(observed)
    );

    // Hold the SPI pair in reset between starts. Snapshot the configuration
    // before deasserting reset. Only the engine's observed events feed results.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy <= 0; done <= 0; pass <= 0; bitmap <= 0; count <= 0;
            obs9 <= 0; obs10 <= 0; obs11 <= 0; release_bist <= 0;
            good_q <= 0; bad_q <= 0; n_q <= 0;
        end else if (start && !busy) begin
            busy <= 1; done <= 0; pass <= 0; bitmap <= 0; count <= 0;
            obs9 <= 0; obs10 <= 0; obs11 <= 0; release_bist <= 0;
            good_q <= reply_data; bad_q <= bad_data;
            n_q <= inject_at == 0 ? 8'hff : inject_at;
        end else if (busy) begin
            release_bist <= 1;
            if (valid) begin
                count <= count + 1'b1;
                if (injected && idx > 0 && idx <= 11)
                    bitmap[idx[3:0]-1'b1] <= 1'b1;
                case (idx)
                    9:  obs9  <= observed;
                    10: obs10 <= observed;
                    11: obs11 <= observed;
                    default: ;
                endcase
            end
            if (complete || failed) begin
                busy <= 0; done <= 1; pass <= passed && !failed;
                release_bist <= 0;
            end
        end
    end
endmodule
