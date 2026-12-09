# RTL / TB / Synthesis Audit — 2026-12-08

**Tree:** branch `fpga/synthesis-tuning` at `0c849ed` (cloned from `dkolhe21/cdac_project`).
**Host of this audit:** Windows, Vivado 2025.1 (`xvlog`/`xelab`/`xsim` + synthesis), Python 3.15.1.
**Also used:** the OSS CAD Suite inside WSL (Ubuntu 22.04) at `/home/vlsi/eda/oss-cad-suite`:
Icarus Verilog 14.0, Verilator 5.055, Yosys 0.71 + slang, sby, boolector/bitwuzla/z3,
cocotb 2.1.0.dev0 (Python 3.11.6). GNU make is **not** installed, so the cocotb suites were run
through the cocotb runner API (`cocotb_tools.runner`) instead of the Makefiles.

This file dumps what was found by (a) reading every RTL and TB file against the specs,
(b) compiling/elaborating/running what this host can run, and (c) synthesis.

---

## 0. TL;DR

| Item | Result |
|---|---|
| Project | Cache-coherent tiled multicore on a 2D mesh NoC: private MESI L1, distributed L2 banks, full-map directory, 5-port wormhole router, 4 VCs, 64-bit flits, 64 B lines |
| Configurations | 2×2 = 4 CPU tiles (FPGA build, ZedBoard XC7Z020 @ 100 MHz); 4×4 = 15 CPU + 1 DMA tile (simulation only) |
| Compile (xvlog, 2×2 set) | **PASS** — 16 design units, no errors |
| Elaborate 2×2 (`fpga_top`) | **PASS** |
| End-to-end xsim run (on-chip self-test) | **PASS** — `led=1010` (self-test pass, mesh healthy, config legal) at 685 ns |
| Compile/elaborate 4×4 (`mesh_top`, N=4 copy) | **PASS** — 15 `cpu_tile` + `dma_mesh_tile` at T15 |
| Existing cocotb TBs (WSL) | **PASS** — 23/23 tests: smoke 2, L2 bank 8, joint directory/L2 direct 7, joint memory-adapter/tap 6 |
| Verilator lint (canonical 25 rules) | **PASS** — 52/52 checks (WSL, Verilator 5.055) |
| Formal harness executes? | **YES** — depth-5 BMC PASS in 2m20s (WSL, sby + boolector) |
| Formal complete? | **NO / OPEN** — last full K=64 BMC reached depth 30 of 64, 0 violations; harness scope is a subset; post-5.2 harness not re-run |
| Synthesis 2×2 | **FAIL, by a large margin** — committed run 277,324 LUTs = 521 % of the device (13.9× the ≤20k target), WNS −111.8 ns; local Vivado 2025.1 re-run reproduces it: 280,230 LUTs, WNS −108.98 ns |
| Verified RTL gaps | 10 confirmed, 1 refuted on inspection, 3 suspected (code-reading only) |

The two known problems are confirmed: **formal is not complete**, and **synthesis is far out of budget**.

---

## 1. What was executed on this host

| # | Command (working dir) | Result |
|---|---|---|
| 1 | `xvlog --sv -i rtl/pkg rtl/... (16 files)` in `audit_run/` | PASS, no errors/warnings |
| 2 | `xelab fpga_top -s fpga_top_elab` | PASS, snapshot built |
| 3 | `xvlog --sv tb_audit_top.sv` + `xelab tb_audit_top` + `xsim -runall` | **PASS**: `AUDIT: SELF-TEST PASS led=1010`, `$finish` at 685 ns |
| 4 | 4×4: copy `rtl/` → `audit_run/rtl4/`, set `N=4` in the copy, `xvlog` all 17 files, `xelab mesh_top` | PASS, `mesh4_elab` built (T15 = `dma_mesh_tile`) |
| 5 | `vivado -mode batch -source audit_run/synth_audit.tcl` | see §6 |
| 6 | WSL: cocotb runner on `test_clocked`, `test_smoke`, `tb_l2_bank`, `tb_l2_joint_direct`, `tb_l2_joint_mem` | **23/23 PASS** (Icarus 14 + cocotb 2.1) |
| 7 | WSL: `python3 lint/check_rules.py --verilator` | **PASS 52/52** |
| 8 | WSL: `sby -f l1_dir_shallow.sby` (copy of the K=64 harness at depth 5) | **PASS**, 2m20s |

The self-test run (`audit_run/tb_audit_top.sv`) clocks and resets `fpga_top` and waits for its
built-in demo FSM: write A, read A, read B through tile 0 → mux → directory → L2 → `fpga_mem`.
It exercises only tile 0 (both demo addresses have home tile 0), but it is a real end-to-end
simulation of the 2×2 build, not just elaboration.

---

## 2. Project in one page

**Hierarchy (verified from the files):**

```
fpga_top ─ mesh_top ─┬─ cpu_tile ×TILE_COUNT ─┬─ l1_mesi_ctrl
    │                │                        ├─ intra_tile_mux ─ home_decode (×12)
    │                │                        ├─ dir_ctrl
    │                │                        ├─ l2_ctrl ─ l2_bank
    │                │                        ├─ l2_mem_adapter
    │                │                        ├─ nic
    │                │                        └─ router
    │                └─ dma_mesh_tile (4×4 only) ── dma_tile + router
    └─ fpga_mem ×TILE_COUNT
mem_tap (simulation only, wired at TB level)
```

**Key numbers (all verified in `tile_pkg.sv`):** N=2 → TILE_COUNT 4, TILE_ID_W 2;
line 64 B/512 b; flit 64 b; 9-flit line packets; L1 4×4×64 B = 1 KB; L2 8×4×64 B = 2 KB;
directory 32 entries; 4 VCs × depth 4 × 4-bit credits; 5 router ports; age threshold 5.
Address map: `[5:0]` offset, `[7:6]` L1 set, `[10:8]` L2 set, home `[12:11]` (2×2) / `[14:11]` (4×4),
L1 tag `[31:8]`, L2 tag `{addr[31:home+1], addr[7:6]}` (non-contiguous).

**Message classes:** VC0 REQ (GETS/GETM/PUTS/PUTM/DMA_WRITE), VC1 FWD (FWD_GETS/FWD_GETM),
VC2 RESP (DATA/DATAFWD/INVACK/UNBLOCK/PUTACK/DMA_ACK), VC3 INV.
16 message codes = 12 core + 2 DMA + 2 reserved; L1 9 states (4+5 transient);
directory 8 states (4+4) + 4 evict sub-states; DTR 5 pending-op codes.

---

## 3. RTL ↔ spec: verified matches

| Area | Spec | RTL | Match |
|---|---|---|---|
| Address map (both configs) | WP §3.6 / SS §6 | `tile_pkg.sv` | Exact, incl. non-contiguous L2 tag |
| Flit header layout | WP §3.8 | `tile_pkg.sv` `HDR_*` | Exact (dest 63:56 … addr 31:0) |
| L1/L2 geometry, PLRU bits | WP §3.2/§4.4 | `tile_pkg`, `l1_mesi_ctrl`, `l2_bank` | Exact |
| VC count/depth/credit width | WP §3.5, decision AC | `tile_pkg` | 4 / 4 / 4 |
| State & message encodings | WP §3.3, §3.7, App. C | `tile_pkg` enums | Exact counts |
| Mesh geometry / TILE_ID | WP §3.6 | `router`, `mesh_top` | `TILE_ID = N·X + Y`, X high, Y low; 2×2 corner ports match the normative table |
| Router stages / routing / priority | WP §3.5 | `router.sv` | RC→VA→SA→ST, X-then-Y, RESP>INV>FWD>REQ, age 5 |
| L2 arbitration | ruling B9 | `l2_ctrl.sv` | Per-source FIFOs depth 4, round-robin L1/REMOTE/TAP, no tap priority |
| mem_tap | WP §3.9 | `mem_tap.sv` | 256 MB window, 64 B lines, registered 1-cycle read, always ready |
| DMA gating | ruling B4 | `dir_ctrl`, `dma_tile`, `fpga_top` | `$error` guards at N=2; DMA only in 4×4 mesh; AFI assertions |
| Directory entry used bits | WP §3.2 | `dir_ctrl` | 10 b at 2×2, 24 b at 4×4 |

---

## 4. RTL ↔ spec: verified gaps

Status legend: **CONFIRMED** = read in the exact source lines; **REFUTED** = checked and not a bug;
**SUSPECTED** = reported by code reading, not reproduced by any run.

| ID | Sev. | Status | File | Finding | Evidence |
|---|---|---|---|---|---|
| G1 | High | CONFIRMED | `rtl/directory/dir_ctrl.sv` | `EVICT_WRITE_BACK` reads the dirty victim from the bank and **discards the data**; no bank→tap write-back. WP R3/§3.9 requires DIR_EVICT/WRITE_BACK bank→tap. | lines 649-662; comment 656: "bank -> tap store is Step 2.2; this read is the 2.1 scaffold hook" |
| G2 | High | CONFIRMED | `rtl/l2/l2_mem_adapter.sv` | On queue overflow a directory request (or WB) is dropped and **never answered**; `ovf` is sticky and only reset clears it → the directory can wait forever. | lines 24, 291-292 |
| G3 | High | CONFIRMED | `rtl/directory/dir_ctrl.sv` | RX mailbox overrun: a push still writes when the per-VC count is ≥ 4; the 2-bit write pointer wraps and **overwrites the oldest entry**; only a sticky flag reports it. | lines 1103, 1121, 1146-1147 |
| G4 | Med | CONFIRMED | `rtl/directory/dir_ctrl.sv` | TX has only **two issue slots**: `iss_n` saturates at 2 and only `iss0`/`iss1` are stored, so a third message in one cycle is silently lost. | lines 216-223, 1054-1058 |
| G5 | Med | CONFIRMED | `rtl/tile/intra_tile_mux.sv` | VC lane priority is **inverted** vs its own comment: `VC_PRIO = {RESP,INV,FWD,REQ}` but the ascending `k` loop selects REQ first → effective order REQ > FWD > INV > RESP. | lines 218-219, 246-248 |
| G6 | Med | CONFIRMED | `rtl/nic/nic.sv` | After a **bad single-flit header** (`rx_rem=0`) the drop branch consumes one extra flit, i.e. the next packet's header; that packet is then lost/desynchronised. | lines 353-357, 409-413 |
| G7 | Med | CONFIRMED | `rtl/l1/l1_mesi_ctrl.sv` | Overflow is **lossy**: a TX push failure or an undispatched RX message is dropped with only a sticky flag (no backpressure). Contradicts "no message loss" liveness claims under load. | lines 492, 557 |
| G8 | Med | CONFIRMED | `rtl/router/router.sv` | Buffering is **larger than the spec's budget**: input FIFOs *and* output FIFOs, each 5 ports × 4 VCs × 4 flits, plus 3 pipeline slots per port/VC. WP §3.5 assumes 5×4×4 flits = 640 B per router. | lines 114, 138 |
| G9 | Low | CONFIRMED (latent) | `rtl/mesh/fpga_top.sv` | `DMA_EN` is **not passed to `u_mesh`** (mesh uses its own `(N==4)` default), so the local tripwire/LED can claim a config is legal while the mesh contains a DMA tile. Harmless at the committed N=2. | line 124 |
| G10 | Low | CONFIRMED | `docs/00_ARCHITECTURE.md` | Module Map **omits `l2_mem_adapter`** and says "sixteen modules"; the tree has 17 design units (1 package + 16 modules). | grep: no mention of `l2_mem_adapter` in the doc |
| G11 | Low | CONFIRMED | `rtl/l2/l2_bank.sv` | `resp_*` is held until the next accept although the contract says one cycle; `req_ready` is low for only one cycle. No `resp_valid` port. | lines 145-166, 199 |
| G12 | — | **REFUTED** | `rtl/tile/intra_tile_mux.sv` | Claimed "dir_msg_out increment is overwritten by the clear". Both are non-blocking in the same `always_ff`; the clear at :422 precedes the increments at :434/:444, so the increment wins. Not a bug. | lines 421-422 vs 434, 444 |
| G13 | Low | SUSPECTED | `rtl/l1/l1_mesi_ctrl.sv` | A core write hit on a transient way (`IS_D/IM_D/SM_D`) is treated as writable E/M. Needs a TB to confirm. | code reading only |
| G14 | Low | SUSPECTED | `rtl/mesh/fpga_mem.sv` | Same-cycle read+write of one line returns 0 (written flag sampled pre-edge). | code reading only |
| G15 | Low | SUSPECTED | `rtl/pkg/tile_pkg.sv` | `SHARER_W`, `L2_LINES`, `L2_LINE_W`, `DIR_USED_W`, `DIR_ENTRY_W`, `BODY_FLITS` are declared but unused; `dir_ctrl` recomputes the layout instead. | grep across `rtl/` |

---

## 5. TB status

**In `tb/` (all reviewed):**

| TB | DUT | Tests | Run here? |
|---|---|---|---|
| `tb/directed/tb_l2_bank.py` | `l2_bank` | B1–B8: miss/fill/hit, dirty fill, PLRU eviction + victim identity, tag aliasing vs home, dirty lifecycle | **PASS 8/8** (WSL) |
| `tb/directed/tb_l2_joint.py` | `dir_ctrl`+`l2_ctrl`+`l2_bank` (+generated adapter) | J1–J7: GETS/GETM, owner PUTM, payload read-back, back-to-back bank ops, overflow | **not runnable**: no Makefile target (T1) |
| `tb/directed/tb_l2_joint_direct.py` + `.sv` | explicit `u_dir`/`u_l2`, Python adapter | J1–J7 | **PASS 7/7** (WSL) |
| `tb/directed/tb_l2_joint_mem.py` + `.sv` | `dir_ctrl`+`l2_mem_adapter`+`l2_ctrl`+`l2_bank`+`mem_tap` | JM1–JM6: tap fill, PUTM, read-back, no-overflow, sticky overflow | **PASS 6/6** (WSL) |
| `tb/ref_model/shadow_l1_dir.py` | reference shadow | L1/dir/bank state+data scoreboard (WP App. A/B) | not standalone (needs a directed test) |
| `tb/smoke/*` | DFF, 4-bit ALU | plumbing smoke | **PASS 2/2** (WSL) |

**TB findings**

| ID | Status | Finding |
|---|---|---|
| T1 | CONFIRMED | `tb_l2_joint.py` says `make -C tb/directed MODULE=tb_l2_joint`, but the Makefile has no such target (only `_direct` and `_mem`); it would fall through to the bank config and fail. |
| T2 | CONFIRMED | `tb_l2_joint_mem.py` inserts a stale hard-coded Linux `sys.path` (`/mnt/Code/...`) and writes `dut.tap_req_ready`, which is an output of the SV top (no-op / VPI conflict). |
| T3 | CONFIRMED | No TB in `tb/` covers L1, router, NIC, mux, mesh, DMA or `fpga_top`. The broader directed suites exist under `tb_rtl_evidence/` (21 directories, incl. cpu_tile, mesh_2x2/4x4, router, nic, dma_4x4, upgrade race, VC0 FIFO) but were not run in this audit. |
| T4 | CONFIRMED | The WP §5.4 pyuvm environment (Test/Environment/Agent/Scoreboard/coverage) is not present; the committed TBs are plain cocotb. |
| T5 | RESOLVED | The TBs run in WSL via the cocotb runner API (Icarus 14 + cocotb 2.1): 23/23 PASS. `make` is still absent, so the Makefile flow itself is not exercised. |

---

## 6. Synthesis budget (2×2, `fpga_top`, part `xc7z020clg484-1`)

### 6.1 Committed report (`syn/fpga/reports/`, Vivado 2026.1, Linux, 2026-12-07)

| Resource | Used | Available | Util | WP §6.1 target | Verdict |
|---|---|---|---|---|---|
| Slice LUTs | 277,324 | 53,200 | 521 % | ≤ 20,000 | **FAIL (13.9× target, 5.2× device)** |
| Slice Registers | 344,774 | 106,400 | 324 % | — | **FAIL (3.2× device)** |
| Block RAM Tile | 30 | 140 | 21 % | ≤ 48 | PASS (all `fpga_mem`) |
| DSP | 0 | 220 | 0 % | 0 | PASS |
| LUTRAM / SRL | 0 / 0 | | | | every small array is flops |
| WNS (setup) | **−111.769 ns** | | | ≥ 0 | **FAIL (~8 MHz)**
| TNS | −1,550,304 ns | | | | 237,176 failing endpoints |
| WPWS (pulse width) | 4.500 ns | | | | PASS |

**Hierarchy (sum over the 4 tiles, from `utilization_hier_depth3.rpt`):**

| Module | LUTs | Share | FFs | Share |
|---|---|---|---|---|
| `dir_ctrl` | 85,043 | 30.7 % | 57,852 | 16.8 % |
| `intra_tile_mux` | 53,721 | 19.4 % | 104,490 | 30.3 % |
| `l1_mesi_ctrl` | 45,257 | 16.3 % | 13,555 | 3.9 % |
| `l2_ctrl` (owns bank) | 38,663 | 13.9 % | 90,170 | 26.2 % |
| `router` | 35,786 | 12.9 % | 36,440 | 10.6 % |
| `l2_mem_adapter` | 12,365 | 4.5 % | 30,315 | 8.8 % |
| `nic` | 3,328 | 1.2 % | 6,512 | 1.9 % |
| `cpu_tile` glue | 1,852 | 0.7 % | 4,344 | 1.3 % |
| `fpga_mem` | 1,296 | 0.5 % | 1,028 | 0.3 % |
| `fpga_top` glue | 13 | 0.0 % | 68 | 0.0 % |

**Why it is this big (from the report + code):**
- Every small array is flops, not LUTRAM/BRAM: the mux FIFOs alone are 104,490 FFs (~26k per tile:
  3 sources × 4 VCs × 36 flits × 64 b = 27,648 bits, matching).
- `l2_bank`'s data array is not inferred as BRAM because its reset loop clears `way_data`
  (async reset on memory contents) → 90,170 FFs in `l2_ctrl`.
- The 135-level combinational `dir_ctrl` path (WNS −111.8 ns) is logic depth, not capacity;
  a bigger FPGA alone does not fix it.
- Router buffering is 2× the spec (G8).

### 6.2 Local re-run on this host (Vivado 2025.1, Windows, 2026-12-08)

Same sources, part, top and options as the committed flow; reports in `audit_run/reports/`.
Synthesis completed with 0 errors (3 critical warnings, all from `zc702_board.xdc` as in §6.3).

| Resource | Used | Available | Util | WP §6.1 target | Verdict |
|---|---|---|---|---|---|
| Slice LUTs | 280,230 | 53,200 | 526.75 % | ≤ 20,000 | **FAIL** |
| Slice Registers | 344,853 | 106,400 | 324.11 % | — | **FAIL** |
| Block RAM Tile | 30 | 140 | 21.43 % | ≤ 48 | PASS |
| DSP | 0 | 220 | 0 % | 0 | PASS |
| LUT as Memory | 0 | 17,400 | 0 % | | no LUTRAM used |
| WNS (setup) | **−108.976 ns** | | | ≥ 0 | **FAIL** |
| TNS | −1,568,575 ns | | | | 236,696 failing endpoints of 813,133 |
| WPWS | 4.500 ns | | | | PASS |

Worst path (same as the committed run): `u_dir/ent_age_reg[1][0]` → `u_dir/evict_sub_reg[0]`,
136 logic levels, 118.97 ns data-path delay (83 % routing). The local run reproduces the
committed result within ~1–3 % (Vivado 2025.1 vs 2026.1): the out-of-budget conclusion is
version-independent and comes from the RTL, not the tool.

### 6.3 Constraint-file findings (both runs)

`zc702_board.xdc` produces critical warnings: an `if` statement is not supported in XDC
(line 51), and the bank-35 `set_property` has no object because no port lives in bank 35 (line 88).
The file should be fixed to constrain only the ports the design has. The board file is also for
ZC702 pins while the declared target is ZedBoard (see G9 note / `fpga_top` header).

### 6.4 4×4

Not synthesized here or in the committed reports. It is strictly larger (16 tiles, DMA engine,
bigger directory fields); the WP §6.1 estimate is already ≈55k LUTs, i.e. over the XC7Z020.
The 4×4 **elaborates** (verified in §1 row 4).

---

## 7. Formal status (the "no complete formal" problem, confirmed)

| Item | Status |
|---|---|
| K=64 BMC, latest run (2-tile, single-line `l1_dir` slice) | **OPEN** — depth **30 of 64** reached, **0 violations so far**, no status file; run as a systemd unit |
| Earlier K=64 / K=128 runs on frozen RTL | **FAILED** on `a2_2` (sharer accuracy) at step 48 — root cause was a harness assumption gap (`UNBLOCK` without prior `DATA`), not proven RTL bug |
| Executed harness cells | 32 asserts + 4 assumes = 36 `$check` cells |
| Declared harness after step 5.2 | 33 asserts + 5 assumes = 38 cells (real per-VC credit; Q29 assume pair) — **not re-run** |
| Spec set | 42 bound properties A1–A8 + 7 invariants I1–I7 = 49 |
| Harness subset covers | A1, A2 (partial), A3 (partial), A7, environment checks |
| Not in the harness | A4 (flow control, 8), A5 (liveness, 4), A6 (data integrity, 4), A8 (address/routing, 4), I1–I7 (7) |
| B8.1 re-issue ordering | **NOT RTL-verified** — RTL implements the accept path only; the decline path does not exist; verified only in the reference model and a 3-tile directed mechanism test |
| Shallow run in this audit (WSL) | **PASS at depth 5**, 2m20s, sby + boolector, same harness copy (`audit_run/sby_k64/l1_dir_shallow.sby`). The harness executes; this is not a completeness claim |
| Full K=64 in this audit | **not run** — the prior run took ~1 min/step (28 min for 30 steps); a full 64-step run is multi-hour |

Docs: `tb_rtl_evidence/FORMAL_SCOPE.md`, `FORMAL_K64_STATUS.md`, `SUMMARY.md`, `FORMAL_K64.md`, `FORMAL_FAILURES.md`.

**Bottom line:** formal is a bounded subset on a 2-tile slice, currently mid-run, conditional on documented assumptions; most of the A4/A6/A8/I categories have no formal coverage at all.

---

## 8. Doc drift (spec package itself)

| # | Finding |
|---|---|
| F-1 | 4×4 L2 total: `00_ARCHITECTURE.md` says 30 KB unconditionally; WP/SS say 32 KB baseline, 30 KB only with the DMA tile |
| F-2 | DMA L1-lite "clean only" (ARCH) vs WP allowing dirty DATAFWD from it |
| F-3 | SS and WP §12 still call bank service order unspecified; WP §13 AK (B9) fixes round-robin, depth 4 |
| F-4 | Age-escape: SS still says "working value 8"; WP says 5 confirmed |
| F-5 | VC-ID invariant is I2 in the WP, cited as I3 in the SS |
| F-6 | WP A2.4 ("DIR_I ⇒ valid=0") contradicted by WP §13 AM (B10 keeps valid=1 after owner PUTM) |
| F-7 | Coverage cross: 238 terms only in WP; SS adds the 204-term baseline |
| F-8/F-9 | N-codes and "R3" reused with different meanings across documents |
| F-10 | ARCH claims landed RTL/Phase G acceptance; WP §8 withdraws present-tense verification claims and marks them planned |
| F-11/F-12 | TILE_ID tie-off status disagree; WP §3.1 gives the directory entry width unqualified (24 b) vs 10 b at 2×2 |
| F-13 | `docs/BUILD_ORDER.md` lists 12 modules, a stale `syn/fpga/fpga_top.sv` path, and omits `l2_ctrl`, `l2_mem_adapter`, `home_decode`, `dma_mesh_tile`, `fpga_mem` |

The doc gate (`scripts/check_docs.py`, reported 47/47 PASS) does not catch these: they are
semantic disagreements, not broken links.

---

## 9. Priority list

1. **Synthesis re-scope** (blocking the FPGA deliverable): the design is 5.2× the device and
   14× the LUT target. The three biggest levers, in order: `dir_ctrl` combinational depth/area,
   `intra_tile_mux` flop FIFOs, and making `l2_bank` BRAM-inferable (remove async reset from the
   data array). Router buffering (G8) is a second-tier cut. Even all of these together do not
   trivially reach 20k LUTs — this needs a scope decision, not a tweak.
2. **Finish the dirty-victim path** G1 (bank→tap write-back) and the loss paths G2/G3/G4/G6/G7.
3. **Fix the mux priority inversion** G5.
4. **Formal**: re-run the post-5.2 harness; extend the harness to A4/A6/A8/I1–I7; implement the
   B8.1 decline path if RTL-level verification is required.
5. **TB hygiene**: T1, T2; then run the `tb_rtl_evidence/` directed suites on a host with cocotb.
6. **Docs**: add `l2_mem_adapter` to the module map; resolve F-1…F-13.

---

## 10. Reproduction commands (this host)

```powershell
# 2x2 compile + elaborate
cd audit_run
xvlog --sv -i ..\rtl\pkg ..\rtl\pkg\tile_pkg.sv ..\rtl\l1\l1_mesi_ctrl.sv ..\rtl\l2\l2_bank.sv `
      ..\rtl\l2\l2_ctrl.sv ..\rtl\l2\l2_mem_adapter.sv ..\rtl\mem_tap\mem_tap.sv ..\rtl\router\router.sv `
      ..\rtl\nic\nic.sv ..\rtl\directory\dir_ctrl.sv ..\rtl\tile\home_decode.sv ..\rtl\tile\intra_tile_mux.sv `
      ..\rtl\tile\cpu_tile.sv ..\rtl\mesh\fpga_mem.sv ..\rtl\mesh\mesh_top.sv ..\rtl\mesh\fpga_top.sv
xelab fpga_top -s fpga_top_elab

# end-to-end self-test run
xvlog --sv tb_audit_top.sv
xelab tb_audit_top -s tb_audit_top_elab
xsim tb_audit_top_elab -runall

# 4x4 compile (scratch copy with N=4)
cd n4
xvlog --sv -i ..\rtl4\pkg ..\rtl4\pkg\tile_pkg.sv (all other ..\rtl4\**\*.sv)
xelab mesh_top -s mesh4_elab

# synthesis (from the repo root)
vivado -mode batch -source audit_run\synth_audit.tcl -log audit_run\vivado_synth.log
```

```bash
# WSL (no make needed: the cocotb runner API drives the suites)
source /home/vlsi/eda/oss-cad-suite/environment
python3 /mnt/c/Users/VLSI-User/Downloads/synth/audit_run/run_tb.py test_clocked
python3 /mnt/c/Users/VLSI-User/Downloads/synth/audit_run/run_tb.py test_smoke
python3 /mnt/c/Users/VLSI-User/Downloads/synth/audit_run/run_tb.py tb_l2_bank
python3 /mnt/c/Users/VLSI-User/Downloads/synth/audit_run/run_tb.py tb_l2_joint_direct
python3 /mnt/c/Users/VLSI-User/Downloads/synth/audit_run/run_tb.py tb_l2_joint_mem

# canonical lint
cd /mnt/c/Users/VLSI-User/Downloads/synth && python3 lint/check_rules.py --verilator

# shallow formal (depth 5 copy of the K=64 harness)
cd /mnt/c/Users/VLSI-User/Downloads/synth/audit_run/sby_k64 && sby -f l1_dir_shallow.sby
```
