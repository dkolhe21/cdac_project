# Problem Log

> **Document Purpose**: Systematic post-mortem ledger recording every hardware defect, reproduction method, root cause analysis, resolution patch, verification proof, and engineering lesson learned.  
> **Writing Standard**: Formatted with explicit adherence to ~80% ASD-STE100 (Simplified Technical English) language standards — structured 6-field chain, direct causal analysis, and unambiguous technical vocabulary.

Format: Symptom → Reproduction → Root cause → Resolution → Verification → Lesson

## P-011: Synthesis found the XC7Z020 budget exceeded by 13.9x

**Found:** 2026-12-08 (Vivado 2026.1 synthesis round)

**Symptom**: Synthesis completes (rc=0 after the fpga_mem BRAM fix) but utilization is 277,324 LUTs (target ≤ 20,000, device 53,200) and WNS is −111.769 ns (target ≥ 0, achieved ~8 MHz).

**Reproduction**: `source /mnt/Code/vivado/2026.1/Vivado/settings64.sh && vivado -mode batch -source syn/fpga/synth.tcl` (part `xc7z020clg484-1`); read `syn/fpga/reports/utilization_summary.rpt` and `syn/fpga/reports/timing.rpt`.

**Root cause**: the design's buffering architecture (per-source, per-VC FIFOs, wide 512-bit data paths through multi-ported muxes) is sized for a larger device. Per-module breakdown: dir_ctrl 85k, intra_tile_mux 53.7k, l1_mesi_ctrl 45.3k, l2_ctrl 38.7k, router 35.8k LUTs.

**Resolution**: not fixed in this round. Three paths (C = simulation deliverable, recommended; A = re-architect, 4-6 weeks; B = bigger FPGA, does not fix timing) documented in syn/fpga/SYNTHESIS_NOTES.md and the project report (§5-7).

**Verification**: the synthesis numbers are reproducible via syn/fpga/synth.tcl; the RTL is unchanged from the 137/137 verified state.

**Lesson**: synthesis is a verification level, not a build step. Running it at the end of a 10-phase simulation-verified project answered the "does it fit?" question that no amount of simulation can answer.

## P-001: L1_TAG_W computed as 26 b instead of 24 b

**Symptom**: `L1_TAG_W = ADDR_W - L1_SET_LO` evaluates to 32-6=26, but WP §3.6 states the stored L1 tag is addr[31:8] = 24 bits.

**Reproduction**: Read `rtl/pkg/tile_pkg.sv` line 42. The comment says "24 always" but the expression yields 26 because `L1_SET_LO = 6` is the low bit of the *index*, not one past the high bit.

**Root cause**: The L1 set index occupies bits [7:6] (two bits). The tag starts at bit 8, so width = ADDR_W - (L1_SET_HI + 1) = 32 - 8 = 24. Using `L1_SET_LO` instead of `L1_SET_HI + 1` double-counted the index bits.

**Resolution**: Changed expression to `ADDR_W - (L1_SET_HI + 1)` where `L1_SET_HI = 7`. Comment updated to `// 24 always: stored tag = addr[31:8]`.

**Verification**: `verilator --lint-only -Wno-UNUSEDPARAM -Wno-DECLFILENAME rtl/pkg/tile_pkg.sv` exits 0 clean after the fix.

**Lesson**: When deriving a field width from an address map, use the *high* bit position of the excluded field plus 1, not the low bit position.

## P-002: WP Appendix C VC ID row cited wrong invariant (I3 instead of I2)

**Symptom**: Appendix C header-flit table row [43:42] reads "formal invariant I3" for the VC check. I3 is the credit invariant. The VC check is I2.

**Reproduction**: `grep "43:42" white_papers/final/FINAL_whitepaper_v3.0.md` shows "formal invariant I3". §5.3 line 648 of the WP lists: "I1 XY path; I2 flit.VC==class(flit.msg); I3 credit invariant".

**Root cause**: Copy-paste error when writing the Appendix C table; I3 was used where I2 was intended.

**Resolution**: Changed "invariant I3" to "invariant I2" in that row only. Re-rendered `diagrams_rendered.html` via `scripts/build_diagrams_html.py`. Updated `cross-check-snapshot/`.

**Verification**: `grep "43:42" white_papers/final/FINAL_whitepaper_v3.0.md` now reads "formal invariant I2"; package gate (live, post-B5) `python3 scripts/verify_patch_set.py --dir white_papers/final --build-script scripts/build_diagrams_html.py` → RESULT: PASS 131/131, exit 0.

**Lesson**: Invariant cross-references must be checked against the numbered list in §5.3 at the time of writing, not assumed from memory.

## P-003: Concurrent owner eviction breaks per-cycle sharer equality (old A2.2, ruling B5)

**Symptom**: A BMC counterexample (depth 128) and a directed test both reach the same ordering: the owner of a line evicts while a forward to another tile is outstanding. The directory exits `DIR_FWD_WAIT` and commits a sharer set that still names the owner, although the owner has already released the line. The old A2.2 wording ("sharers equal the S-mask exactly, no stale bits") fails at that instant: `u_sva.a2_2` fails at step 48 with `dir_state=DIR_S, sharers=0001` while the named tile holds no S copy.

**Reproduction**: `tb_rtl_evidence/sby_k128/l1_dir/engine_0/trace.vcd` decoded by `/tmp/opencode/parse_trace.py` (fails at t = 470, trace ends #490); directed test `tb_rtl_evidence/directed_owner_evict/` (2 orderings); `grep -n "a2_2" tb_rtl_evidence/sby_k128/l1_dir/logfile.txt` → `failed assertion fml_l1_dir.u_sva.a2_2 at sva_l1_dir.sv:74.5-75.65 step 48`.

**Root cause**: Three-way VC reasoning: the owner's release `PUTS` travels on VC0, the requester's `UNBLOCK` on VC2, and no FIFO order relates messages on different virtual channels. The directory can absorb the `UNBLOCK` first, exit `DIR_FWD_WAIT`, and commit a sharer set that still includes the owner while the `PUTS` is in flight. The transient is inherent to an asynchronous release notification, not an RTL defect: the directory absorbs the `PUTS`, clears the bit and self-corrects, and data integrity is unaffected. The old A2.2 wording assumed instantaneous message delivery and is therefore unachievable per cycle.

**Resolution**: Ruling B5 (applied to the spec package; `white_papers/final/`): A2.2 becomes two clauses under one assertion ID — A2.2a "no missing bits" (strict: `DIR_S` ⟹ every tile holding the line in S has its bit set) and A2.2b "bounded extra bits" (a stale bit only while that tile's `PUTS`/`PUTM` is in flight, cleared within T = 64). The committed set on the `DIR_FWD_WAIT` exit excludes a tile that has already released the line (B5.3); the vector is a conservative superset, never a subset (B5.2); no RTL change for the Case-C bookkeeping lag (B5.4). Rejected alternatives: routing `PUTS` on VC1 (breaks invariant I2, VC = class) and adding `PUTACK` to S-state evictions (extra round trip, deadlock risk).

**Verification**: Directed test: 2 orderings, golden `TESTS=2 PASS=2` in `tb_rtl_evidence/directed_owner_evict/evidence/`. Negative control `dir_ctrl_mut.sv` (line 314 `sharers_d = sharers & ~(1 << req_tile)` drops a *missing* bit): `PASS=0 FAIL=2` with the fault present in the log (`A2_2A_FAIL t=24 missing=0001`) — the control asserts the fault is present, not that the symptom is absent. Depth-128 trace decode (T4.5): state path `DIR_I → MEM_WAIT(80) → DIR_E(260) → FWD_WAIT(270) → DIR_S(470) → INV_WAIT(480)`; exactly one forward (`FWD_GETS s0->d1 vc1` at t=280, target tile in `EI_A`, i.e. evicting, not mid-miss); **zero INV messages in the whole trace** — so for this trace the answer to the §12 item 12 question is "no hazard observed, transient only". Package gate 131/131, docs gate 47/47.

**Review finding (recorded with this entry)**: A2.2a is **vacuously true in a mid-miss window** — when no tile holds the line in S (every candidate tile mid-miss, `L1_IM_D`/`L1_SM_D`), both sides of the implication hold trivially, so sharer accuracy does not constrain the directory in that window. The related question — may the directory send an INV or FWD to a tile with an outstanding miss on the same line (Lemma L1)? — is **open as §12 item 12** and is not covered by B5. The K=64 BMC run with assertions live (Task 0) must report its evidence before B5 can be closed; B5 stays open until then.

**Lesson**: A per-cycle equality property over messages that cross clock/VC boundaries encodes a delivery assumption the hardware does not guarantee; state it one-sided (never a missing bit) and bound the other side by the message flight time.

## P-004: Concurrent-upgrade race sends a same-line INV to a mid-miss tile (ruling B6)

**Symptom**: The concurrent-upgrade race — two sharers of one line upgrade at the same time — makes the directory issue an INV to a tile that is itself mid-miss (`L1_SM_D`) on that line. §3.3 rule 6 and Lemma L1 (§4.6) both declared a same-line message impossible, so the §4.6 deadlock-freedom proof rested on a false premise. This answers §12 item 12's open question ("may the directory send an INV to a tile with an outstanding miss on the same line?") with **yes**.

**Reproduction**: `tb_rtl_evidence/directed_upgrade_race/` — Phase A: tile 1 `GETS` → `DIR_E` owner=1. Phase B: tile 0 `GETS` → `DIR_S`, sharers=0b11 (both S). Phase C: both stores issued in the same cycle → both S-store-hits send `GETM` → the directory pops one, enters `DIR_INV_WAIT`, and sends INV to the other sharer — which is in `L1_SM_D`. Golden log (`golden_run.log`): `B6_1 t=8 INV delivered to tile 0 in SM_D (mid-miss) dir_state=INV_WAIT`.

**Root cause**: The directory excludes only the *requester* (`req_tile`) from the INV sweep. In the race the second sharer has already sent its own `GETM` and is waiting in `SM_D`, so it receives a same-line INV while its miss is open. The old premise ("a same-line INV cannot occur") was false; the race is inherent to two concurrent upgrades.

**Resolution**: Ruling B6 (WP row AH): a same-line INV in `IS_D`/`IM_D`/`SM_D` **aborts the outstanding miss** — the L1 invalidates its copy, answers INVACK immediately, and re-issues the access once it holds the line again; deferral is forbidden (it deadlocks against the one-outstanding-transaction-per-bank directory). Lemma L1 restated to "no same-line message is *serviced*", with the abort as the single exception. RTL: `rtl/l1/l1_mesi_ctrl.sv` gains the abort path (same-state self-edge per Appendix A row 1007 — no new FSM state) plus the `abort_o` observability port (v4 Task 1). Formal harness: `env_unblk_installed` assumption (UNBLOCK from the requester implies its L1 is in `{S,E,M}` — the real L1 never sends UNBLOCK before DATA install; v4 Task 0).

**Verification**: v4 Task 0 — BMC K=64 with assertions live (32 assertions + 4 assumptions, live count 36 `$check`). v4 Task 3 — golden directed run: B6.1 (INV reaches the mid-miss tile, t=8), B6.2 (`abort_o` t=10, INVACK t=11). Negative control `l1_mesi_ctrl_defer_inv.sv` (same-name replacement that holds a same-line INV during a miss): B6.1 passes — the fault is present — and B6.2 fails with `DEFER-INV FAULT PRESENT`, i.e. the control asserts the fault is present, not that the symptom is absent. Lint 6/6.

**Follow-on finding (recorded with this entry)**: the same test shows B6.3 (both stores complete) **failing on golden RTL**: the directory stalls in `DIR_INV_WAIT` with `rxq` head = the second tile's `GETM` while the `INVACK` sits behind it (`RXQ cnt=2 head_msg=GETM`), because `DIR_INV_WAIT` pops only `INVACK`/`PUTS`/`PUTM`/`UNBLOCK` and the slice's rxq is arrival-ordered. WP §3.5 line 287 fixes VC arbitration **inside the router** (RESP > INV > FWD > REQ), but the directory controller's per-VC RX pop order is not specified, and the directed slice's round-robin merge does not model it. Escalated as a challenge in the v4 report §8 — not fixed here (a FAIL is data). **Resolved by ruling B7.1 — see P-005**: the per-VC receive path landed in v5, and the golden rerun completes (B6.3 both stores: tile1 t=28, tile0 t=61; B6.4 exactly one M).

**Lesson**: When a spec declares an event impossible, build the directed test that creates the event before trusting any proof that depends on it; and check that the testbench's interconnect model carries the ordering properties the real fabric has (per-VC priority), or the test will find the model's deadlock instead of the design's.

## P-005: Directory receive path was arrival-ordered — a queued GETM head-blocks the INVACK (ruling B7)

**Symptom**: With ruling B6's abort implemented, the directed upgrade-race test still stalls: the directory sits in `DIR_INV_WAIT` with the mailbox diagnostic `RXQ cnt=2 head_msg=GETM` — the second tile's `GETM` at the head, the `INVACK` behind it — while `DIR_INV_WAIT` pops only `INVACK`/`PUTS`/`PUTM`/`UNBLOCK`. Neither store completes and zero tiles end in M. The verification team's reference model reproduced the same state, independently confirming a deadlock witness rather than a transient stall.

**Reproduction**: `cd tb_rtl_evidence/directed_upgrade_race && make` on post-B6 RTL (v4): `B6_1 t=8` (INV to the mid-miss tile), `B6_2 abort t=10 / INVACK t=11`, then the stall — `RXQ rd=2 wr=0 cnt=2 head_msg=GETM inv_mask=0b0 pending_req=1`, `final_dir=INV_WAIT`, both L1s `SM_D` at timeout (v4 `golden_run.log`).

**Root cause**: A genuine specification gap: WP §3.5 fixed the class priority **RESP > INV > FWD > REQ inside the router** (§3.5 item 1) and said nothing about the **directory controller's receive path**, so a single arrival-ordered directory queue was specification-conformant as written — and deadlock-prone: while a transient is open the directory pops only the messages it accepts, so any request that arrived before the required response (here `GETM` ahead of `INVACK`) head-of-line blocks the message that must complete the transient.

**Resolution**: Ruling B7.1 (WP §3.5, ledger row AI): the home tile's receive path holds **one queue per VC** and pops them by the same class priority as the fabric, so a response is never head-of-line blocked behind an earlier request; the transient's own expected message class still wins within its transient (the FSM still pops only what it accepts, so `DIR_INV_WAIT` sees its `INVACK` first among acceptable messages). RTL: `rtl/directory/dir_ctrl.sv` — the single arrival-ordered mailbox becomes four per-VC queues (`rxq_* [4][RXQ_DEPTH]`, depth 4 each), push classified by `msg_to_vc()` at publish, and a fixed-priority combinational arbiter selects `h_vc` (RESP > INV > FWD > REQ); the FSM accept sets are unchanged and per-VC FIFO ordering (I4) holds inside each queue. Ruling B7.2 (completion/decline of the abandoned request) required no further change: the tile accepts the stale grant — the parked access is re-driven by the DATA-install path — so the directory's transient always exits. §12 item 13 (bounded progress under repeated aborts) was recorded **open** by B7 — ruling **B8** (§4.6 Lemma L2, FIFO re-issue ordering: a re-issued access is a new request, enqueued at the back) **closes** it.

**Verification**: v5 Task 3.6 — golden rerun after B7.1: B6.1 (t=8) and B6.2 (abort t=10, INVACK t=11) unchanged; **B6.3 now passes** — both stores complete within the 600-cycle window (tile1 t=28, tile0 t=61); **B6.4** exactly one M (`l1_0=M l1_1=I`, `final_dir=M sharers=1`); at the end all four VC queues are empty (`vc_cnt[REQ,FWD,RESP,INV]=[0,0,0,0]`). Negative control unchanged: the defer-INV mutant is still caught — B6.1 passes (fault present) and B6.2 fails `DEFER-INV FAULT PRESENT` (`mutant_run.log`). Surrounding gates after the mailbox change: lint 6/6, directed owner-evict 2/2, F2–F8 8/8, mutation matrix 9/9, package gate 133/133.

**Lesson**: a priority discipline stated for one component (the router) leaves every other component's ordering unspecified — and any component whose pop set depends on its state needs class-priority arbitration across its input queues, or a state-dependent pop set becomes a head-of-line deadlock.

## P-006: The Unauthorised Unconditional Pop Broke 11 Regression Suites — and the Driver Reported a False PASS

**Symptom**: after the first Phase D attempt added `pop = 1'b1` at the top of every directory state, eleven regression suites failed, yet the regression driver printed `REGRESSION: PASS`.

**Reproduction**: run the regression on the unauthorised RTL (`bda5d2e` / `c85e675`): `dir_array` 1/4, `dir_evict` 0/5, `l1_tile_mux joint` 3/4, `dfw_dup` 0/1, `b10_putm` 2/3, `owner_evict` 1/2, `upgrade_race` 0/1, `vc0_fifo` 0/1, `fml_l1_dir` 1/6, `joint_direct` 6/7, `joint_mem` 5/6, `f2_f8` 3/8.

**Root cause**: two independent faults. (1) The RTL fault: an unconditional pop consumes messages the FSM is not ready to act on — silent data consumption. (2) The harness fault: the driver captured the exit code of `grep` (the last command in its pipeline), not of `make`, so a green `grep` masked a failed build.

**Resolution**: the unconditional pop was reverted (`5679870`) and the authorised drop-on-arrival fix was implemented instead (ADR-002, `3e60bae`). The driver was rewritten to read each suite's `TESTS=` line and to report a failure when a suite's line is missing.

**Verification**: after the revert every suite returned to green (`dir_array` 4/4, `dir_evict` 5/5, `fml_l1_dir` 6/6, `f2_f8` 8/8, …), the authorised fix's own suite went red-first `** TESTS=4 PASS=1 FAIL=3 SKIP=0 **` → green `** TESTS=4 PASS=4 FAIL=0 SKIP=0 **`, and the 29-suite regression reported `REGRESSION: PASS` only when it was true.

**Lesson**: a green regression summary is a claim about the driver as much as about the design; capture the build's exit status, and never ship an RTL change that the ruling did not authorise.

## P-007: A Stale UNBLOCK Head-of-Line Blocked the Whole VC_RESP Mailbox

**Symptom**: in `DIR_E` (and `DIR_S`, `DIR_M`, `DIR_MEM_WAIT`, `DIR_FWD_WAIT`, `DIR_INV_WAIT`, `DIR_EVICT`) an incoming `MSG_UNBLOCK` was treated as "stale, no-op": it was enqueued but never popped. Because the pop arbitration is fixed-priority `RESP > INV > FWD > REQ`, the stale UNBLOCK occupied VC_RESP and blocked every other message on that VC; a later `DIR_MEM_WAIT` then waited forever for a matching UNBLOCK that could never be reached.

**Reproduction**: the committed bench could not even reach the wart — T1 deadlocked before injecting the stale UNBLOCK, T2 waited on `bank_rsp_rdata != 0` against an uninitialised mock memory, and T4 never set `test_pass`. The bench was corrected (`03b1529`) to drive the full grant protocol; against the unreworked RTL it then failed 3 of 4 tests.

**Root cause**: the directory had no notion of "this UNBLOCK is not a grant acknowledgement". A grant ack is only meaningful while a grant is outstanding (`DIR_MEM_WAIT`/`DIR_FWD_WAIT`/`DIR_INV_WAIT`) **and** from the requester of the line being granted; every other UNBLOCK is noise that must never enter the queue.

**Resolution**: `unblock_is_stale()` decides at the RX arrival point (`rtl/directory/dir_ctrl.sv`); the mailbox push is gated by `!rx_unblock_stale`, so the stale UNBLOCK never occupies VC_RESP. Drop on arrival: no state change, no bank write, no message emitted, no FSM pop. No port-list change.

**Verification**: `tb_rtl_evidence/directed_stale_unblock/` — red-first `** TESTS=4 PASS=1 FAIL=3 SKIP=0 **` against the unreworked RTL, green `** TESTS=4 PASS=4 FAIL=0 SKIP=0 **` after the fix; the 29-suite regression green; FROZEN 3/3; the gate 137/137.

**Lesson**: a queue that mixes "expected" and "unexpected" messages needs the expectation decided at the boundary, not at the consumer — a consumer that cannot pop a message must be prevented from receiving it.

## P-008: The DMA Tile's L1-lite Never Released an Evicted Line

**Symptom**: T5 of the F1 suite failed with `the evicted line was not released (dir state=2, owner=15) — the directory would still forward to the DMA tile that dropped the line`. The directory keeps tracking the DMA tile's copy (WP §3.11 sharer bit), so a line the L1-lite dropped must be released or the directory forwards to a tile that no longer holds it.

**Reproduction**: `make -C tb_rtl_evidence/directed_dma_write` against the pre-fix engine — `** TESTS=5 PASS=4 FAIL=1 SKIP=0 **`, with the T5 assertion quoted above.

**Root cause**: the two-slot TX push in the L1-lite advanced the write pointer with `tx_wr + 2'b1`, which is `+1`, not `+2`. The pointer therefore stayed one slot behind and the queued PUTS overwrote the slot that had just been written — the release was corrupted before it left the tile.

**Resolution**: the pointer arithmetic was corrected so the second slot is written without losing the first.

**Verification**: the same suite went green — `** TESTS=5 PASS=5 FAIL=0 SKIP=0 **` — and T5 now discriminates the release (it fails again if the release is removed, which was confirmed red-first before the fix).

**Lesson**: a two-slot queue written in one cycle is two independent writes; `x + 2'd1` is not `x + 2` in any width, and a pointer bug that still "works" for one entry hides until the second entry is pushed.

## P-009: The New DMA Mesh Tile Failed Four Lint Rules

**Symptom**: the standalone lint of the F2 modules reported `FAIL - 71/75`: a `DEFPARAM` (the `dma_tile` instance was parameterised with `defparam`), five `PINCONNECTEMPTY` (the engine's unused direct request/ack path was left unconnected), and two `WIDTHTRUNC` (`mesh_top`'s `len_mismatch` connection and the shim's body-flit counter).

**Reproduction**: `python3 /tmp/opencode/f52/lint_f2.py .` → `[FAIL] CR01 …`, `[FAIL] CR02 … disallowed: ['WIDTHTRUNC']`, `[FAIL] CR03 …`.

**Root cause**: three separate authoring errors. (1) Icarus 13 cannot parse a parameter override list for a module whose header carries an `import` declaration **and** more than one parameter, so `defparam` was used to work around the tool. (2) Unconnected instance pins were left empty instead of being tied to constants and sunk through the house `_unused_ok` pattern. (3) The DMA tile's `len_mismatch` was declared as a single bit while the CPU tile's is per-VC (`[NUM_VCS-1:0]`), and the shim's body-flit counter was 4 bits wide while the flit header's LEN field is 6 bits.

**Resolution**: the `defparam` trio became a legal parameter override list; the unused direct path now goes to named wires that the `_unused_ok` sink consumes; `len_mismatch` became per-VC in the DMA tile, matching the CPU tile; the counter became 6 bits.

**Verification**: `RESULT: PASS - 75/75 coding-rule checks passed`; the Verilator allow-list stayed UNUSEDSIGNAL/UNUSEDPARAM only (no widening); `iverilog -g2012 -DSYNTHESIS` on the 4×4 configuration exits 0.

**Lesson**: when a tool rejects the obvious syntax, find the legal form rather than reaching for a non-portable escape hatch, and keep a new module's ports type-identical to the module it replaces.

## P-010: The 4×4 Bench Asserted Three Wrong Expectations

**Symptom**: the F2 bench failed 5 of 5 tests against the first 4×4 implementation even though the implementation followed WP §3.6 and the router's own XY rule. Three of the failures were the bench's fault, not the RTL's.

**Reproduction**: `make -C tb_rtl_evidence/directed_mesh_4x4` against the pre-F2 RTL → `** TESTS=5 PASS=0 FAIL=5 SKIP=0 **`; the same failures persisted against the implementation until the expectations were corrected.

**Root cause**: (1) A hop was named by its **sender**; the router's credit-return pulse is registered on the tile that **captured** the flit, so the capture is observable at either end of a link. (2) The bench assumed the Y move came first; the router is XY = **X first**, so the DMA at (3,3) reaches tile 0 as 15 → 11 → 7 → 3 → 2 → 1 → 0, and the response VC carries both the DATA/ACK (home → DMA) and the DMA's UNBLOCK (DMA → home, along the request's route). (3) The bench assumed a DMA read invalidates the other sharers; WP §3.11 makes a DMA read a **GETS**, which does not invalidate.

**Resolution**: the three expectations were corrected in the bench and documented in its docstrings; the implementation was not changed for any of them. The invalidation sweep is exercised instead by a far writer's GETM, which invalidates T5, T10 and the DMA tile six hops away (the DMA answers with an INVACK).

**Verification**: `** TESTS=5 PASS=5 FAIL=0 SKIP=0 **` (T1 17360 ns, T2 5840 ns, T3 4140 ns, T4 10300 ns, T5 7070 ns), and the neighbouring suites stay green (`mesh_2x2` 5/5, `dma_4x4` 3/3, `dma_write` 5/5, `stale_unblock` 4/4, `cpu_tile` 4/4, `fpga_top` 5/5).

**Lesson**: when a red-first test fails against a spec-derived implementation, decide first **which** of the two is wrong — and never edit a spec-derived implementation to satisfy a hand-written expectation.


