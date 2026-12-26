module ehand_mailbox (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        wr,
    input  wire [31:0] wdata,
    output reg  [31:0] rdata
);

    localparam [31:0] MAGIC = 32'h45484E32;

    localparam [7:0] OP_NORMAL = 8'hA1;
    localparam [7:0] OP_BAD    = 8'hA2;
    localparam [7:0] OP_START  = 8'hA3;
    localparam [7:0] OP_SELECT = 8'hA4;

    localparam [7:0] SEL_CONST  = 8'd0;
    localparam [7:0] SEL_STATUS = 8'd1;
    localparam [7:0] SEL_BITMAP = 8'd2;
    localparam [7:0] SEL_OBS9   = 8'd3;
    localparam [7:0] SEL_OBS10  = 8'd4;
    localparam [7:0] SEL_OBS11  = 8'd5;
    localparam [7:0] SEL_REPLY  = 8'd6;
    localparam [7:0] SEL_BAD    = 8'd7;
    localparam [7:0] SEL_ACCEPT = 8'd8;

    // -------------------------------------------------------------------------
    // Work configuration (A1/A2), run configuration (copied on A3) and state.
    // -------------------------------------------------------------------------
    reg [23:0] cfg_reply_q;     // A1 normal reply   - work configuration
    reg [23:0] cfg_bad_q;       // A2 bad reply      - work configuration
    reg [23:0] run_reply_q;     // copied from cfg_reply_q on accepted A3
    reg [23:0] run_bad_q;       // copied from cfg_bad_q   on accepted A3
    reg [7:0]  run_n_q;         // injection position 0(->255)/9/10/11
    reg [15:0] token_q;         // token of the last accepted start
    reg [7:0]  sel_q;           // response selector
    reg        start_q;         // one-clk start request to ehand_command
    reg [31:0] pass_cnt_q;      // accumulated accepted packets
    reg [31:0] rdata_w;

    // -------------------------------------------------------------------------
    // Decode of the write word (32-bit aligned little-endian register).
    // -------------------------------------------------------------------------
    wire [7:0]  op      = wdata[31:24];
    wire [23:0] payload = wdata[23:0];
    wire [7:0]  n_in    = payload[23:16];

    wire n_ok     = (n_in == 8'd0)  || (n_in == 8'd9) ||
                    (n_in == 8'd10) || (n_in == 8'd11);
    wire token_ok = (payload[15:0] != 16'd0);

    // -------------------------------------------------------------------------
    // Packet runner (shared bench module).
    // -------------------------------------------------------------------------
    wire        cmd_busy;
    wire        cmd_done;
    wire        cmd_pass;
    wire [15:0] cmd_bitmap;
    wire [7:0]  cmd_count;
    wire [23:0] cmd_obs9;
    wire [23:0] cmd_obs10;
    wire [23:0] cmd_obs11;

    ehand_command u_cmd (
        .clk         (clk),
        .rst_n       (rst_n),
        .start       (start_q),
        .reply_data  (run_reply_q),
        .bad_data    (run_bad_q),
        .inject_at   (run_n_q),
        .busy        (cmd_busy),
        .done        (cmd_done),
        .pass        (cmd_pass),
        .bitmap      (cmd_bitmap),
        .count       (cmd_count),
        .obs9        (cmd_obs9),
        .obs10       (cmd_obs10),
        .obs11       (cmd_obs11)
    );

    // -------------------------------------------------------------------------
    // Command write handling and run configuration.
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cfg_reply_q <= 24'd0;
            cfg_bad_q   <= 24'd0;
            run_reply_q <= 24'd0;
            run_bad_q   <= 24'd0;
            run_n_q     <= 8'hFF;
            token_q     <= 16'd0;
            sel_q       <= SEL_CONST;
            start_q     <= 1'b0;
            pass_cnt_q  <= 8'd0;
        end else begin
            start_q <= 1'b0;

            if (wr) begin
                case (op)
                    OP_NORMAL: begin
                        cfg_reply_q <= payload;
                        sel_q       <= SEL_STATUS;
                    end
                    OP_BAD: begin
                        cfg_bad_q <= payload;
                        sel_q     <= SEL_STATUS;
                    end
                    OP_START: begin
                        sel_q <= SEL_STATUS;
                        if (!cmd_busy && !start_q && n_ok && token_ok) begin
                            run_reply_q <= cfg_reply_q;
                            run_bad_q   <= cfg_bad_q;
                            run_n_q     <= (n_in == 8'd0) ? 8'hFF : n_in;
                            token_q     <= payload[15:0];
                            pass_cnt_q  <= pass_cnt_q + 8'd1;
                            start_q     <= 1'b1;
                        end
                    end
                    OP_SELECT: begin
                        sel_q <= payload[7:0];
                    end
                    default: begin
                        sel_q <= SEL_STATUS;
                    end
                endcase
            end
        end
    end

    // -------------------------------------------------------------------------
    // Response word.  sel_q and the work/run registers change on the write
    // edge, rdata_w is loaded on the next edge (2 clocks from the write).
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rdata_w <= MAGIC;
        end else begin
            case (sel_q)
                SEL_STATUS: rdata_w <= {token_q, 5'b0, cmd_pass, cmd_done,
                                        cmd_busy, cmd_count};
                SEL_BITMAP: rdata_w <= {16'd0, cmd_bitmap};
                SEL_OBS9:   rdata_w <= {8'd0, cmd_obs9};
                SEL_OBS10:  rdata_w <= {8'd0, cmd_obs10};
                SEL_OBS11:  rdata_w <= {8'd0, cmd_obs11};
                SEL_REPLY:  rdata_w <= {8'd0, run_reply_q};
                SEL_BAD:    rdata_w <= {8'd0, run_bad_q};
                SEL_ACCEPT: rdata_w <= pass_cnt_q;
                default:    rdata_w <= MAGIC;
            endcase
        end
    end

    always @(*) begin
        rdata = rdata_w;
    end

endmodule
