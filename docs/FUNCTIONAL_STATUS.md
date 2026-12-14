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

## Known limits (open)

1. **No synthesis or timing.** Vivado is not installed here; the available WASM Yosys cannot
   elaborate the RTL. Area, BRAM and 50/100 MHz closure are unverified.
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
