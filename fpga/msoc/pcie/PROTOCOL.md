# EHAND control experiment on MSOC

Use a single requester and aligned 32-bit MMIO on the little-endian host. The write payload is byte-swapped in msocctl before the store. For example, logical A4000000 is stored as 000000A4. Read results need no software byte swap. The board agent checks for an unbound 22c2:1100 at 0000:01:00.0 and memory space only. The session uses COMMAND=0002, with bus mastering disabled. Access BAR0 only. Do not run the original demo concurrently.

| Access | Function |
|---|---|
| read +0 | Selected response, initially 0x45484E32 |
| write +4 | Command, then flush via read +0 |

The upper byte of the command is the opcode. A1 sets the normal 24-bit reply and A2 the injected reply. A3 snapshots both settings and starts eleven SPI 0x9F transactions. Bits 23..16 select 0 (no injection), 9, 10 or 11. Bits 15..0 are a nonzero token. Invalid or busy starts do not change the accepted counter. Writes of A1/A2 during a run stage the next pair. A4 selects a response with the low byte. Return to selector 0 after each run so the next client can verify the signature without writing.

| Selector | Meaning |
|---|---|
| 0 | EHAND signature |
| 1 | Token in bits 31..16, pass/done/busy in 10/9/8, event count in 7..0 |
| 2 | Injected frame bitmap with bit 0 for frame 1 |
| 3, 4, 5 | Actual engine observations for frames 9, 10, 11 |
| 6, 7 | Normal and injected values latched at the last accepted start |
| 8 | Accepted starts modulo 2^32 |

The SPI host and EHAND engine share a 100 MHz clock. SCLK half-period is 12 cycles. The host samples the on-chip loopback and checks MISO output enable, event timing, count and data. The result registers capture the engine's observed events before scoreboard comparison. The PC independently checks the returned data.

This is a narrow adapter for a specific vendor demonstration. It recognizes the demo version constant in completion data, including reversed byte order. It depends on the fixed requester, address and payload layout. Never use this technique for arbitrary traffic, multiple requesters, DMA or bulk reads. A production endpoint should decode and own a dedicated CSR window. The test covers the FPGA-internal SPI path only. External target timing, electrical behavior and injection under target load require a separate test.
