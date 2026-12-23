# EHand system architecture and two-board development

Design proposal · 2026-12-23 · [Vocabulary](../CONTEXT.md) · [Decisions](adr/)

**Consider all six layers when designing a test. Implement only what the test needs.** An Agent changing a timing engine needs an independent stimulus, an observable result and a way to repeat the experiment. A host script can supply that workflow before a full SDK or MCP service exists.

## Two uses of the hardware

In the product, one EHand Board plays the off-board world of an ordinary Target Board. V1 retains the peripherals in the [README](../README.md) and external Target Board flashing. In the development lab, a second EHand Board can exercise a candidate EHand build over real pins. This revisits the two-board idea from [ADR-0001](adr/0001-rescope-to-off-board-periphery.md) solely as an optional fixture. Neither a second board nor SPI support becomes a V1 product dependency. The proposed tests below describe acceptance criteria, not completed hardware validation.

## Six responsibilities

These are responsibilities, not six serial processing stages. Timing and capture proceed in parallel. Placement follows [ADR-0004](adr/0004-pl-timing-ps-semantics-pc-agent.md).

| Layer | Owner | Contract |
| --- | --- | --- |
| 1. Electrical interface | Front end and Wiring | Declare each Channel's pins, voltage range, direction, safe state, available transceivers and sensing path. Reject incompatible assignments before enabling drive. |
| 2. Real-time I/O | FPGA fabric (PL) | Execute preloaded responses and timing Injections, sample digital lines and timestamp edges on a shared local counter. Report observed levels separately from intended drive values. |
| 3. Configuration and behaviour | ARM/Linux (PS) | Validate the Virtual Periphery against Wiring, maintain Peripheral Model state, prepare PL actions and acknowledge the effective configuration revision. Keep deadline-sensitive actions in PL. |
| 4. Timeline and storage | PL, PS and PC | Preserve raw samples, edges, bytes, frames, transactions, Marks and Injection events with links back to their source windows. PS assembles the Timeline. PC archives selected windows. |
| 5. Checks | PS decoders and PC scripts | Flag protocol violations, count events and measure intervals. Host tests compare observations against explicit expectations. The Agent interprets failures. |
| 6. Agent access | PC | Start with structured JSON from the ehand CLI over the PS Ethernet service. Share the same operations with a future SDK and MCP wrapper. A Skill describes how to use them. |

[Software-defined Channels](adr/0002-wire-once-software-defined-channels.md) operate within physical capabilities. Digital capture provides logic-analyser data. Analogue measurement needs a suitable front end and ADC with declared bandwidth, range and sample rate. A voltage output for an NTC model does not imply ADC input capability.

## Configuration and observation

Keep versioned test inputs on the PC. Store the Wiring revision separately from model parameters and expected results so changing the candidate cannot silently change its acceptance test. Record board identities, build hashes, bitstream IDs, applied parameters, rule versions and any random seed. The PS holds active state. Only bounded timing parameters, triggers and response data need to reach PL.

An Injection targets a Peripheral Model. Specify its trigger, action, duration or repeat count and reset condition. Record requested, armed and actually fired events separately with a common ID. Reject unsupported timing or resource requests with a reason. Do not count an armed but unfired Injection as exercised.

After apply, EHand plays and observes continuously. A Mark labels a point on the Timeline. Read between Marks without restarting the engines. For each board record counter frequency, clock epoch and sequence numbers. After reset start a new epoch. For two boards use a common visible edge to align captures, measure drift over longer windows and report alignment uncertainty. Prefer measuring both edges on one board for latency checks.

Proposed storage policy:

- Stream PL samples into a bounded DDR ring. Size retention from usable bytes divided by measured bytes per second, including metadata. Pin pre-trigger and post-trigger windows for an Injection or Fact Flag before overwrite.
- Return a Summary with counts, Fact Flags, available time range and capture gaps. Expose window IDs for drill-down. Mark overflow, truncation and expired windows explicitly. A missing required interval makes a test inconclusive.
- Export a PC manifest containing the configuration and build IDs, JSON Lines for events and transactions, and binary samples with channel map, packing and timebase. Offer VCD for selected digital windows. Replay the same host checks offline.

Under [ADR-0003](adr/0003-report-facts-agent-judges.md), an expected bad CRC can produce a Fact Flag while the recovery test passes. EHand reports what occurred. The Agent decides what to change. Optional model-assisted triage can follow deterministic checks and must preserve links to the original Timeline.

## Developing EHand with two boards

The PC controls each board independently. A carries the candidate. B runs a pinned reference build. Connect compatible Channels once, verify voltage and grounding, and start with drivers disabled. On role changes release both sides before assigning a new driver. Use an independent programming and recovery path for each board. Keep one known-good build available. Peer-controlled reset or reflashing requires dedicated hardware and is optional.

### First lab experiment — SPI response and recovery

1. The host records both build IDs and a fixed test vector. Set B as master and A as slave. Agree on clock rate, mode, word width, bit order and chip-select framing. Use a separate chip-select interval for each byte.
2. Preload A to return 0x55 for each transfer except transfer 10, where a one-shot Injection returns 0x54. Arm on A and confirm the applied revision before B clocks any data. Place Marks on both boards and align on the first chip-select edge.
3. B sends twelve identical bytes. Capture chip select, clock, MOSI and MISO around transfers 9–11. Retain A's Injection event and B's received bytes. Place closing Marks.
4. The host expects exactly one firing at transfer 10, eleven normal replies and a return to 0x55 on transfer 11. Validate the captured bits against the fixed vector with a decoder independent of the candidate. Check timing against configured limits only when capture resolution permits.
5. If B still reads 0x55 at transfer 10, inspect A's firing event and sampled MISO before changing RTL. If the capture is incomplete, repeat with a narrower window. Repeat with Injection disabled to establish a baseline. Swap physical boards while keeping the candidate and reference roles tied to their respective builds.

Swapping boards helps isolate board-specific issues. Shared RTL can still hide a common mistake. Cross-check representative cases with an independent instrument or a real Target Board before claiming interoperability.

### What to build first

For the first automated iteration, use a host script to deploy one candidate, verify identities, apply a fixed vector, insert Marks, fetch a Summary and save the required window. The Agent can then change one component, rebuild and repeat against the same reference. Stop on lost board control, unsafe Wiring or a retry limit. Restore the known-good image if recovery is required.

Bring up each layer independently where useful. Test the host checks against saved captures, the PS validator against invalid assignments, and PL timing with a testbench. Add full export, broader Peripheral Models, MCP and optional model assistance as separate increments. A new front end needs its own electrical checks before it joins automated regression.
