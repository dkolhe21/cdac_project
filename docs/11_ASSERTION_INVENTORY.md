# 11 — Assertion Inventory and Validity Review

> **Purpose:** every assertion in the formal harness, what it checks, whether the property is valid as
> written, and what it protects (its impact).
> **Sources:** `tb_rtl_evidence/sby_k64/sva_l1_dir.sv` (checker), `tb_rtl_evidence/sby_k64/fml_l1_dir.sv`
> (harness environment), `rtl/` procedural checks, `tb_rtl_evidence/FORMAL_SCOPE.md`.
> **Status:** current source, 2026-12-09. The last executed solver run held fewer cells than the source
> (see §1).

All assertions below are immediate `assert` statements inside `always_ff @(posedge clk)` (or gated
by `rst_n`), not concurrent `assert property`. They are sampled on the rising edge and checked
against the post-edge state in simulation; in the formal flow they become `$check` cells.

---

## 1. Counts and overall verdict

| Kind | Count | Where |
|---|---|---|
| SVA asserts | **35** | `sva_l1_dir.sv` |
| Covers | **2** | `sva_l1_dir.sv` (`c_stale_bit_0/1`) |
| Environment asserts | **2** | `fml_l1_dir.sv` (`env_no_ovf`, `env_no_dir_oflow`) |
| Environment assumes | **5** | `fml_l1_dir.sv` |
| Procedural `$error` checks in RTL | **5** | `dir_ctrl` ×3, `mesh_top` ×1, `fpga_top` ×1 |
| **Total SVA assert statements** | **37** | 35 + 2 env |

**Verdict:** all 37 are legal SystemVerilog and logically well-formed as properties; none is
trivially true by construction. But:

- **1 is currently failing, now attributed:** `a2_1` (DIR_I while L1_0 is in M), reproduced in RTL
  simulation (`audit_run/repro_a2_1`). Root cause: the harness is a **one-line slice**, but
  `l1_mesi_ctrl` issued a spurious `PUTS` from `L1_I` on `core_evict`; the directory then switched
  its active entry to that unrelated line (0x0), so `a2_1` compared line 0's empty shadow against
  L1_0 holding line 0x40 in M. The 0x40 entry was intact - **no coherence violation**. The checker
  is line-agnostic over a multi-entry directory, so it is over-approximated; the L1 release is a
  real secondary defect.
- **1 is potentially over-strong:** `a2_6` has no in-flight-release exception, unlike `a2_2`
  (ruling B5). A tile in a release transient (`EI_A`/`MI_A`) may legitimately still have its sharer
  bit set, and `a2_6` would flag it.
- **1 is weak:** `a3_1_data` only requires `pending_op != NONE`; it does not tie the DATA to the
  pending line or requester.
- **Large scope gaps:** A4, A5, A6, A8 and I1–I7 have **zero** cells in this harness (§10).
- The spec set is 42 bound properties + 7 invariants = 49; the harness implements a subset.

---

## 2. A1 — MESI invariants (`sva_l1_dir.sv`)

`holderN = l1_N in {E,M}` (stable only), `sN = l1_N == S`, `is_held = {S,E,M}`.

| ID (line) | Checks | Valid? | Impact |
|---|---|---|---|
| `a1_1` (106) | not both L1s in **M** | VALID | single-writer (dirty) |
| `a1_2` (107) | not both L1s in **E** | VALID | single exclusive-clean holder |
| `a1_3` (108) | no E/M holder alongside an S holder | VALID | exclusivity vs shared copies |
| `a1_4a` (109) | L1_0 in M excludes L1_1 in {S,E,M} | VALID | M is the only copy |
| `a1_4b` (110) | symmetric for L1_1 | VALID | M is the only copy |

Missing: **A1.5** (shared data equality) — not implemented; the slice has no second data copy to compare.

---

## 3. A2 — directory invariants

| ID (line) | Checks | Valid? | Impact |
|---|---|---|---|
| `a2_1` (114) | `DIR_I` implies neither L1 in {S,E,M} | VALID property. Previously failed: harness over-approximation (active entry switched to an unrelated line) triggered by a spurious `PUTS` from `L1_I`. **Fixed** by guarding both L1 release sites with `is_held`; repro now clean | would catch a directory that forgets a holder; the failure was the one-line-slice limitation, not that shape |
| `a2_2` (118) | in `DIR_S`: every held L1 has a sharer bit (strict), and every sharer bit is a holder **or** a PUTS/PUTM in flight with timer ≤ 64 | VALID (per B5) | sharer accuracy; the 64-cycle bound is the T bound and depends on `puts_timer` saturating at 127 |
| `a2_3` (128) | `DIR_E`/`DIR_M` implies the only holder is Owner; a release transient (`EI_A`/`MI_A`) still counts as owner | VALID | owner validity |
| `a2_4` (132) | `DIR_I` implies sharers = 0 and owner = 0 | VALID per **D1** (does not check `valid`; B10 keeps valid after an owner PUTM) | stale owner/sharer state |
| `a2_6` (134) | `DIR_E`/`DIR_M` implies owner < 2 and sharers == {owner} | **POTENTIALLY OVER-STRONG** — no in-flight-release exception, unlike `a2_2`; a releasing tile in `EI_A`/`MI_A` can still have its bit set | owner/sharer consistency |
| `a2_6b` (137) | no sharer bit outside the 2-tile instance | VALID | address/tile-range |
| `a2_7` (139) | every `*_WAIT` transient has `pending_op != NONE` | VALID | transient well-formedness |

Missing: **A2.5** (owner consulted only in E/M) — coding style, documented as not SVA-expressible.

---

## 4. A3 — message protocol (safety half)

| ID (line) | Checks | Valid? | Impact |
|---|---|---|---|
| `a3_1_data` (145) | on DATA: `pending_op != NONE` | VALID but **weak** | no DATA without a request; does not check the line or destination |
| `a3_1_dst` (146) | DATA destination == `req_tile` | VALID | mis-routed DATA |
| `a3_1_fwd_state` (151) | FWD only in `DIR_E`, `DIR_M` or `DIR_FWD_WAIT` | VALID | no FWD without an owner |
| `a3_1_fwd_dst` (153) | FWD destination == owner | VALID | FWD goes to the owner |

Missing (of A3.1–A3.6): every request answered, no response without a request, and aborted
requests re-issued. The request-side half is exercised by directed tests, not asserted here.

---

## 5. A7 — FSM legality

| ID (line) | Checks | Valid? | Impact |
|---|---|---|---|
| `a7_dir_exit` (161) | a `*_WAIT` transient leaves only on UNBLOCK from `req_tile`, and the previous cycle's mailbox head was that UNBLOCK | VALID (single-exit rule) | illegal transient exits |
| `a7_0_isd` … `a7_0_mia` (169–176) | L1_0 next state is in the legal successor set of each state (`IS_D→{IS_D,S,E}`, `IM_D→{IM_D,M,S}`, `SM_D→{SM_D,M,S}`, `EI_A→{EI_A,I}`, `MI_A→{MI_A,I}`) | VALID | illegal L1 state transitions |
| `a7_1_isd` … `a7_1_mia` (180–187) | same for L1_1 | VALID | same |
| `a7_0_data` (194) | a miss transient leaves only on DATA dispatch | VALID | transient exit cause |
| `a7_0_ack` (201) | `EI_A`/`MI_A` leave only on PUTACK | VALID | release completion |
| `a7_1_data` (198), `a7_1_ack` (204) | same for L1_1 | VALID | same |

These are 15 cells implementing the 4 A7 category IDs (1-to-many mapping).

---

## 6. Ruling checks: D2 and Q29

| ID (line) | Checks | Valid? | Impact |
|---|---|---|---|
| `a_d2_unblk_before_req_0/1` (230, 237) | after DATA install, the L1 does not issue GETS/GETM/PUTS/PUTM before it has sent UNBLOCK | VALID (ruling D2) | request/UNBLOCK ordering |
| `a_datafwd_single_0/1` (282, 283) | at most one DATAFWD accepted per requester while a FWD is open | VALID (Q29) | duplicate forward data; paired with assume A4/A5 |

---

## 7. Covers

| ID (line) | Covers | Meaning |
|---|---|---|
| `c_stale_bit_0` (125) | a sharer bit is set while the L1 is not holding and a PUTS is in flight | proves the B5 exception is reachable |
| `c_stale_bit_1` (126) | same for L1_1 | same |

---

## 8. Environment asserts and assumptions (`fml_l1_dir.sv`)

| ID (line) | Kind | Checks / restricts | Impact if it fails |
|---|---|---|---|
| `env_no_ovf` (407) | assert | the stand-in interconnect never drops a flit | a failure invalidates the run (harness bug), not an RTL claim |
| `env_no_dir_oflow` (412) | assert | the directory RX mailbox never overruns (real per-VC credit gates it) | same |
| `env_dir_rx_msg` (417) | assume | only L1→directory message types reach the directory | constrains the environment |
| `env_dir_dst` (427) | assume | directory response destinations are valid tiles | constrains the environment |
| `env_unblk_after_data` (434) | assume | UNBLOCK implies the requester already received DATA | **this is the fix for the earlier `a2_2` step-48 artefact** |
| `env_q29_dfw_single_0/1` (443, 444) | assume | a requester never issues a second DATAFWD for a line in flight | Q29 environment side |

A proof is only as strong as these five assumptions; `FORMAL_SCOPE.md` §2 states what becomes
unproven if each is false.

---

## 9. Procedural checks embedded in RTL (`$error`, simulation only)

| ID | File | Checks | Notes |
|---|---|---|---|
| `A_DATAFWD_SINGLE` | `dir_ctrl.sv` | a duplicate DATAFWD for one line/requester is dropped and reported | not SVA |
| `A_VALID_NONEVICT` | `dir_ctrl.sv` | `valid` clears only on the DIR_EVICT path (B10) | not SVA |
| `A_B4_NO_DMA_2X2` | `dir_ctrl.sv` | no DMA op/message when N=2 | not SVA |
| `A_MESH_N` | `mesh_top.sv` | N must be 2 or 4 | not SVA |
| `A_FPGA_NO_DMA_2X2` | `fpga_top.sv` | no DMA tile in the 2×2 FPGA wrapper | not SVA |

These fire only in simulation (`ifndef SYNTHESIS`) and are not part of the formal proof.

---

## 10. Missing specification categories (zero cells in this harness)

| Spec group | Count | Why absent |
|---|---|---|
| A4 flow control | 8 | NIC/router are not in the formal slice |
| A5 bounded liveness | 4 | not checkable by BMC |
| A6 data integrity | 4 | no L2 array / memory tap in the slice |
| A8 address/routing | 4 | no NIC/router in the slice |
| I1–I7 network invariants | 7 | router/NIC properties, not in this slice |
| A1.5, A2.5, A3 request half | 7 | not implemented (see §2–§4) |

---

## 11. Recommendations

1. **`a2_1`:** the spurious `PUTS` from `L1_I` is fixed (both release sites guarded with
   `is_held`). Still recommended: line-scope the directory assertions to the harness's modelled
   line, since the active entry can legitimately switch for other lines.
2. **a2_6:** add the same B5 in-flight exception used by `a2_2`, or prove that a release transient
   cannot coexist with `DIR_E`/`DIR_M`.
3. **a3_1_data:** strengthen to check the DATA line against `dline` and the destination.
4. **Scope:** add A4/A6/A8/I cells only after the router/NIC enter the formal slice.
5. **Keep the `env_*` classification explicit** in every reported result: a failure there is a
   harness failure, not an RTL failure.
