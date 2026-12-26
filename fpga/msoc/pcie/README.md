# EHAND control over MSOC PCIe

Windows Python CLI → SSH → AI Pro Linux C controller → PCIe BAR0 → MSOC GW5AT-138B → EHAND SPI engine → observed events back to Windows.

**Hardware result on 2026-12-26** — [run 52](evidence/run52.jsonl), [run 53](evidence/run53.jsonl) and [run 6](evidence/run6.jsonl) passed 33 commands across three independent SRAM loads, 363 frames in total. All three negotiated **5 GT/s ×1**. The stock image returned at 5 GT/s ×4 after each session. Bus mastering remained off on the endpoint. All sessions finished with the endpoint unbound, enable 0 and COMMAND 0000.

| Case | Observed frame 9 | Frame 10 | Frame 11 | Bitmap |
|---|---|---|---|---|
| Baseline | EF4018 | EF4018 | EF4018 | 0000 |
| Injection at 10 | EF4018 | 000000 | EF4018 | 0200 |
| Next baseline | EF4018 | EF4018 | EF4018 | 0000 |
| Run 52, injection at 9 | 2BD493 | AABC42 | AABC42 | 0100 |
| Run 53, injection at 11 | A56557 | A56557 | 814823 | 0400 |

Each JSON line preserves the requested tuple [normal, injected, position, token] and actual controller response. The token and incrementing accepted count catch stale readback. See [register protocol and limitations](PROTOCOL.md). SPI is an FPGA-internal loopback. This test did not exercise an external target, DMA, throughput, UI or persistent installation.

### Replay and regression

Run from this directory. Offline checks use only Python 3.10+ and the standard library.

```sh
python -I check.py evidence/run6.jsonl
python -I check.py evidence/run52.jsonl
python -I check.py evidence/run53.jsonl
python -I test_check.py
for top in tb_mailbox tb_bridge; do
  iverilog -g2012 -s "$top" -o "/tmp/$top.vvp" ../rtl/ehand_engine.v ./*.v &&
  vvp "/tmp/$top.vvp" || exit 1
done
```

The hardware test used AArch64 GCC 11.4.0. Icarus 11.0 exercised the RTL including 415 mailbox checks and the bridge vectors. See [simulation output](evidence/simulation.txt). Simulation excludes the private PCIe IP.

### Implementation and remaining issue

Runs 52 and 53 used build 5. Run 6 used the same RTL with alternate placement (append `--alt-place` to the staging command). At 100 MHz both had zero reported setup and hold violations. [Build figures and hashes](evidence/builds.txt) cover both implementations. The vendor synthesis warnings include undriven UPAR inputs and optimized-away logic. The ×1 negotiation persists across both placements and a retrain. Its cause remains open. Do not infer ×4 functionality or bandwidth from either the original image or attempt 4. The test kept the original Flash contents and reloaded them via JTAG after each trial.

### Rebuild

Use a private copy of the OrangePi MSOC chapter 2.10.2 PCIe DMA demo, with src/top.v and src/serdes/serdes.csr. In Windows PowerShell, set $vendor to the demo root and $out to a fresh absolute directory. Use Gowin V1.9.12.04 and a valid local license. The script copies the vendor tree, removes unused LED and scope pins, connects the mailbox and ties the demo register write data to zero. Inspect the generated top, clock constraints, pin report and timing before use.

```powershell
py -I stage.py $vendor $out
Push-Location $out
gw_sh.exe build.tcl
programmer_cli.exe --svfcreate --svf_frequency 15 -r 2 --fsFile "$out/impl/pnr/ehand_pcie.fs" -d GW5AT-138B
Pop-Location
```

Use the output.svf reported by Programmer. Verify SRAM operation 2, JTAG ID 0011081B, expected status 00006020 with mask 0000602F and the file digest before transfer. Never use a Flash operation. Build inputs, licensed IP, credentials, bitstreams and loader binaries stay local.

### Temporary board session

Use the dedicated board with an idle, unbound 22c2:1100 at 0000:01:00.0, its own root port, working hotplug and a single free FT2232. This interrupts the existing endpoint. Under the SSH user's private /tmp/ehand-pcie directory, stage msocctl.c, session.sh, the reviewed SRAM file as image1.svf, and the [tested loader build](loader/README.md) as openFPGALoader. The session pins the original loader digest. A rebuild with a different hash needs separate review and a corresponding digest update. Keep the script, binaries and staging directory under trusted control.

```sh
cd /tmp/ehand-pcie
gcc -O2 -std=c11 -Wall -Wextra -Werror msocctl.c -o msocctl
sudo bash session.sh 1 "$REVIEWED_SVF_SHA256"
```

After READY, run on the PC with Paramiko installed. Supply a previously verified host key file. This lab CLI uses one interactive password for both SSH and sudo. Keep the first terminal open.

```powershell
py -I ehand_pc.py --host $board --user $login --known-hosts $trustedKeys --output fresh.jsonl
py -I check.py fresh.jsonl
```

From a second board terminal, run `touch /tmp/ehand-pcie/finish1` and wait for RESTORED in the original terminal. A five-minute timeout also triggers reload. Use a fresh numeric suffix for every session. Check link speed and width, COMMAND, driver binding and BARs. The exit trap cannot cover power loss or a crashed host.

### Bring-up history

- Attempt 4 returned ABCD0000 instead of the expected ABCD0001. The signature check stopped before any mailbox write. The bridge now handles both versions.
- Attempts 5 and 51 stopped on ×1 before enabling memory. For the functional test the session accepts ×1 or ×4 with the experimental image and requires ×4 on entry and restore. Run 52 initially timed out with zero accepted starts. Selecting zero with a byte-swapped store restored the signature. The corrected C client applies that conversion on all writes. The first successful packet was accepted as number 1.
- Run 53 included a one-time retrain on the isolated root port with endpoint memory disabled. The link remained ×1. See [retrain record](evidence/retrain53.txt). The session script does not request retraining.
- The session logs show JTAG, PCIe and restoration. The post logs show endpoint configuration and binary hashes just before restoration. The FTDI serial-number warning occurred during reload. The endpoint identity, both 64 KiB BARs, speed, width and idle state were checked afterwards.
