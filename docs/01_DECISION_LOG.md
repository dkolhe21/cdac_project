# Architectural Decision Log (ADR)

> **Document Purpose**: Authoritative Architectural Decision Record (ADR) capturing formal protocol rulings, microarchitectural adjudications, and implementation contracts.  
> **Writing Standard**: Formatted with explicit adherence to ~80% ASD-STE100 (Simplified Technical English) language standards — direct active verbs, restricted synonym usage, unambiguous criteria, and strict clause brevity.

## Rulings

| ID | Topic | Ruling | Contested | Resolved by |
|---|---|---|---|---|
| B1 | Age-escape threshold | 5 rounds; bound 5+3+5=13; port-granular arbiter | No | Supervisor 2026-11-04 |
| B2 | Conflict eviction | Victim released before miss on VC0; sub-step of miss transient | No | Supervisor 2026-11-04 |
| B4 | DMA scope | 2×2 has 4 CPU tiles, 0 DMA; DMA is 4×4 sim-only Week-8 gated | No | Supervisor 2026-11-04 |
| B5 | Sharer accuracy (A2.2) | A2.2 becomes two clauses under one ID: **a** — no missing bits (strict, never relaxed); **b** — extra bits allowed only while `PUTS`/`PUTM` is in flight, cleared within T = 64. Sharer vector is a conservative **superset**, never a subset. On `DIR_FWD_WAIT → DIR_S` the committed set excludes an already-released tile. **No RTL change** for the Case-C bookkeeping lag. **B5 is NOT closed** (§12 item 12 open; needs live K=64 BMC + mid-miss directed test) | No | Specification owner (MCode) 2026-11-06 — full text in `docs/RULINGS_B5.md` |
| B6 | Same-line INV during an outstanding miss | A same-line INV in `IS_D`/`IM_D`/`SM_D` **aborts the outstanding miss**: the L1 invalidates its copy, answers INVACK immediately, and re-issues the access. Deferral is forbidden (it deadlocks the one-outstanding-transaction-per-bank directory). Lemma L1 restated; the formal harness may not drive UNBLOCK before the requester installed the data. §12 item 12 closed | No | Specification owner (MCode) 2026-11-07 — row AH in WP §13 |
| B7 | Directory receive-path ordering (per-VC) | The home tile's receive path holds **one queue per VC** and pops them by the fabric's class priority **RESP > INV > FWD > REQ**, so a response is never head-of-line blocked behind a request that arrived earlier. An aborted access is **completed or re-issued**: the tile may accept the stale grant (install + UNBLOCK) or decline it, but the directory's transient must always exit and a declining tile is never recorded as owner. §12 item 13 (bounded progress under repeated aborts) recorded **open** by B7 — **closed by ruling B8** (see below) | **Yes — `dir_ctrl.sv` per-VC RX mailbox** | Specification owner (MCode) 2026-11-07 — row AI in WP §13 |
| B8 | FIFO re-issue ordering (bounded progress) | A re-issued access is a **new request**: it is transmitted like any other request and enqueued at the **back** of the directory's request queue for that line (FIFO within VC0, invariant I4) — it never re-enters at the head. Lemma L2 (§4.6): the directory serves a line's requests in FIFO order, so the request it services is the oldest pending one; the invalidation sweep targets the other, younger sharers — therefore the oldest pending request is never invalidated by a concurrent upgrade and always completes, and each round retires at least one pending request. No backoff, ticket or ageing mechanism is required. §12 item 13 **closed** | No — spec clarification of the ordering the spec already implied | Specification owner (MCode) 2026-11-07 — row AJ in WP §13 |
| R2 | Bank arbiter order | **Closed by ruling B9** (WP §13 row AK): per-source FIFOs of depth 4 with round-robin selection across sources; the `BANK_ARB_TAP_FIRST` priority parameter is **removed**. No source is preferentially served, including the tap. The implementation is `rtl/l2/l2_ctrl.sv` (`rr_ptr` round-robin over `ARB_L1`/`ARB_REMOTE`/`ARB_TAP`) | Yes — provisional in R2 | Specification owner — WP §13 row AK; implemented in `rtl/l2/l2_ctrl.sv` |
| R3 | L2 bank port shape | Frozen per `tile_pkg.sv`: req {valid, is_write, addr, wdata, wstrb, source_sel}, rsp {valid, rdata, rstrb, rlast}, status {dtr_busy}. source_sel enum {TAP, REMOTE, L1} is the R2 input. **Implemented** — the bank and its controller are landed and the port has not changed since the freeze. | No | 2026-11-05 (freeze) — implemented in step 3.2 / `rtl/l2/l2_bank.sv`, `rtl/l2/l2_ctrl.sv` |
| R4 | cocotb major version | Pinned to 2.1.0 (installed via pipx; iverilog 13.0). Consequence: `dut.<sig>.value` returns LogicArray (not int); Timer signature; no `cocotb.binary`. Future tests must match 2.x. Revisit only if cocotb upgrade re-runs tb/smoke green. | No | 2026-11-04 |
| R5 | Formal scope: NIC backpressure | **Closed at the harness level** (step 5.2, 2026-12-06): the stand-in `assume(!dir_oflow)` is **removed**. The harness now computes the real per-VC credit of WP §3.5 (`cred[v] = 4 − mailbox occupancy − message in flight`) and the mailbox overrun is an **assert** (`env_no_dir_oflow`), not an assumption. The formal re-run of the declared 38-cell set is **deferred to the college machine** (no `sby`/`yosys`/`boolector` on this host). | Yes — provisional | Closed — WP §3.5 credit rule implemented in `tb_rtl_evidence/sby_k64/fml_l1_dir.sv` |
| B9 | L2 bank arbitration policy | Per-source FIFOs of depth 4 with round-robin selection across sources; the `BANK_ARB_TAP_FIRST` priority parameter is removed; no source is preferentially served, including the tap. The 4×4 build may re-introduce the parameter only by re-opening this ruling. | Yes — the priority was a starvation path for CPU-tile requests under sustained tap load | Specification owner — WP §13 row AK |
| B10 | Valid-bit semantics on bank writes | `Valid` is set on every bank write that allocates or fills a line (memory fill, DATAFWD write, PUTM write). `Valid` is cleared **only** when the line leaves the bank, i.e. on the `DIR_EVICT` completion path. An owner PUTM in `DIR_E`/`DIR_M` writes dirty data into the bank and transitions to `DIR_I`, but the line remains resident — `Valid` stays 1. | Yes — the earlier implementation cleared `Valid` on the owner PUTM and produced stale data on the next fill to that set | Specification owner — WP §13 row AL |
| D1 | A2.4 / A2.7 wording | A2.4: `DIR_I` ⟹ sharers = 0; valid = 1 after an owner PUTM in `DIR_E`/`DIR_M` (B10), cleared only on `DIR_EVICT`. A2.7: every `DIR_*_WAIT` entry ⟹ valid = 1 and `DTR.pending_op ≠ NONE` — no change, already correct. | Yes — B10 supersedes the old "DIR_I ⟹ sharers = 0 and valid = 0" wording | Specification owner — WP §13 row AM |
| D3 | Age-escape threshold | 5 rounds; the derived fairness bound is 5 + 3 + 5 = 13 rounds. | No | Specification owner — WP §13 row AN |

## Adjudication Ledger — Row AG (verbatim copy from WP §13)

*Quoted verbatim from `white_papers/final/FINAL_whitepaper_v3.0.md` §13 (row `| **AG** |`). Both copies are edited together or not at all, so they cannot drift.*

> | # | Contested point | Q | M | X | G | E | D | **Ruling (v3.0)** | Deciding basis |
> |---|---|---|---|---|---|---|---|---|---|
> | **AG** | Sharer accuracy under a concurrent owner eviction (ruling B5) | — | — | — | — | — | — | **A2.2 restated as two clauses under one assertion ID: A2.2a “no missing bits” (strict — every tile holding the line in S has its bit set) and A2.2b “bounded extra bits” (a stale bit is permitted only while that tile's release notification is in flight, and must clear within *T* = 64 cycles). The committed sharer set on the DIR_FWD_WAIT exit excludes a tile that has already released the line. The directory's sharer vector is a conservative superset of the actual holders, never a subset. **No RTL change is required for the Case-C bookkeeping lag**; the K = 64 BMC run with assertions live, and a directed test of the depth-128 trace scenario, must confirm that before B5 is closed (§12 item 12)** | Ruling B5: the verification team reproduced — by directed test and by a BMC counterexample — the case where the owner evicts while a forward is outstanding. The owner's PUTS travels on VC0 and the requester's UNBLOCK on VC2, and no FIFO order relates them, so the directory may exit DIR_FWD_WAIT while a sharer bit still names a tile that has already released. That transient is inherent to an asynchronous release notification, not an RTL defect: the directory absorbs the PUTS, clears the bit and self-corrects, and data integrity is unaffected. The previous wording (“sharers equal the S-mask exactly, no stale bits”) assumed instantaneous message delivery and is therefore unachievable per cycle. The correct restatement is one-sided: the missing-bit direction, which is what prevents two writers on one line, stays strict, and the extra-bit direction is bounded by the release flight time. Rejected: routing PUTS on VC1 (breaks invariant I2, VC = class) and adding PUTACK to S-state evictions (extra round trip, deadlock risk). |

## Adjudication Ledger — Row AH (verbatim copy from WP §13)

*Quoted verbatim from `white_papers/final/FINAL_whitepaper_v3.0.md` §13 (row `| **AH** |`). Both copies are edited together or not at all, so they cannot drift.*

> | # | Contested point | Q | M | X | G | E | D | **Ruling (v3.0)** | Deciding basis |
> |---|---|---|---|---|---|---|---|---|---|
> | **AH** | Same-line INV during an outstanding miss (ruling B6) | — | — | — | — | — | — | **A same-line INV aborts the L1's outstanding miss: the L1 invalidates its copy, answers INVACK immediately, and re-issues the access. Deferral is forbidden — it deadlocks against the one-outstanding-transaction-per-bank directory. Lemma L1 is restated from "no same-line message" to "no same-line message is serviced", with the abort as the single exception** | Ruling B6: the verification team's directed test of the concurrent-upgrade race found the directory issuing an INV to a tile in `L1_SM_D` on the same line — a case §3.3 rule 6 and Lemma L1 (§4.6) both declared impossible, so the §4.6 deadlock-freedom proof rested on a false premise. The fix is in the protocol, not in the assertion set: the abort path is the standard MESI resolution and costs no extra message. The formal harness must also be constrained: it may not drive an UNBLOCK from a requester that has not installed the data (the real L1 never does), which was the cause of the depth-128 counterexample. |

## Adjudication Ledger — Row AI (verbatim copy from WP §13)

*Quoted verbatim from `white_papers/final/FINAL_whitepaper_v3.0.md` §13 (row `| **AI** |`). Both copies are edited together or not at all, so they cannot drift.*

> | # | Contested point | Q | M | X | G | E | D | **Ruling (v3.0)** | Deciding basis |
> |---|---|---|---|---|---|---|---|---|---|
> | **AI** | Directory receive-path ordering and the completion of an aborted access (ruling B7) | — | — | — | — | — | — | **The home tile's receive path holds one queue per VC and pops them by the same class priority as the fabric (RESP > INV > FWD > REQ), so a response is never head-of-line blocked behind a request. An aborted access is completed or re-issued: the tile may accept the stale grant (installing the line and sending UNBLOCK) or decline it, but the directory's transient must always exit and the directory must never record a declining tile as the owner** | Ruling B7: with the B6 abort implemented, the directed upgrade-race test still stalled — the directory sat in `DIR_INV_WAIT` with `RXQ cnt=2 head_msg=GETM` and the `INVACK` behind it. The WP fixed VC priority only inside the router (§3.5 item 1), so a single arrival-ordered directory queue was specification-conformant and deadlocked: the directory pops only `INVACK`/`PUTS`/`PUTM`/`UNBLOCK` while a transient is open, so a queued `GETM` blocks the invalidation that must complete it. Two changes close it: the per-VC receive order (which makes the `INVACK` reachable) and the explicit completion/decline rule for the abandoned request (which keeps the directory's state consistent with what the tile actually holds). |

## Adjudication Ledger — Row AJ (verbatim copy from WP §13)

*Quoted verbatim from `white_papers/final/FINAL_whitepaper_v3.0.md` §13 (row `| **AJ** |`). Both copies are edited together or not at all, so they cannot drift.*

> | # | Contested point | Q | M | X | G | E | D | **Ruling (v3.0)** | Deciding basis |
> |---|---|---|---|---|---|---|---|---|---|
> | **AJ** | Bounded progress under repeated upgrade-race aborts (ruling B8) | — | — | — | — | — | — | **An aborted access re-issues as a new request and is enqueued at the BACK of the directory's request queue for that line (FIFO within VC0, invariant I4). The oldest pending request for a line is never invalidated by a concurrent upgrade, so it completes; each round retires at least one pending request. Lemma L2 states the bound. No backoff, ticket or ageing mechanism is required** | Ruling B8: the verification team re-raised the livelock challenge (two tiles aborting each other's upgrade in turn, unboundedly). The specification already implied the answer but never stated it — a re-issued access is a new request, so it enters the queue at the back rather than the head. Stating that makes the oldest pending request immune to concurrent invalidation, which bounds progress directly. The challenge is therefore **closed as a spec clarification**, not as a new protocol mechanism. |

### B8.1 (re-issue ordering) — RTL status: NOT RTL-VERIFIED

The current RTL implements the accept path only (B7.2 permits accept or decline), so the B6 abort does not re-transmit and no RTL behaviour depends on the re-issue ordering rule. The rule is verified in the transaction-level reference model (Mut-08, killed) and, after R3, by the three-tile directed case. Implement the decline path to close this at RTL level; tracked as an open item.

**Coverage note (v7 Task R3).** The three-tile directed case (`tb_rtl_evidence/directed_vc0_fifo/`) exercises the mechanism B8.1 depends on — the per-VC FIFO ordering (I4) of the directory's request queue — with the minimum setup that makes it observable: tile0 GETs the line, the directory is busy in `DIR_MEM_WAIT`, and tiles 1 and 2 GET the same line while it is busy, so **two pending REQs for the same line sit on VC0 at once** (proved from the queue pointers: `cnt=2 rd=1 wr=3`). The head-insertion mutant (MUT-D) is then killed by the **ordering detector** — arrival `[1,2]` but served `[2,1]` — while the line still completes (`sharers=0b111`, all three L1s in `L1_S`), so the kill is the ordering property itself and not a stall. The two-tile upgrade-race case could not show this: with one outstanding request per tile, VC0 never holds two same-line REQs at once. The mutation matrix is now 5 columns, **20/20 derived from the matrix**; the old two-tile case is kept as a regression.

This does **not** change B8's status as a *specification* ruling (it closes §12 item 13 on paper). It records that the property is **not yet verified at RTL level**, because the re-issue it constrains does not exist in the RTL. The decline path is the missing piece; tracked as an open item.

## Contested Decisions

Every contested point of the RTL pass, with the candidate set and the ruling. The rulings below
were given by the supervisor or derived from the specification; they are not restated anywhere else.

| ID | Contested point | Candidates considered | Ruling | Status |
|---|---|---|---|---|
| C-01 | How to stop a stale UNBLOCK from blocking the VC_RESP mailbox (Phase D) | (a) drop the stale UNBLOCK on arrival; (b) an unconditional pop at the top of every directory state; (c) a third mechanism | **(a) drop on arrival** — the stale UNBLOCK never enters the RX mailbox. (b) was implemented first, broke 11 regression suites, and was reverted (`5679870`); the ruling authorised neither it nor any third option. | Closed — `3e60bae` |
| C-02 | How the directory serves the DMA (Phase F1) | (a) add DMA-specific ports and directory states; (b) reuse the GETM path and add only the DMA payload/ack codes | **(b)** — a `DMA_WRITE` is serviced exactly as a GETM (`POP_DMA`), with no new `dir_ctrl` ports and no new directory state. The directory answers `MSG_DMA_ACK`; the owner's write-back reaches the bank before the DMA's inline data. | Closed — `05b083a` |
| C-03 | How the DMA tile joins the mesh (Phase F2) | (a) change `mesh_top`'s port list to add a DMA master port; (b) keep the port list and multiplex the DMA's register port onto the last slot | **(b)** — the port list is unchanged (the committed 2×2 bench and the FPGA build are untouched); `mesh_top` gained a `DMA_EN` parameter (1 only for N = 4) and the DMA's **register** port is the tile-local master port, because the DMA has no core. | Closed — `48d741c` |
| C-04 | The 4×4 corner tie-off table's coordinate labels | (a) treat the labels as normative and change the coordinate rule; (b) treat the coordinate rule as normative and read the labels as transposed | **(b)** — the supervisor's 4×4 table lists the corners in {Y,X} order while the port assignments follow `4X+Y`; implemented by coordinates (T12 = (3,0), its N peer is T13), so WP §3.6's own 4×4 reading is reproduced exactly. This is **not** a WP conflict. | Closed — `48d741c` |
| C-05 | Whether a DMA read invalidates the other sharers (Phase F2 bench T4) | (a) a DMA read is a GETM; (b) a DMA read is a GETS | **(b)** — WP §3.11 makes the DMA a coherence *consumer*: a read is a GETS and leaves the other sharers in S. The invalidation sweep is exercised by a far writer's GETM, which invalidates T5, T10 and the DMA tile six hops away. The first bench expectation was wrong; the bench was corrected, not the RTL. | Closed — `48d741c` |
| C-06 | Whether the age-escape threshold and the bank-arbiter order need a ruling | — | **D3** fixed the age-escape threshold at 5 rounds (bound 13); **B9** removed the `BANK_ARB_TAP_FIRST` priority in favour of per-source FIFOs with round-robin selection. Both are recorded in the Rulings table above. | Closed |

## ADR-001: Baseline Unified Specification & Corrected Module Build Order
- **Date:** 2026-11-04
- **Status:** Accepted (build order extended as the modules landed; see `docs/BUILD_ORDER.csv`)
- **Context:** Correcting scope creep from old attached single-core SoC artifacts (`Build Order cf8a8428393d.md` / `Flat Table Database 2766ea9dcf5c.csv`). Establishing verified coherence-only fabric tree.
- **Decision:** 
  1. Processor core RTL is strictly **out of scope** (WP §1.2 line 49). Stimulus via testbench / on-board JTAG bridge.
  2. Implement in corrected dependency order: `tile_pkg` -> `l2_bank` -> `l2_ctrl` -> `l1_mesi_ctrl` + `dir_ctrl` (co-landed) -> `nic` -> `router` -> `mem_tap` -> `intra_tile_mux` -> `home_decode` -> `cpu_tile` -> `mesh_top` -> `dma_tile` + `dma_mesh_tile` -> `fpga_mem` -> `fpga_top`. Sixteen modules are landed; the table in `docs/00_ARCHITECTURE.md` is the map.
  3. DMA Tile (`dma_tile.sv`, `dma_mesh_tile.sv`) is strictly gated on Week 8 in 4×4 simulation only; 0 DMA tiles in 2×2 FPGA build (Ruling B4).
  4. Four-Item Green Criterion enforced per module: RTL clean lint/test + SVA BMC K=64 + TLM reference model zero mismatch + **137/137** `verify_patch_set.py` pass.

## ADR-002: A Stale UNBLOCK Is Dropped on Arrival (Phase D)
- **Date:** 2026-12-06
- **Status:** Accepted — implemented in `3e60bae`; `rtl/directory/dir_ctrl.sv` was unfrozen for it by explicit supervisor authorisation (the hash in `rtl/FROZEN.md5` was bumped in the same commit).
- **Context:** In `DIR_E`/`DIR_S`/`DIR_M`/`DIR_MEM_WAIT`/`DIR_FWD_WAIT`/`DIR_INV_WAIT`/`DIR_EVICT` an incoming `MSG_UNBLOCK` was enqueued but never popped. The pop arbitration is fixed-priority `RESP > INV > FWD > REQ`, so a stale UNBLOCK stuck in VC_RESP blocked every other VC and a later `DIR_MEM_WAIT` waited forever.
- **Decision:** A UNBLOCK is a grant acknowledgement **only while a grant is outstanding** (`DIR_MEM_WAIT`/`DIR_FWD_WAIT`/`DIR_INV_WAIT`) **and** it comes from the requester of the line being granted. Any other UNBLOCK is **dropped at arrival** and never occupies the RX mailbox: no state change, no bank write, no message emitted, no FSM pop. No port-list change (the ruling's stop condition was not triggered).
- **Rejected:** the unconditional pop (`bda5d2e`/`c85e675`) — it consumes messages the FSM is not ready to act on and broke 11 regression suites; reverted in `5679870`.
- **Constrains:** `docs/00_ARCHITECTURE.md` (directory), `docs/02_PROBLEM_LOG.md` (P-006, P-007), `docs/06_VERIFICATION_PLAN.md` (§5).
- **Verification:** `tb_rtl_evidence/directed_stale_unblock/` — red-first `** TESTS=4 PASS=1 FAIL=3 SKIP=0 **`, green `** TESTS=4 PASS=4 FAIL=0 SKIP=0 **`; the 29-suite regression green.

## ADR-003: The DMA Is Served as a GETM by the Existing Directory Path (Phase F1)
- **Date:** 2026-12-07 (commit `05b083a`, committed 2026-12-07 00:08)
- **Status:** Accepted — `rtl/directory/dir_ctrl.sv` was unfrozen a second time, by explicit supervisor authorisation; hash `8a07fbdcdcc073920aec74455911a7fc`.
- **Context:** WP §3.11 requires the directories of the other tiles to track the DMA tile's copies exactly as they track an ordinary cache. The directory had no service for the DMA's message.
- **Decision:**
  1. A `DMA_WRITE` is serviced **exactly as a GETM**: the directory accepts it through the existing `POP_DMA` acceptance points, adds no new port and no new directory state, and answers `MSG_DMA_ACK`.
  2. **Ordering:** in `DIR_FWD_WAIT` the owner's `DATAFWD`/`PUTM` write-back is committed to the bank **before** the DMA's inline data.
  3. A DMA **read** is a GETS through the DMA tile's own L1-lite (2 sets × 2 ways, clean only); it does not invalidate the other sharers.
  4. After a DMA write the DMA tile keeps **no copy**. The L1-lite **releases** an evicted line with a PUTS, because the directory tracks the DMA tile's copy (WP §3.11 sharer bit); the release travels in the same issue cycle as the UNBLOCK.
- **Constrains:** `docs/00_ARCHITECTURE.md` (the DMA tile section), `docs/02_PROBLEM_LOG.md` (P-008), `docs/06_VERIFICATION_PLAN.md` (§6).
- **Verification:** `tb_rtl_evidence/directed_dma_write/` — red-first `** TESTS=4 PASS=0 FAIL=4 SKIP=0 **`, green `** TESTS=5 PASS=5 FAIL=0 SKIP=0 **`; `tb_rtl_evidence/directed_dma_4x4/` 3/3; the 30-suite regression green.

## ADR-004: The Mesh Is Generalised by Coordinates, and the DMA Is the 16th Slot (Phase F2)
- **Date:** 2026-12-07 (commit `48d741c`)
- **Status:** Accepted
- **Context:** The 2×2 `mesh_top` carried a hand-written four-entry peer table. WP §3.6 fixes the mapping as `TILE_ID = N·X + Y` with the N port at +Y, S at −Y, E at +X and W at −X; the 4×4 configuration must reproduce it and host the DMA tile.
- **Decision:**
  1. `mesh_top` derives every peer from the coordinate rule. The formula reproduces the normative 2×2 corner table exactly, so the committed 2×2 bench and the FPGA build need **no** change; the tripwire `A_MESH_2X2` becomes `A_MESH_N` (N ≠ 2 and N ≠ 4 is an error).
  2. The **port list is unchanged**. The DMA's tile-local master port is its **register** port, multiplexed onto the last slot; `mesh_top` gained the parameter `DMA_EN` (1 only for N = 4).
  3. The DMA is the **16th** slot of the 4×4 (WP §3.11): 15 CPU tiles + 1 DMA tile = 15 L2 banks; the DMA slot's home code is reserved/unmapped.
  4. `cpu_tile` enables the directory's DMA service with `dir_ctrl #(.DMA_EN(N == 4))`, so the 2×2 build keeps the service unreachable (which `dir_ctrl`'s `A_B4_NO_DMA_2X2` asserts).
- **Constrains:** `docs/00_ARCHITECTURE.md` (mesh geometry, the DMA tile), `docs/02_PROBLEM_LOG.md` (P-009, P-010), `docs/06_VERIFICATION_PLAN.md` (§7).
- **Verification:** `tb_rtl_evidence/directed_mesh_4x4/` — red-first `** TESTS=5 PASS=0 FAIL=5 SKIP=0 **`, green `** TESTS=5 PASS=5 FAIL=0 SKIP=0 **`; the 31-suite regression green in the working tree and in a clean `git archive HEAD`.

