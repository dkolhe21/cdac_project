# Functional Status - Fixed Bugs and Known Limits

Branch `fix/functional-correctness` (not merged). All claims below are backed by runs in
this session; commands are in the independent testbench under `tb/independent/`.

## Fixed bugs (each has a test that fails without the fix)

| # | Bug | Root cause | Fixed in |
|---|---|---|---|
| 1 | Dirty L2 victim written to the wrong address; same victim re-pushed for many cycles | `l2_bank` kept `victim_valid` high and `l2_mem_adapter` rebuilt the address from a live context register | `l2_bank`, `l2_mem_adapter`, `l2_ctrl`, `cpu_tile` |
| 2 | Directory consumed a write's bank response as a fill's read data | One untagged bank response path with several requests in flight | `dir_ctrl` response scoreboard + `l2_mem_adapter` response tags (`dir_rsp_is_write`) |
| 3 | Transient directory states popped releases of unrelated lines; a `PUTS` in `DIR_INV_WAIT` got no `PUTACK` and the L1 never re-issued its miss | Missing address gate and missing ack | `dir_ctrl`, `l1_mesi_ctrl` (victim re-issue) |
| 4 | A late/duplicate `INVACK` blocked the VC2 queue forever | `DIR_E`/`DIR_M` never consumed an INVACK; counting was not tied to a sent INV | `dir_ctrl` (`inv_sent_mask`, `dup_mask`) |
| 5 | Message dropped when the directory TX queue was full | FSM advanced while the send failed | `dir_ctrl` (send retry, held bank response) |
| 6 | Intra-tile VC priority was REQ > FWD > INV > RESP | `VC_PRIO` concatenation order | `intra_tile_mux` |
| 7 | Router age escape granted the first aged VC, not the oldest | Missing age comparison (ruling B1) | `router` |
| 8 | Write-back queue could overflow and drop a dirty line | No backpressure on the bank request | `l2_mem_adapter` |
| 9 | `DIR_M` served the stale bank to the owner; `PUTM` in `DIR_INV_WAIT` was dropped without a bank write | Missing FSM rows | `dir_ctrl` |
| 10 | Inferred latches and combinational loops (`UNOPTFLAT`) | Uninitialized temporaries; block reading its own output through `tx_push_ok` | `router`, `dir_ctrl`, `l1_mesi_ctrl` |

Same fixes are mirrored in `single_tile/rtl/`.

## Verification actually run

- Independent TB (own scoreboard/monitors), 100 seeds x 2000 ops: 100/100 pass.
- Repo TBs: `tb_mesh_2x2`, `tb_fpga_top`, `tb_single_tile`, `tb_single_tile_top`: pass (Verilator).
- cocotb reference model: mesh 5/5, fpga 2/2.
- Unit TBs: `dir_unit` (4 tests), `router_age`, `mux_prio`, `l1_victim`, `wb_guard`: pass.

## Synthesis / implementation results (Vivado 2026.1, non-project batch flow)

Command: `vivado -mode batch -source syn/fpga/vivado_synth.tcl` (part `xc7z020clg484-1`,
top `fpga_top`, constraints `zedboard_board.xdc` + `design.xdc`). Completed through
`write_bitstream` with **0 errors, 0 critical warnings**.

- **Bitstream:** `build_zedboard/fpga_top_zedboard.bit` (4,045,763 bytes).
- **Utilization (post-route):** LUTs 48,985 / 53,200 = **92.1 %** (39,999 logic + 8,986
  LUTRAM), FFs 23,818 / 106,400 = 22.4 %, BRAM 116 RAMB36 + 12 RAMB18 = 122 equivalent
  / 140 = 87.1 %, DSP 0. LUT and BRAM are the tight resources.
- **Timing (post-route):** WNS **+0.251 ns**, TNS 0, WHS **+0.010 ns**, THS 0, WPWS
  3.000 ns, 0 failing endpoints of 155,183. `check_timing`: 0 unconstrained endpoints,
  0 loops, 0 latch loops, 0 multiple clocks. Hold margin is only 10 ps.
- **Warnings (full message limit):** `Synth 8-7129` x4341 (unconnected/unused ports, e.g.
  pruned router edge ports), `Synth 8-6014` x203 (unused registers removed, e.g. all
  `way_dirty` bits which are never read - dirtiness lives in the MESI state),
  `Synth 8-3917` x188 (constant-driven ports, e.g. tied-off L1 bank port and `led[3]`).
  None changes the function.
- **DRC (warnings only):** `REQP-1839` x21 and `REQP-1840` x21 (BRAM address/control pins
  driven by registers with asynchronous reset - potential memory corruption when reset
  asserts, not observed in simulation), `ZPS7-1` x1 (no PS7 cell in this PL-only design),
  `CHECK-3` x4 (rule-limit notices).
- **`report_methodology`:** no critical items. Warnings: `LUTAR-1` x1 (a LUT drives the
  async clear of the reset synchronizer - the intended async-assert/sync-release structure,
  already false-pathed) and `SYNTH-6` x128 (RAM output register not merged - timing quality
  only).

**Board test: not done.** No ZedBoard/JTAG cable is attached to this machine, so the
bitstream was not programmed and the PASS/ERR LEDs were not checked on hardware. The LED
behaviour is verified in simulation instead (`tb_fpga_top` and `tb_reset_leds`, four reset
presses, `led=1010` each time).

## Known limits (open)

1. **Timing margins are thin:** hold slack is +0.010 ns and LUT usage is 92.1 %; any RTL
   addition may fail hold timing or fit. Board programming is not verified.
2. **Icarus Verilog 13 cannot elaborate the RTL** (`assignment requires an explicit cast`).
   The Verilator flows are used instead.
3. **Formal properties are not in this tree** (`formal/` absent); only `$error` checks and
   TB assertions exist.
4. **Credit-based flow control between mesh routers is not implemented**: links use
   ready/valid. Functionally safe, but not the specified 4-bit credit scheme.
5. `DIR_EVICT`/`WRITE_BACK` is proven end-to-end (tap read-back), not by an isolated unit test.
6. The L2 dirty bit is not cleared after a write-back to the tap (extra idempotent writes).
7. Duplicate `INVACK`s are legal by spec (defensive answer to an INV); they are now ignored
   with assertions for the impossible cases, not eliminated.
8. DMA is gated off in the 2x2 build (no DMA engine, no register window).

## Corrections to older claims

`docs/results/verification_outputs.md` is a historical report. Its `sv_audit` PASS, formal
proofs, `tsx` golden-model run and Icarus target are **not reproducible in this workspace**;
see the correction block at the top of that file.
