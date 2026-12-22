// 20-byte packet transmitter: 19 payload bytes + 1 XOR byte, 8N1 LSB-first.
module packet_tx #(parameter integer BIT_CLKS = 2604)(
    input            clk,
    input            rst_n,
    input            start,
    input      [151:0] payload,   // byte 18 at [151:144] ... byte 0 at [7:0]
    output reg       uart_tx,
    output reg       busy
);

    reg [159:0] shreg;      // current byte at [159:152], sent LSB-first
    reg [4:0]   byte_idx, next_byte;
    reg [3:0]   bit_idx, next_bit;
    reg [15:0]  clk_cnt, next_clk_cnt;
    reg         busy_n, tx_n;
    reg [7:0]   chk;
    wire        clr;
    integer     i;

    assign clr = start && !busy;

    always @* begin
        chk = 8'h00;
        for (i = 0; i < 19; i = i + 1)
            chk = chk ^ payload[i*8 +: 8];
    end

    always @* begin
        busy_n       = busy;
        tx_n         = uart_tx;
        next_byte    = byte_idx;
        next_bit     = bit_idx;
        next_clk_cnt = clk_cnt;

        if (clr) begin
            busy_n       = 1'b1;
            tx_n         = 1'b0;            // start bit
            next_byte    = 5'd0;
            next_bit     = 4'd0;
            next_clk_cnt = 16'd0;
        end else if (busy) begin
            if (clk_cnt == BIT_CLKS - 1) begin
                next_clk_cnt = 16'd0;
                if (bit_idx == 4'd9) begin    // stop bit done
                    if (byte_idx == 5'd19) begin
                        busy_n = 1'b0;
                        tx_n   = 1'b1;
                    end else begin
                        next_byte = byte_idx + 5'd1;
                        next_bit  = 4'd0;
                        tx_n      = 1'b0;     // next start bit
                    end
                end else begin
                    next_bit = bit_idx + 4'd1;
                    tx_n     = (bit_idx == 4'd8) ? 1'b1
                             : shreg[152 + bit_idx];
                end
            end else begin
                next_clk_cnt = clk_cnt + 16'd1;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy     <= 1'b0;
            uart_tx  <= 1'b1;
            shreg    <= 160'd0;
            byte_idx <= 5'd0;
            bit_idx  <= 4'd0;
            clk_cnt  <= 16'd0;
        end else begin
            busy     <= busy_n;
            uart_tx  <= tx_n;
            byte_idx <= next_byte;
            bit_idx  <= next_bit;
            clk_cnt  <= next_clk_cnt;
            if (clr)
                shreg <= {payload, chk};
            else if (busy && clk_cnt == BIT_CLKS - 1 && bit_idx == 4'd9)
                shreg <= {shreg[151:0], 8'd0};
        end
    end

endmodule
