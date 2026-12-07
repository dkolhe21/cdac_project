# FPGA Synthesis Notes — XC7Z020 (ZedBoard)

## Run configuration
- Part: `xc7z020clg484-1` (the ZedBoard's package; the round's prompt said
  `clg400-1`, which does not carry the board XDC's pin LOCs)
- Top: `fpga_top` (2×2 mesh build), `-mode out_of_context`, `-flatten_hierarchy rebuilt`
- Target frequency: 100 MHz (10 ns period)
- Vivado version: `vivado v2026.1 (64-bit)` (SW Build 6511674, 2026-06-16)
- Run date: 2026-12-07
- Synthesis script: `syn/fpga/synth.tcl`

## Result: synthesis FAILS on the committed RTL

```
ERROR: [Synth 8-3391] Unable to infer a block/distributed RAM for 'mem_reg' because the
memory pattern used is not supported. Failed to dissolve the memory into bits because the
number of bits (131072) is too large. [.../rtl/mesh/fpga_mem.sv]
CRITICAL WARNING: [Synth 8-6858] multi-driven net Q ... (earlier scratch run only)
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

## Diagnostic run (SCRATCH, not committed)

A behaviour-preserving restructure was tried in a scratch run and reverted
afterwards (the branch is attributes-only; an RTL change needs a supervisor
ruling):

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

| Resource | Used (scratch run) | Available | Utilization | WP §6.1 target | Status |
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

Top LUT contributors (hierarchical, scratch run): `intra_tile_mux` ≈ 13–14 k LUTs
per tile and `router` ≈ 8.7–9.8 k LUTs per tile, i.e. the fabric itself is the
cost, not the memories.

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

## Budget decision

**Not within budget.** Three separate supervisor decisions are needed:

1. **RTL restructure of `fpga_mem`** (the async-reset read register) so BRAM
   inference is possible at all. Behaviour-preserving as sketched above, but it
   is an RTL change, so it needs a ruling.
2. **The LUT budget**: 277 k LUTs against a 20 k target (and 53 k available) is
   not a tuning problem. Either the WP §6.1 budget was written for a much
   smaller fabric, or the RTL is unoptimized. This needs an architecture-level
   decision, not attributes.
3. **Timing**: WNS −111.8 ns means ~8 MHz, not 100 MHz, in this synthesis.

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
