# FPGA Synthesis Notes — XC7Z020 (ZedBoard)

## Run configuration
- Part: `xc7z020clg484-1` (the ZedBoard's package; the round's prompt said
  `clg400-1`, which does not carry the board XDC's pin LOCs)
- Top: `fpga_top` (2×2 mesh build), `-mode out_of_context`, `-flatten_hierarchy rebuilt`
- Target frequency: 100 MHz (10 ns period)
- Vivado version: `vivado v2026.1 (64-bit)` (SW Build 6511674, 2026-06-16)
- Run date: 2026-12-07
- Synthesis script: `syn/fpga/synth.tcl`

## Result

**The run now COMPLETES (`rc=0`, commit `450d3fc`)**: the `fpga_mem` read register was moved out of
its async-reset block (keeping the valid bit reset), so Vivado infers the BRAM. Before that commit
the run FAILED with the error below - kept as the record of what the restructure fixed - and the
numbers after it are from the completed run on the committed RTL.

```
ERROR: [Synth 8-3391] Unable to infer a block/distributed RAM for 'mem_reg' because the
memory pattern used is not supported. Failed to dissolve the memory into bits because the
number of bits (131072) is too large. [.../rtl/mesh/fpga_mem.sv]
```

The stated reason (from `[Synth 8-4767]`):

```
WARNING: [Synth 8-4767] Trying to implement RAM 'mem_reg' in registers. Block RAM or DRAM
implementation is not possible; see log for reasons.
Reason is one or more of the following :
	1: RAM is sensitive to asynchronous reset signal. this RTL style is not supported.
```

`fpga_mem`'s registered read (`rdata_q <= mem[idx]`) sits in an `always_ff`
with an asynchronous reset and a read-data mux (`written[idx] ? mem[idx] : 0`).
Vivado cannot map that to BRAM, and `ram_style = "block"` turns the fallback
into a hard error.

## The restructure (now committed as `450d3fc`)

A behaviour-preserving restructure of the read path (it was first run as a scratch
experiment, then approved by the supervisor and committed):

```systemverilog
always_ff @(posedge clk) begin            // no async reset on the BRAM read register
  if (mem_wr && in_window) mem[idx] <= mem_wdata;
  if (mem_rd) rdata_q <= mem[idx];
end
always_ff @(posedge clk or negedge rst_n) begin
  if (!rst_n) begin written <= '0; rd_valid_q <= 1'b0; end
  else begin
    if (mem_wr && in_window) written[idx] <= 1'b1;
    if (mem_rd) rd_valid_q <= in_window && written[idx];
  end
end
assign mem_rdata = rd_valid_q ? rdata_q : '0;
```

With it, synthesis completes (`rc=0`) but the design is far outside the
budget and does not close timing:

| Resource | Used (the completed run) | Available | Utilization | WP §6.1 target | Status |
|---|---|---|---|---|---|
| Slice LUTs | 277,324 | 53,200 | 521 % | ≤ 20,000 | **FAIL** |
| Slice Registers | 344,774 | 106,400 | 324 % | (no target) | **FAIL** |
| Block RAM Tile | 30 | 140 | 21 % | ≤ 48 | PASS |
| DSPs | 0 | 220 | 0 % | 0 | PASS |

| Timing metric | Value | Status |
|---|---|---|
| WNS (setup) | **−111.769 ns** | **FAIL** |
| TNS (setup) | −1,550,304 ns (237,176 failing endpoints) | **FAIL** |
| WHS (hold) | (not reported as failing; WPWS 4.500 ≥ 3.750) | PASS |

i.e. the fabric itself is the cost, not the memories (the full per-module
breakdown is in the next section).

## Constraint-file findings (CRITICAL WARNINGs)

```
CRITICAL WARNING: [Designutils 20-1307] Command 'if' is not supported in the xdc
constraint file. [syn/fpga/zc702_board.xdc:51]
CRITICAL WARNING: [Common 17-55] 'set_property' expects at least one object.
[syn/fpga/zc702_board.xdc:88]
```

`zc702_board.xdc` uses an `if` around the optional `reset_sw` pin constraint,
which Vivado's XDC reader does not support, and the bank-35 IOSTANDARD line then
has no object (no port lives in bank 35). The design has no `reset_sw` port, so
the intent (skip it) is what happens, but the file should be fixed (drop the
`if`, constrain only the ports the design has).

## Hierarchical utilization (the diagnostic)

Summed over the four tile instances (Vivado attributes shared logic to the first
instance, so the per-instance rows are not comparable one by one; these are the
sums per module type, from `reports/utilization_hier_depth3.rpt`).

| Module | LUTs | Share of 277,324 | FFs | Share of 344,774 | BRAM |
|---|---|---|---|---|---|
| `dir_ctrl` | 85,043 | 30.7 % | 57,852 | 16.8 % | 0 |
| `intra_tile_mux` | 53,721 | 19.4 % | 104,490 | 30.3 % | 0 |
| `l1_mesi_ctrl` | 45,257 | 16.3 % | 13,555 | 3.9 % | 0 |
| `l2_ctrl` (owns `l2_bank`) | 38,663 | 13.9 % | 90,170 | 26.2 % | 0 |
| `router` | 35,786 | 12.9 % | 36,440 | 10.6 % | 0 |
| `l2_mem_adapter` | 12,365 | 4.5 % | 30,315 | 8.8 % | 0 |
| `nic` | 3,328 | 1.2 % | 6,512 | 1.9 % | 0 |
| `cpu_tile` glue | 1,852 | 0.7 % | 4,344 | 1.3 % | 0 |
| `fpga_mem` | 1,296 | 0.5 % | 1,028 | 0.3 % | 30 |
| `fpga_top` glue | 13 | 0.0 % | 68 | 0.0 % | 0 |
| **Total** | **277,324** | 100 % | **344,774** | 100 % | **30** |

Report facts worth knowing: **LUTRAMs = 0 and SRLs = 0** everywhere. No array
was mapped to distributed RAM and no FIFO to shift registers: every small array
is flops, and every FIFO is flop-based.

### The FIFO-state hypothesis, checked

The hypothesis was "intra_tile_mux FIFOs (36 flits × 512 bits × 3 sources ×
4 VCs = 221k bits per tile)". **The bit arithmetic is wrong**: a FIFO entry is a
64-bit FLIT, not a 512-bit line (`rtl/tile/intra_tile_mux.sv:94`:
`q_flit[NSRC][NUM_VCS][QDEPTH]`, `QDEPTH = 4 * LINE_PKT_LEN = 36`), so:

    3 sources × 4 VCs × 36 flits × 64 bits = 27,648 bits ≈ 27.6 kbit per tile

The report shows 104,490 FFs for the four muxes = 26,122 per tile, which
matches that storage almost exactly (some bits optimised away). So the
hypothesis's **conclusion** holds for the mux (its FFs are FIFO state; 30 % of
all FFs) but its **number** is 8× too large.

The other big FF consumer is `l2_ctrl`: 90,170 FFs (22.5 k per tile). The L2
bank is 8 sets × 4 ways × 512 bits = 16,384 bits per tile and it was **not**
inferred to BRAM (the `ram_style = "block"` hint cannot win: the bank's reset
loop clears `way_data`, i.e. the contents have an async reset, exactly the
reason `fpga_mem` failed before its restructure). The BRAM is 30 tiles, all of
it `fpga_mem` (28 RAMB36 + 4 RAMB18).

## Budget decision

**Not within budget, by an architectural margin.** The numbers:

| Resource | Used | Available | WP §6.1 target | Verdict |
|---|---|---|---|---|
| Slice LUTs | 277,324 | 53,200 | ≤ 20,000 | 5.2× the device, 13.9× the target |
| Slice Registers | 344,774 | 106,400 | (none) | 3.2× the device |
| Block RAM | 30 | 140 | ≤ 48 | PASS |
| DSPs | 0 | 220 | 0 | PASS |
| WNS | −111.769 ns | | ≥ 0 | FAIL (~8 MHz) |

What the breakdown says about the three paths:

- **A) Scope down** (~1–2 weeks): the mux alone is 54 k LUTs / 104 k FFs. Cutting
  its VCs 4→2 and its FIFO depth 36→8 would remove roughly three quarters of its
  FFs and much of its muxing, but `dir_ctrl` (85 k) + `l1` (45 k) + `l2_ctrl`
  (39 k) + `router` (36 k) = 205 k would still be 10× the target. Reaching 20 k
  needs a deliberate re-scope of the fabric itself, not a FIFO trim.
- **B) Bigger FPGA** (~2–3 days + a new board): capacity-wise even the
  XC7Z100 (277 k LUTs) is exactly at the current count with zero headroom, and
  a bigger device does **not** fix WNS −111.8 ns: the critical path is logic
  depth, not capacity. This path alone is not sufficient.
- **C) Simulation deliverable** (0): the 4×4 fabric is fully simulation-verified
  (31 suites); the FPGA image is a target that this RTL does not meet.

The diagnosis suggests **C now, A (a real re-scope) as a project** if an FPGA
build is required, and **B only together with A** for timing. This is the
supervisor's call; nothing was changed to pursue any of them.

## Path recommendation

Three paths, with honest effort estimates:

**Path C — Simulation deliverable (recommended default).**
The project is a complete, verified simulation model of a cache-coherent
fabric. 137/137 spec gate, 31 suites green, mutations 20/20, CI green.
The "FPGA implementation" claim in WP §6.1 is not achievable at this scope.
Effort: 0 RTL days. The report (§5-7 of docs/10_PROJECT_REPORT.md) and the
README already document the gap honestly.

**Path A — Re-architect for FPGA fit.**
Reduce FIFO depth 36→8, VC count 4→2, possibly bus width 512→128. Requires
re-baselining all 31 suites and re-proving the deadlock-freedom lemmas.
This is scope-down, not tuning. Effort: 4-6 weeks. Viable only if a working
board is a hard requirement.

**Path B — Bigger FPGA.**
The measured design is 277,324 LUTs. The XC7A200T (215k LUTs) is therefore
still too small; a device needs roughly 300k+ LUTs (e.g. a Kintex-7 XC7K325T,
or the XC7Z100 at 277k with zero headroom) just for the LUTs. And WNS is
−111.8 ns: timing does not close at 100 MHz on any device without
pipelining. Path B only works together with Path A (or with a relaxed clock
target of ~8 MHz, which is not a useful board). Effort: 2-3 days for a part
swap + a board, but it does not fix the timing problem.

**Recommendation**: Path C unless the project's deliverable explicitly
requires a working bitstream. The synthesis result answered "does it fit?"
— and the honest answer is "not at this scope."

## WP §6.1 errata (not edited in the WP; flagged for supervisor)

The white paper §6.1 states two claims that this synthesis round disproves:
  1. The package is given as `xc7z020clg400-1` — the ZedBoard's actual
     package is `xc7z020clg484-1`; the board XDC pin LOCs only exist on
     CLG484. The synthesis script uses `clg484-1`; the WP text should be
     corrected.
  2. The budget is stated as "LUT ≤ 20,000" — current implementation is
     277,324 LUTs (13.9×). The claim is not achievable without
     re-architecture (Path A).
The correction is a supervisor decision; this document flags it rather than
editing the WP.

## Deferred to board bring-up
- Bitstream generation: not attempted (synthesis does not complete on the
  committed RTL; timing does not close even in the scratch run)
- Actual board verification (LEDs, reset button, self-test FSM): needs the
  physical ZedBoard
- ILA/VIO debug: not enabled in this synthesis

## 4×4 synthesis
Not run in this pass. The 4×4 build has DMA_EN=1, instantiates `dma_tile` and
`dma_mesh_tile`, and uses 16 tiles, so it is strictly larger than the 2×2.

## References
- WP §6.1 (FPGA target): `white_papers/final/FINAL_whitepaper_v3.0.md`
- Constraint files: `syn/fpga/design.xdc`, `syn/fpga/zc702_board.xdc`
- CI workflow: `.github/workflows/ci.yml` (the Python gates and lint; Vivado is
  not CI-able without a license)
