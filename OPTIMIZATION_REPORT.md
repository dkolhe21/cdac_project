# OPTIMIZATION REPORT
## Fitting the 2×2 cache-coherent mesh fabric on the ZedBoard XC7Z020

| | |
|---|---|
| **Date** | 2026-12-09 |
| **Round** | Data collection and decision making (no RTL changed) |
| **Baseline measured** | `synth_util_all.rpt`, `synth_util_hier.rpt`, `syn/fpga/reports/timing.rpt`, `SYNTHESIS_NOTES.md`, `AUDIT_RTL_TB_SYNTH.md` |
| **Target** | AMD ZedBoard, **XC7Z020-CLG484-1**, 100 MHz, 2×2 mesh (4 CPU tiles) |
| **Spec budget** | WP §6.1: ≤ 20,000 LUT (target) / ≤ 40,000 (ceiling); ≤ 25 k FF (target); BRAM36 28 (target) / 80 (ceiling); DSP 0 |

---

## 0. Executive summary

**The design does not fit, and it is not close.**

| Resource | Used | Available | WP target | Verdict |
|---|---|---|---|---|
| Slice LUTs | **280,230** | 53,200 | ≤ 20,000 | **526.75 %** of device · 14.0× the target |
| Slice Registers | **344,853** | 106,400 | ≤ 25,000 | **324.11 %** of device |
| Block RAM | 30 | 140 | 28 (target) / 80 (ceiling) | PASS |
| LUTRAM | **0** | 17,400 | — | **nothing mapped to distributed RAM** |
| SRL | **0** | — | — | **no FIFO mapped to shift registers** |
| DSP | 0 | 220 | 0 | PASS |
| WNS @ 100 MHz | −108.98 ns (2025.1) / −111.77 ns (2026.1) | ≥ 0 | ≥ 0 | **FAIL (~8 MHz)** |

**Why it is this big.** The fabric is not capacity-limited, it is *mapping*-limited. Every storage
array is built from flip-flops with asynchronous resets, so nothing can infer to the 17,400 LUTRAMs or
the 140 BRAMs the device has idle. 64-byte cache lines are replicated as full 512-bit line buffers at
every hop (L1, directory mailbox, L2 queues, adapter queues, mux, router), and deep flop arrays are
read through very wide mux trees. The four hot modules are `dir_ctrl` (85 k LUT), `intra_tile_mux`
(54 k LUT / 104 k FF), `l1_mesi_ctrl` (45 k LUT) and `l2_ctrl`+`l2_bank` (39 k LUT / 90 k FF).

**Decision-grade conclusion.**

1. The behavior-identical program (Group A: payload arrays out of the reset, mapped to LUTRAM)
   removes essentially all of the flop storage and roughly a fifth of the LUTs, but leaves the design
   at an estimated **167–237 k LUTs** (point ≈ 206 k) — still 3–5× the device.
2. Adding every WP-sanctioned fallback (associativity/sets, LUTRAM tag arrays, pipelining) plus the
   structural rewrites in this report lands at an estimated **69–186 k LUTs** (point ≈ 136 k). Even the
   optimistic end does not fit. **2×2 cannot be fitted by tuning.**
3. Fitting requires a **lean rewrite** of the tile micro-architecture, estimated at **8–14 k LUT per
   tile**. That gives **32–56 k LUTs for 2×2** (fits the device only in the good case), **16–28 k for a
   2-populated-tile prototype** (fits comfortably), and **8–14 k for a 1×1 bring-up** (meets the 20 k
   target).
4. Timing is a separate problem: the worst path is a 136-level path inside `dir_ctrl`. It needs
   pipelining regardless of area. A design that fits but runs at 8 MHz is not a prototype.

**Recommendation.** Do Group 0 + Group A immediately (pure wins, required anyway), then the
directory/mux/router rewrite with pipelining (Groups B3, C4–C6), and gate the final choice:
if the 2×2 build is > 45 k LUTs after the rewrite, bring up a reduced prototype on the board and keep
2×2 / 4×4 as the simulation configurations. Details in §8.

---

## 1. Evidence base and method

### 1.1 Sources read for this report

- **RTL:** the 2×2 build set in full (`tile_pkg`, `l1_mesi_ctrl`, `l2_bank`, `l2_ctrl`, `l2_mem_adapter`,
  `dir_ctrl`, `router`, `nic`, `intra_tile_mux`, `home_decode`, `cpu_tile`, `mesh_top`, `fpga_mem`,
  `fpga_top`, `mem_tap`); the two gated DMA modules (`dma_tile`, `dma_mesh_tile`) reviewed for scope
  only — they are not instantiated in the 2×2 build and contribute no area here.
- **Specification:** `white_papers/final/FINAL_whitepaper_v3.0.md` (§3.x, §6.1, §13),
  `white_papers/final/SPEC_SHEET.md`, `docs/00_ARCHITECTURE.md`, `docs/07_PHYSICAL_DESIGN.md`,
  `docs/01_DECISION_LOG.md`, `docs/02_PROBLEM_LOG.md`, `docs/04_TECH_STACK.md`.
- **Measurements:** `synth_util_all.rpt`, `synth_util_hier.rpt`, `syn/fpga/reports/timing.rpt`,
  `syn/fpga/SYNTHESIS_NOTES.md`, `AUDIT_RTL_TB_SYNTH.md`, `audit_run/reports/timing.rpt`.

### 1.2 Estimation method (and its honesty clause)

LUT/FF savings are estimated from (a) the exact bit width and port count of each structure in the RTL,
(b) the measured per-module LUT/FF totals as a sanity anchor, (c) the XC7Z020 mapping rules (a
`RAM64X1` LUTRAM is one LUT6 holding 64 bits; a `RAMB36` is 36 Kb; a 4:1 mux of one bit is one LUT6,
a 16:1 mux is ~4 LUT6 + F7/F8), and (d) AMD UG901 inference rules (§11).

**Every LUT number in this report is an estimate with roughly ±40 % uncertainty.** The per-module
measured totals are exact; the per-item deltas are not. The report's conclusions are deliberately
chosen to hold across the whole uncertainty band. Each stage must be re-synthesized and the estimate
replaced with the measured number before the next decision.

### 1.3 Terminology

| Term | Meaning |
|---|---|
| LUT / LUT6 | 6-input look-up table (the XC7Z020 has 53,200) |
| LUTRAM | LUT used as distributed RAM; `RAM64X1` = 1 LUT6 = 64 bits (17,400 LUTs max) |
| SRL | shift-register LUT (`SRL16E`/`SRL32E`) for FIFOs |
| BRAM36 | 36 Kb block RAM (`RAMB36E1`), 140 available |
| Line | one 64-byte cache line = 512 bits = 8 flits of 64 bits |
| 2×2 | the committed FPGA configuration: 4 CPU tiles, N = 2 |

---

## 2. Baseline

### 2.1 Device

`xc7z020clg484-1` (ZedBoard): 53,200 LUT, 106,400 FF, 140 BRAM36, 220 DSP, 17,400 LUTRAM.

### 2.2 Utilisation (Vivado 2025.1 synthesis, `synth_util_all.rpt`)

| Site type | Used | Available | Util % |
|---|---|---|---|
| Slice LUTs (all logic) | 280,230 | 53,200 | 526.75 |
| LUT as Memory | 0 | 17,400 | 0.00 |
| Slice Registers (all FF) | 344,853 | 106,400 | 324.11 |
| F7 muxes | 20,756 | 26,600 | 78.03 |
| F8 muxes | 1,346 | 13,300 | 10.12 |
| Block RAM tile | 30 | 140 | 21.43 |
| DSPs | 0 | 220 | 0.00 |

Primitive mix: `FDRE` 221,280 · `FDCE` 123,407 · `FDPE` 166 · `LUT6` 184,748 · `LUT4` 47,699 ·
`LUT5` 40,335 · `LUT3` 15,798 · `LUT2` 6,938 · `LUT1` 262 · `MUXF7` 20,756 · `MUXF8` 1,346 ·
`CARRY4` 613 · `RAMB36E1` 28 · `RAMB18E1` 4.

The F7/F8 count and the LUT4/LUT5 mix are the fingerprint of wide mux trees over flop arrays. The
`FDCE` count (123 k, async-clear flops) is the fingerprint of the reset-on-everything style that
blocks memory inference.

### 2.3 Hierarchy (summed over the four tiles, `utilization_hier_depth3.rpt`)

Vivado attributes shared logic to the first instance (tile 0's L1 shows 43,562 LUTs while tiles 1–3
show ~500 each), so **only the sums are meaningful**, not the per-instance rows.

| Module | LUTs | Share | FFs | Share |
|---|---|---|---|---|
| `dir_ctrl` | 85,043 | 30.7 % | 57,852 | 16.8 % |
| `intra_tile_mux` | 53,721 | 19.4 % | 104,490 | 30.3 % |
| `l1_mesi_ctrl` | 45,257 | 16.3 % | 13,555 | 3.9 % |
| `l2_ctrl` (owns `l2_bank`) | 38,663 | 13.9 % | 90,170 | 26.2 % |
| `router` | 35,786 | 12.9 % | 36,440 | 10.6 % |
| `l2_mem_adapter` | 12,365 | 4.5 % | 30,315 | 8.8 % |
| `nic` | 3,328 | 1.2 % | 6,512 | 1.9 % |
| `cpu_tile` glue | 1,852 | 0.7 % | 4,344 | 1.3 % |
| `fpga_mem` | 1,296 | 0.5 % | 1,028 | 0.3 % |
| `fpga_top` glue | 13 | 0.0 % | 68 | 0.0 % |
| **Total** | **277,324** | 100 % | **344,774** | 100 % |

### 2.4 Timing

Worst path (both committed and local runs, in `dir_ctrl`):

```
u_dir/ent_age_reg[1][0]/C  ->  u_dir/evict_sub_reg[0]/D
136 logic levels (LUT2=1 LUT3=3 LUT4=7 LUT5=15 LUT6=102 MUXF7=7 MUXF8=1)
data path delay 118.97–121.76 ns  (logic 16–20 ns, routing 84 %)
```

The path runs through the directory's 32-entry LRU age matrix into the eviction sub-state. It is a
logic-depth problem, not a device-speed problem: a bigger FPGA does not fix it.

### 2.5 What is already healthy

- Protocol function: the 2×2 end-to-end self-test passes in xsim (`led=1010` at 685 ns); 23/23 cocotb
  directed tests pass; the 31-suite regression and 20/20 mutation probes were green at the last
  acceptance; lint 52/52.
- BRAM and DSP budgets are fine (30 / 140 and 0 / 220).
- The design is fully parameterised by `tile_pkg` and the mesh is generated from coordinates.

---

## 3. Where the resources go — six structural causes

### F1. Storage is flip-flops, not memories
`LUTRAM = 0`, `SRL = 0`, and 345 k FFs. The mux FIFOs alone are 3 sources × 4 VCs × 36 flits × 64 b =
**27,648 bits per tile** (`rtl/tile/intra_tile_mux.sv:94`). The L2 bank data array is
8 sets × 4 ways × 512 b = **16,384 bits per tile** (`rtl/l2/l2_bank.sv:57`). The directory mailboxes
hold 4 VCs × 4 entries × 512 b = **8,192 bits** of line payload (`rtl/directory/dir_ctrl.sv:157`) on
top of 4 × 512 b TX payload and 512 b reassembly. The L1 data array is 16 × 512 =
**8,192 bits** (`rtl/l1/l1_mesi_ctrl.sv:78`).

### F2. The 64-byte line is replicated at every hop
Counting 512-bit-wide buffers per tile: L1 ≈ 24 line-equivalents, L2 bank ≈ 34, L2 controller ≈ 13,
adapter ≈ 15, directory ≈ 24, mux 54 line-equivalents (as 432 flits), router ≈ 20, NIC ≈ 4.
That is ≈ 188 line-equivalents ≈ **12 KB of transient payload per tile** to serve a 1 KB L1 + 2 KB L2 +
32-entry directory. Every hop pays a full 512-bit register.

### F3. Wide muxes over deep flop arrays
Because the arrays are flops, every read is a mux tree: 16:1 × 512 b for the L1, 32:1 × 512 b for the
bank, 36:1 × 64 b × 12 queues for the mux, 4:1 × 512 b for each mailbox head. The L1 shows
**3.3 LUT per FF**, the measured signature of mux-dominated logic. `MUXF7=20,756`/`MUXF8=1,346`
confirm the wide muxes.

### F4. A fully associative 32-entry directory with a saturating age matrix
Every cycle the directory compares the head address against 32 tags, searches 32 entries for a free
slot, and scans 32 × 5-bit ages for the LRU. Every `touch` increments 31 saturating 5-bit counters.
This is the LUT hotspot inside `dir_ctrl` and the 136-level critical path.

### F5. Over-provisioned buffering
The router keeps **input FIFOs and output FIFOs** plus 3 pipeline slots per port/VC
(`rtl/router/router.sv:114,138`) while WP §3.5 budgets 5 ports × 4 VCs × 4 flits total (audit G8:
2× the spec). The mux holds 4 full packets per (source, VC) = 36 flits; a packet is 9 flits and the
directory already backpressures at 4 messages.

### F6. Asynchronous reset on datapath arrays
Every big array is cleared in the reset branch of an `always_ff @(posedge clk or negedge rst_n)`.
UG901 is explicit: asynchronous reset prevents mapping to BRAM/LUTRAM/SRL primitives
("Do not asynchronously set or reset registers", §11). This is the gate that must be removed before
any of F1 can be fixed. `fpga_mem` already needed exactly this fix to infer its BRAM
(`SYNTHESIS_NOTES.md`).

---

## 4. What "functionally same" means in this report

The task constraint is *functionally identical*. Three classes are used, and each catalog item is
labelled:

| Class | Definition | Verification bar |
|---|---|---|
| **A** | **Behavior-identical.** Same cycle, same values, same protocol. Only implementation (memory mapping, reset of unreachable payload, dead-path removal) changes. | Full regression + formal harness must be green with no test edits. |
| **B** | **Protocol-equivalent.** The coherence protocol, message set, interfaces and invariants are unchanged; capacity/buffering changes (cache lines, entries, FIFO depth). These are the WP §6.1 fallbacks the spec itself sanctions ("reduce cache associativity or set count; map tag/state arrays to LUTRAM; pipeline the router crossbar; reduce FPGA tile count"). Hit rate and cycle counts change; capacity-sensitive tests must be re-tuned. | Regression green after re-tuning, plus the formal invariants. |
| **C** | **Micro-architectural restructure.** Same protocol, different pipeline/sharing. | Full regression + formal + re-synthesis. |

Hard constraints from the spec that this report does **not** propose to touch:

- **NUM_VCS stays 4** (WP §6.1: "The VC count must not be reduced"; merging classes destroys the
  Layer-2 deadlock argument).
- **Flit width 64 b, line 64 B, 9-flit line packets, message set, VC = class** (WP §3.5/§3.8).
- **4×4 stays the full-geometry simulation configuration.** Capacity cuts for the FPGA prototype are
  parameters, so the 4×4 reference keeps its full geometry.

---

## 5. Optimization catalog

Legend: **LUT saved** and **FF saved** are for the whole 2×2 build (4 tiles) with a range in
brackets; **Conf.** = confidence (H/M/L); **Effort** = person-days after the change is understood.

### Group 0 — Flow (no RTL change)

| ID | Change | Class | Why | What it affects | LUT saved | Conf. | Effort |
|---|---|---|---|---|---|---|---|
| **O-1** | Area directives: `synth_design -directive AreaOptimized_high -retiming`, `opt_design -directive ExploreArea`, `-flatten_hierarchy full`. | A | The current flow optimises for speed while the design is 136 levels deep anyway. Area directives typically recover 5–15 %. | Netlist only. Must re-check WNS after. | **20 k** [10–40 k] | L | 0.5 |
| **O-2** | Add `report_utilization -hierarchical -hierarchical_depth 4` and per-module attribution to the flow. | A | Only the module sums are trustworthy today (shared-logic attribution). Deeper attribution is needed to guide the rewrite. | Reports only. | 0 | H | 0.5 |
| **O-3** | Fix the XDC files: drop the unsupported `if` statement, constrain only existing ports (bank-35 warning), resolve the ZC702-vs-ZedBoard board-file mismatch. | A | Critical warnings in every run; a board file for the wrong board cannot be trusted for a bitstream. | Constraints only. | 0 | H | 0.5 |

### Group A — Behavior-identical storage mapping (the prerequisite for everything)

| ID | Change | Class | Why | What it affects | LUT saved | FF saved | Other budget | Conf. |
|---|---|---|---|---|---|---|---|---|
| **A-1** | Remove payload arrays from the async-reset branch (keep resets on valid/state/tag-equivalent bits). Affects L1 `way_data`, L2 `way_data`, dir `rxq_data`/`txq_data`/`rx_data`/`dma_line`, adapter `q_wdata`/`wb_data`/`fill_data`/`rsp_data`, router/NIC FIFO data. | A | UG901: async reset blocks BRAM/LUTRAM/SRL mapping. Payload is only read when its valid bit is set, and valid is reset. This is exactly the fix `fpga_mem` needed. | Simulation X-visibility of unreachable payload only. No cycle-level change. | 0 (enabler) | 0 (enabler) | Unlocks 17,400 LUTRAM | H |
| **A-2** | `l2_bank` data array → LUTRAM (`ram_style = "distributed"`), drop the separate `victim_data` register (read the victim way before overwrite). | A | 16,384 bits/tile are flops; the read is asynchronous (combinational into the registered response), which is exactly what distributed RAM supports. | Bank response data, victim path. | **8 k** [6–10 k] | **65 k** [60–68 k] | LUTRAM +1 k | H |
| **A-3** | L1 `way_data` → LUTRAM (two async read ports: core lookup and RX lookup). | A | 8,192 bits/tile; both reads are combinational. | Core read data, RX/miss data. | **10 k** [8–14 k] | **30 k** [28–33 k] | LUTRAM +1 k | H |
| **A-4** | `intra_tile_mux` `q_flit` → LUTRAM; `q_start` → LUTRAM or packed registers. | A | 27,648 bits/tile, 1 write + 1 read per queue, async read. | Mux data path only. | **10 k** [8–12 k] | **100 k** [95–104 k] | LUTRAM +3 k | H |
| **A-5** | Directory mailbox/TX payload → LUTRAM. | A | 11,264 bits/tile; reads are async (mailbox head, serializer). | Directory data paths. | **6 k** [5–8 k] | **45 k** [40–48 k] | LUTRAM +0.7 k | H |
| **A-6** | `l2_ctrl` per-source queue payload + adapter queues → LUTRAM. | A | 6,144 + ~7,168 bits/tile; async reads at the bank mux. | Bank request/response data. | **10 k** [8–14 k] | **50 k** [48–54 k] | LUTRAM +0.8 k | H |
| **A-7** | Router input/output FIFOs → LUTRAM/SRL (keep the RC/VA/SA pipeline registers as flops). | A | 10,240 bits/router; FIFO heads are async reads. | Router flit storage. | **8 k** [7–11 k] | **40 k** [36–42 k] | LUTRAM +0.6 k | H |
| **A-8** | NIC TX/RX FIFOs → LUTRAM. | A | 2,048 bits/tile. | NIC storage. | **0.4 k** | **3 k** | LUTRAM +0.1 k | H |
| **A-9** | Remove dead paths from the FPGA build: the NIC RX reassembler (tied off in `cpu_tile`), the L1 R3 bank port, the L2 L1 port, and the observability ports kept alive by `_unused_ok` (behind a `SYNTH_DEBUG` parameter). | A | They are instantiated, tied off, and then kept alive through the unused-signal sink, so they synthesize. | Observation outputs only. | **2 k** [1–3 k] | **2 k** | — | M |

**Group A subtotal: LUT −54 k [−43 … −73 k]; FF −300 k+ → post-A FF estimate 25–45 k.**
Confidence: high on the FF collapse (the storage bit counts are exact and the device has the LUTRAM
capacity: ≈ 400 k payload bits ≈ 6.2 k LUTRAMs of the 17,400 available), medium on the LUT number.

### Group B — Capacity and buffering reductions (WP-sanctioned fallbacks)

| ID | Change | Class | Why | What it affects | LUT saved | FF saved | Conf. |
|---|---|---|---|---|---|---|---|
| **B-1** | L2 bank 32 lines → 8 lines (4 sets × 2 ways); directory 32 entries → 8 (the spec binds entries = L2 lines). | B | WP §6.1 fallback "reduce associativity or set count"; entries = L2 lines (SPEC_SHEET §1). Shrinks the largest per-tile array 4×. | Hit rate, main-memory traffic; capacity-sensitive directed tests re-tuned. Protocol unchanged. | **25 k** [15–35 k] | ≈ 0 after A (storage is LUTRAM); logic only | M |
| **B-2** | L1 16 lines → 4 lines (2 sets × 2 ways). | B | Same WP fallback. | Hit rate; tests re-tuned. | **5 k** [3–8 k] | ≈ 0 after A | M |
| **B-3** | Directory: set-associative array (e.g., 4 sets × 8 ways) with tree-PLRU per set, replacing the fully associative search and the 32 × 5-bit saturating age matrix. | B | Removes 32-way tag compares, the 3 parallel 32-entry scans, and the 32 × 5-bit incrementing counters. Directly attacks the 136-level path (`ent_age → evict_sub`). | Replacement order only. Invariants and protocol unchanged. | **12 k** [8–16 k] | ~1 k | H |
| **B-4** | Mux FIFO depth 36 → 9 flits per (source, VC) (one packet). | B | 4 full packets per lane is 4× the worst case needed for packet atomicity; the directory backpressures at 4 messages. | Burst absorption only. | 0 after A-4 (≈ 20 k if A-4 is rejected) | 0 after A-4 (≈ 25 k if rejected) | H |
| **B-5** | Router VC depth 4 → 2 and remove the output FIFOs (audit G8: buffering is 2× the spec). | B | WP §3.5 budgets 5 × 4 × 4 flits per router; the output FIFOs are an implementation addition. | Credit loop and packet-atomicity must be re-verified. | **5 k** [3–7 k] | ~20 k | M |
| **B-6** | Directory RXQ/TXQ depth 4 → 2; adapter queue 8 → 2 and WB queue 4 → 2. | B | Backpressure control shrinks; overflow margins shrink. | Overflow flags under saturation. | **2 k** [1–3 k] | ≈ 0 after A | M |

**Group B subtotal: LUT −49 k [−30 … −69 k].** The FF column is near zero on purpose: after Group A
the storage lives in LUTRAM, so Group B's saving is *logic* (tag compares, mux inputs, decoders,
PLRU/age control) and LUTRAM bits, not flops.

### Group C — Restructuring, sharing and pipelining

| ID | Change | Class | Why | What it affects | LUT saved | FF Δ | Conf. |
|---|---|---|---|---|---|---|---|
| **C-1** | One shared 512-bit line register per module (directory and L1) instead of separate `rx_data`, `tx_cur_data`, `wdata_q`, `dma_line` copies. | C | Four line-wide registers exist where one (plus the array write) can serve the cycle. | Datapath only. | **4 k** [2–6 k] | −3 k | M |
| **C-2** | L1: remove `txq_data` (serialize from the way array / one current register); write RX body flits straight into the way array instead of `rx_data` + `rx_line`. | C | Three 512-bit buffers removed; same messages, same cycles on the wire. | L1 internals. | **5 k** [3–7 k] | −3 k | M |
| **C-3** | Remove the mux→NIC message bridge (`cpu_tile`): feed the NIC from the mux's packet stream directly, or move the bridge into the NIC. | C | The bridge holds a second 512-bit line accumulator (`br_acc` + `br_data` ≈ 960 FF) for the same packet the mux already holds. | `cpu_tile` glue. | **1 k** | −1 k | M |
| **C-4** | Directory pipeline: split the 136-level path into 3 stages (1: receive/decode + array lookup; 2: FSM/bank request; 3: response/issue). | C | The path is 136 levels with 84 % routing. No area tweak will make 100 MHz without this. | Adds latency only. Protocol per-transaction semantics unchanged. | **5 k** [3–8 k] | +2 k | H |
| **C-5** | Mux pipeline: register the per-output arbitration decision and the selected flit (2 stages). | C | The 12-queue × 4-VC arbitration + 36:1 read is long. | Adds 1–2 cycles latency. | **4 k** [2–6 k] | +1 k | M |
| **C-6** | Router: register the SA eligibility decode (s2 route → output VC) instead of the 5 × 5 × 4 combinational eligibility. | C | Long SA path; also reduces the mux size. | Adds one router stage. | **2 k** [1–3 k] | +1 k | M |

**Group C subtotal: LUT −21 k [−11 … −30 k]; FF +2–5 k; timing: the worst path is expected to drop from 136 to ~30–40 levels before final retiming.**

### Group W — Width and port-count reductions (evaluated; mostly rejected)

This group answers the direct question: can the fabric be narrowed (512 b → 256 b, 64 b → 32 b) and
can the FIFOs be shallower/fewer (depth 4 → 2, count 4 → 2)?

| ID | Change | Class | Verdict | Why | What it affects | LUT Δ (2×2) | Other budget |
|---|---|---|---|---|---|---|---|
| **W-1** | `LINE_BITS` 512 → 256 (32-byte lines) | spec change | **REJECT** | The 64-byte line is frozen (WP §3.6/§3.8): the address map shifts (offset becomes [4:0], every index field moves), a line packet becomes 5 flits not 9, the L2/directory geometry, the tap, the reference model and every directed test change. It is a new architecture, not an optimization. | Everything. | ≈ −20 to −30 k | Storage halves (~180 k bits); not "same function" |
| **W-2** | `FLIT_W` 64 → 32 | spec change | **REJECT** | The header is exactly 64 b: dest 8 + src 8 + msg 4 + VC 2 + head 1 + tail 1 + WE 1 + EXCL 1 + LEN 6 + addr 32. At 32 b the header no longer fits in one flit; the packet roughly doubles in length and latency. Frozen format (WP §3.8). | Header layout, packet length, router, NIC, mux, all tests. | ≈ −5 to −10 k | Latency ×2; not "same function" |
| **W-3** | Keep the 64 B line and 64 b flit on every interface, but narrow the *internal* line-transfer datapath to 256 b (two beats per line) in L1 / L2 / directory / adapter | C | **CONDITIONAL** — only if Group A+B still need the area | Halves the widest mux trees and 512-bit registers without changing the architectural line, message set or interfaces. Storage bits are unchanged (a 512-bit line is 2 × 256 bits either way); the saving is muxing and control, and each line move costs one extra cycle. | Internal timing/latency; must re-verify packet atomicity. | ≈ −8 to −15 k | +1 cycle per line move |
| **W-4** | FIFO depth 4 → 2 (router VCs, directory mailboxes, adapter queues) | B | **ACCEPT** — already B-5/B-6 | Halves flop FIFOs if they stay flops. **After LUTRAM conversion the LUT count barely changes**: a 4-deep and a 2-deep 64-bit queue both cost 64 LUT6 as distributed RAM (or 16 LUT6 as SRL16E, independent of depth). | Overflow margin for 9-flit packets; throughput. | ≈ 0 after A-4/A-7 (≈ −30 to −40 k FF before) | Reduces credit/buffer slack |
| **W-5** | FIFO count 4 VCs → 2 | spec change | **REJECT** | WP §6.1: "The VC count must not be reduced." The four classes (REQ/FWD/RESP/INV) are Layer 2 of the deadlock-freedom argument; merging them creates a dependency cycle and voids the proof (WP §4.6, §13 row S). | Deadlock freedom. | (≈ −15 % would be meaningless if it deadlocks) | Not permitted |

**Conclusion for Group W.** The architectural widths (64 B line, 64 b flit) and the VC count stay as
specified. The only legitimate narrowing is W-3 (internal 256-bit line transfers, Class C, −8…−15 k
LUT at +1 cycle), and the only legitimate depth change is W-4, which is already covered by B-5/B-6 and
pays off only before the LUTRAM conversion. Narrowing the *stored* data does not reduce the storage
bits at all — the flop/LUTRAM payload is the same number of bits either way.

### Group D — Scope decisions (the only remaining path to fit)

These are not RTL tweaks; they are decisions about what the FPGA prototype *is*. All keep the
protocol identical. D-1 is a rewrite of the tile micro-architecture to a lean budget; D-2/D-3 reduce
how many tiles the bitstream contains.

| ID | Decision | Class | Why | What it affects | Resulting LUT (2×2-class) |
|---|---|---|---|---|---|
| **D-1** | Lean tile rewrite: registered LUTRAM/BRAM reads, shared 512-bit datapath, serialized (not fully parallel) arbitration, pipelined directory, spec-budget router. Target 8–14 k LUT/tile. | C | This is the only way to close a 3–5× gap. The WP's own estimate was ≈ 4 k/tile; a realistic lean FPGA implementation is 8–14 k. | Micro-architecture only; protocol and interfaces stay. | **32–56 k** (2×2) |
| **D-2** | Reduced prototype: 2 populated tiles in the 2×2 mesh (needs a `POPULATED` parameter / null-tile tie-offs). | B | Exercises real coherence between two tiles, keeps the 2×2 address map and mesh wiring. Half the tiles = half the fabric. | Only 2 home regions are backed; the demo must use them. | **16–28 k** |
| **D-3** | 1×1 bring-up build (needs `N = 1` support: `TILE_ID_W = 0` breaks the header field today; guard it). | B | Smallest bitstream for board bring-up; no coherence traffic. | Single tile. | **8–14 k** |

---

## 6. Cumulative budget and decision matrix

Using the point estimates (ranges in brackets):

| Stage | Cumulative LUT | Range | WP 20 k | Device 53.2 k |
|---|---|---|---|---|
| Baseline | 280 k | 277–280 k | FAIL | FAIL |
| + Group 0 | 260 k | 237–270 k | FAIL | FAIL |
| + Group A | **206 k** | **167–237 k** | FAIL | FAIL |
| + Group B | **157 k** | **136–207 k** | FAIL | FAIL |
| + Group C | **136 k** | **69–186 k** | FAIL | FAIL |
| + D-1 lean rewrite | **32–56 k** | | borderline | **PASS only if ≤ 53.2 k** |
| + D-2 two tiles | **16–28 k** | | borderline | **PASS** |
| + D-3 one tile | **8–14 k** | | **PASS** | **PASS** |

The D rows are bottom-up estimates of the rewritten design (per-tile budget × tile count), not
subtractions from the row above.

**Robust conclusion.** Even if every optimistic estimate in Groups 0–C is right (69 k), the 2×2 design
does not fit the device. Tuning, WP fallbacks and memory mapping are necessary but not sufficient.
The decision is between a genuine rewrite (D-1) and reducing the prototype scope (D-2/D-3).

The WP's claim "2×2 ≈ 13,000–19,000 LUTs ... comfortably inside budget" (§6.1) is not supported by the
implemented RTL. That claim must be corrected in the next WP revision regardless of which path is
taken.

---

## 7. Timing closure plan

The current worst path is 136 levels in `dir_ctrl` (`ent_age → evict_sub`). At the XC7Z020 −1 speed
grade and 100 MHz, a stage should carry roughly ≤ 12–15 LUT6 levels including routing.

| Stage | Module | Change | Est. levels after |
|---|---|---|---|
| T-1 | `dir_ctrl` | B-3: indexed set-associative array + tree-PLRU (removes the 32 × 5-bit age increment/compare) | 136 → ~60 |
| T-2 | `dir_ctrl` | C-4: register the lookup result and the bank-request decision (3 stages) | ~60 → ~25 |
| T-3 | `intra_tile_mux` | C-5: register arbitration and the selected flit | ~30 → ~15 |
| T-4 | `router` | C-6: register SA eligibility | ~20 → ~12 |
| T-5 | `l2_ctrl`/`l1` | A-2/A-3/A-6 LUTRAM conversion also shortens the bank/L1 read paths | measure |

Area cost of the pipeline registers: +2–5 k FF (well inside the 106 k device budget) and roughly
area-neutral in LUTs (shorter muxes). **Timing closure is a release condition**, not an optional
follow-up: a fits-but-8-MHz bitstream has no prototyping value.

---

## 8. Recommended plan and gates

**Phase P0 — measure (1–2 days).** O-1/O-2/O-3. Re-synthesize with area directives; record LUT/FF/
LUTRAM/BRAM/WNS per module. No RTL change.

**Phase P1 — behavior-identical mapping (1–2 weeks).** A-1 → A-9. Re-synthesize after A-1..A-3 and
after A-4..A-9. Expected: ~167–237 k LUT, ~25–45 k FF, LUTRAM ~6 k. Run the full regression and the
formal harness. **This stage is mandatory under every scenario** (it is the prerequisite for any
capacity or rewrite work) and it is the only stage that is provably function-preserving.

**Phase P2 — hot-module rewrite (2–4 weeks).** B-3 + C-4 (directory), C-5 (mux), B-5 + C-6 (router),
A-2/A-6 follow-ups. Expected: ~100–160 k LUT with a much shorter critical path. Re-run regression,
formal, and the self-test.

**Phase P3 — WP fallback configuration (1–2 weeks).** B-1/B-2/B-6 as *parameters* (4×4 keeps full
geometry). Expected: ~70–185 k LUT (§6 range). Re-tune the capacity-sensitive tests.

**Gate G1 (decision).** After P3:
- If **≤ 45 k LUT** and WNS ≥ 0 → proceed to 2×2 bitstream.
- If **> 45 k** → stop trying to fit 2×2. Choose D-2 (two-tile prototype, 16–28 k) or D-3 (1×1
  bring-up, 8–14 k) for the board, and keep 2×2/4×4 as simulation configurations.
- Independently of G1: if WNS < 0, no bitstream; timing is a hard gate.

### 8.1 If the rewrite budget is the constraint — the low-rewrite ladder

The question "what is the least rewrite that fits?" has a clear answer: **there is no low-rewrite
path to a 2×2 fit**, but there are low-rewrite paths to a *running board prototype* at reduced tile
count. Per-tile numbers are the §6 ranges divided by 4 (2×2 = 4 tiles).

| # | Minimum work | Est. LUT | Fits XC7Z020 (53.2 k)? | Meets 20 k? | What runs on the board |
|---|---|---|---|---|---|
| L0 | Group A only (mechanical: reset blocks + `ram_style`) | 167–237 k | **No** | No | nothing |
| L1 | Group A + one-tile wrapper | 42–59 k | **borderline** (point ≈ 51 k) | No | one tile through mux/dir/L2/mem; no coherence |
| L2 | L1 + directory pipeline (C-4) | ≈ 38–54 k | **Yes** (most of the range) | No | same, with 100 MHz timing closable |
| L3 | Group A + directory rewrite (B-3/C-4) + capacity parameters (B-1/B-2) + two-tile wrapper | ≈ 34–93 k | **Maybe** (point ≈ 68 k) | No | real 2-way coherence (GETS/GETM/INV/FWD) |
| L4 | Group A + all B/C on all modules, 2×2 | 69–186 k | **No** | No | nothing |
| L5 | Lean rewrite (D-1), 2×2 | 32–56 k | **Maybe** (good case) | No (unless good case) | full 2×2 |

Notes:

- **Timing is not optional in any row.** The 136-level `dir_ctrl` path exists in every tile, so even
  L1 needs the C-4 pipeline before it can run at 100 MHz. L1 without C-4 is not a deliverable.
- **One tile cannot demonstrate coherence** (there is no second cache to invalidate or forward to);
  it is a bring-up/smoke build. Two tiles are the minimum *meaningful* coherence prototype.
- If the final design is a few k LUTs over the line, moving the largest line arrays from LUTRAM to
  BRAM (registered reads, +1 cycle) trades ≈ 5 k LUTRAM LUTs for ≈ 40–80 BRAMs — the one place the
  device has spare capacity (140 BRAM, 30 used).
- Everything in L0–L3 leaves the 4×4 simulation configuration at full geometry if the capacity
  knobs are parameters.

**Recommendation for a constrained rewrite budget:** L2 if the goal is "it runs on the board";
L3 if the goal is "coherence runs on the board"; L5 only if 2×2 on the board is a hard requirement.

**Phase P4 (optional) — D-1 full rewrite** if a 2×2-on-board prototype is a project requirement, with
a hard budget of 13.3 k LUT/tile.

**Effort summary.** P0 1–2 d · P1 5–10 d · P2 10–20 d · P3 5–10 d · D-1 4–8 wk · D-2/D-3 3–5 d.
Everything through P3 is a prerequisite for any of the options.

---

## 9. What NOT to do

| Anti-pattern | Why |
|---|---|
| Reduce the VC count (4 → 2) | WP §6.1 forbids it; merging classes breaks Layer 2 of the deadlock-freedom proof. |
| Change the flit width / line size / 9-flit packet | It is the frozen message format (WP §3.8); every module and test depends on it. |
| Map async-read arrays to BRAM | BRAM reads are synchronous (UG901). It would add a pipeline cycle and 8 RAMB36 per 512-bit-wide bank. LUTRAM is the correct home. |
| Buy a bigger FPGA as the fix | Capacity-wise even the XC7Z100 is only at the current LUT count, and the −109 ns path is logic depth. |
| Keep the reset on payload arrays "for simulation" | It is what blocks the entire memory-inference program; the valid bits already gate every read. |
| Optimize without re-synthesizing | Every estimate here is ±40 %. Only a measured run counts. |
| Chase the 20 k target before the 45 k gate | 20 k on 2×2 is not credible; fitting the device is the actual prototyping goal. |
| Touch `mem_tap` | Simulation-only by contract (256 MB array). |

---

## 10. Verification plan for every optimization

Each RTL change is accepted only with all of the following:

1. **Lint:** `python lint/check_rules.py --verilator` (25 canonical rules, 52 checks).
2. **Directed regression:** the cocotb suites in `tb/` and `tb_rtl_evidence/` (the 31-suite set at the
   last acceptance), plus `tb_self_test/l1_dir` mutation probes.
3. **End-to-end:** `audit_run` self-test in xsim must still report `led=1010` (self-test pass, mesh
   healthy, config legal, heartbeat).
4. **Formal:** the `l1_dir` SVA harness at the declared depth; the post-5.2 harness (38 cells).
5. **Synthesis:** Vivado on `xc7z020clg484-1`; record LUT/FF/LUTRAM/SRL/BRAM/WNS/TNS per module and
   compare against this report's estimate. The estimate is replaced by the measurement.
6. **FROZEN:** `rtl/FROZEN.md5` must match (a change to a frozen module needs explicit authorisation).

Capacity-sensitive tests (B-1/B-2/B-6) additionally need a documented "what changed and why the test
expectation moves" note, exactly like the DMA bench correction (C-05).

---

## 11. References

### Local
- `synth_util_all.rpt`, `synth_util_hier.rpt` — the measured baseline.
- `syn/fpga/reports/timing.rpt` (worst path), `audit_run/reports/timing.rpt` (local rerun).
- `syn/fpga/SYNTHESIS_NOTES.md` — the completed synthesis run and its budget decision.
- `AUDIT_RTL_TB_SYNTH.md` — the RTL/TB/synthesis audit (gaps G1–G15, T1–T5).
- `white_papers/final/FINAL_whitepaper_v3.0.md` §3.x, §6.1 (FPGA budget and fallbacks), §13.
- `white_papers/final/SPEC_SHEET.md` §1–§9 (geometry, directory, VCs, message set).
- `docs/00_ARCHITECTURE.md`, `docs/07_PHYSICAL_DESIGN.md` (resource budget table), `docs/01_DECISION_LOG.md`.

### Web (checked 2026-12-09)
- AMD UG901, *Vivado Synthesis*: "Coding Guidelines" (no asynchronous set/reset if BRAM/DSP
  inference is wanted) and "Choosing Between Distributed RAM and Dedicated Block RAM"
  (distributed RAM = asynchronous read, synchronous write).
  https://docs.amd.com/r/en-US/ug901-vivado-synthesis/Coding-Guidelines
  https://docs.amd.com/r/en-US/ug901-vivado-synthesis/Choosing-Between-Distributed-RAM-and-Dedicated-Block-RAM
- AMD UG901, `RAM_STYLE` attribute (`block` / `distributed` / `registers` / `auto`).
  https://docs.amd.com/r/en-US/ug901-vivado-synthesis/RAM_STYLE
- D. Mangum, "When Does Vivado Infer BRAM?" (2023) — practical examples of async-reset and
  asynchronous-read blocking BRAM inference. https://danielmangum.com/posts/when-vivado-infer-bram/
- Reference designs for scale comparison (directory/MESI caches, mesh NoC routers):
  - `Aquaticfuller/OpenExSys_CoherentCache` + `OpenExSys_NoC` (directory-based MESI cache IP,
    mesh NoC IP) — https://github.com/Aquaticfuller/OpenExSys_CoherentCache
  - `aelshahed1/Low-area-cache-coherence-protocol` (area-optimised coherence on a Zynq-7000
    board) — https://github.com/aelshahed1/Low-area-cache-coherence-protocol
  - `WickedStereo/tilelink-coherence` (4-core MESI L1 + shared L2 + TileLink crossbar)
    — https://github.com/WickedStereo/tilelink-coherence
  - `eisl-nctu/aquila-mp` (SMP RISC-V SoC) — https://github.com/eisl-nctu/aquila-mp

---

## Appendix A — Storage inventory per tile (bit counts from the RTL)

| Module | Structure | Bits | Correct mapping | Current |
|---|---|---|---|---|
| L1 | `way_data[4][4]` × 512 | 8,192 | LUTRAM (2 async read ports) | FF (async reset) |
| L1 | `txq_data[4]` × 512 | 2,048 | LUTRAM / one current register | FF |
| L1 | `rx_data`, `rx_line`, `wdata_q`, `tx_cur_data` | 4 × 512 | share 1–2 line registers | FF |
| L1 | tags/state/dirty/valid/PLRU | ~0.5 k | registers (fine) | FF |
| L2 bank | `way_data[8][4]` × 512 | 16,384 | LUTRAM | FF (async reset) |
| L2 bank | `resp_rdata`, `victim_data` | 1,024 | remove (read the array) | FF |
| L2 bank | tags/valid/dirty/PLRU | ~0.8 k | registers / LUTRAM | FF |
| L2 ctrl | `req_q_wdata[3][4]` | 6,144 | LUTRAM | FF |
| Adapter | `q_wdata[8]`, `wb_data[4]`, `fill_data`, `rsp_data` | 7,168 | LUTRAM | FF |
| Directory | `rxq_data[4][4]` | 8,192 | LUTRAM | FF |
| Directory | `txq_data[4]`, `rx_data`, `dma_line`×2, `tx_cur_data` | ~3.6 k | LUTRAM / share | FF |
| Directory | `ent_word[32]`, `ent_tag[32]`, `ent_age[32]`, flags | ~2.3 k | LUTRAM + small regs | FF |
| Mux | `q_flit[3][4][36]` | 27,648 | LUTRAM | FF |
| Mux | `q_start[3][4][36]` | 432 | LUTRAM | FF |
| Router | `in_fifo[5][4][4]` + `out_fifo[5][4][4]` | 10,240 | LUTRAM/SRL | FF |
| Router | pipeline s1/s2/s3, heads, credit, reservation | ~6 k | registers (fine) | FF |
| NIC | `txf[4][4]`, `rxf[4][4]`, accumulators | ~3 k | LUTRAM | FF |
| `fpga_mem` | 256 lines × 512 + written | 131 k | BRAM + flags | **BRAM (OK)** |

Total transient payload per tile ≈ 188 line-equivalents (≈ 12 KB) versus 1 KB L1 + 2 KB L2 + 32-entry
directory state.

## Appendix B — How the key estimates were derived

- **LUTRAM capacity check.** Payload bits to map: mux 27.6 k + L2 bank 16.4 k + L1 8.2 k + dir 11.3 k +
  adapter 7.2 k + L2 ctrl 6.1 k + router 10.2 k + NIC 3 k ≈ 90 k bits per tile ≈ 360 k bits for 2×2.
  At 64 bits per LUT6 that is ≈ 5.6 k LUTRAMs of the 17,400 available (32 %). The device has room.
- **FF collapse.** The same 360 k bits are ~all of the 345 k measured FFs. After mapping, the FF
  total is the non-storage state: pipeline, valid/state/tag, pointers, counters, credits ≈ 25–45 k.
- **LUT ranges.** For each array, the saved LUTs are the read/write mux tree that the RAM's address
  decode replaces (a 16:1 512-bit mux ≈ 2 k LUT6, a 36:1 64-bit mux ≈ 0.3 k), minus the LUTRAM LUTs
  themselves, cross-checked so that the per-module sum never claims more than the measured module
  total. The spread between the low and high ends is the uncertainty in how much of each module's
  LUT count is muxing versus control.
- **Directory rewrite (B-3).** 32 tag comparators (32 b) + 3 parallel 32-entry scans + 32 × 5-bit
  saturating counters + the 32:1 read muxes ≈ 8–16 k LUTs across the four tiles, consistent with
  `dir_ctrl` = 85 k measured and the rest being payload muxing, FSM and TX/RX.

## Appendix C — Glossary

MESI: cache-line states Modified/Exclusive/Shared/Invalid. DTR: Directory Transaction Record. VC: virtual
channel. WNS: worst negative slack. LUTRAM: distributed RAM in LUTs. SRL: shift-register LUT.
PLRU: pseudo-LRU. WP: the project white paper (`FINAL_whitepaper_v3.0.md`).
