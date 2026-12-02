# Tile 0 Microarchitecture Cross-Reference & Visual Validation Report

**Artifacts Validated:**
- [`microarchitecture.svg`](./microarchitecture.svg) — Static architecture & RTL ground-truth diagram (3960×2280)
- [`microarchitecture.html`](./microarchitecture.html) — Self-contained interactive HTML with layer isolation, static view fallback, and 6 click-through animated coherence flows
- [`microarchitecture_VALIDATION.md`](./microarchitecture_VALIDATION.md) — This cross-reference and visual audit record

**Repository Baseline:** Branch `rtl-build` at commit `60f42aa` (incorporating `45fa59b` `l2_bank` implementation and `d93a853`/`60f42aa` `l2_ctrl` + `tb_l2_joint`).

**Authoritative Sources Cross-Referenced:**
- **RTL (`rtl/`):** `rtl/pkg/tile_pkg.sv`, `rtl/l1/l1_mesi_ctrl.sv`, `rtl/directory/dir_ctrl.sv`, `rtl/l2/l2_ctrl.sv`, `rtl/l2/l2_bank.sv`, `rtl/FROZEN.md5`
- **Specs & Whitepaper (`white_papers/final/`):** `SPEC_SHEET.md`, `FINAL_whitepaper_v3.0.md`, `Diagrams/LLD_2x2_mesh.md`, `Diagrams/tile_datapath_lld_fixed.mmd`
- **Rulings & Tracking:** `Ruling/RULINGS_B1_B2_B4.md`, `Ruling/RULINGS_B7.md`, `Ruling/RULINGS_B8.md`, `WORK_BREAKDOWN_16.md`, `docs/00_ARCHITECTURE.md`, `docs/BUILD_ORDER.md`, `docs/03_CHANGELOG.md`
- **Evidence & Directed Tests:** `tb_rtl_evidence/SUMMARY.md`, `tb_rtl_evidence/AUDIT.md`, `tb_rtl_evidence/REPORT.md`, `tb/directed/Makefile`, `tb/directed/tb_l2_joint.py`

---

## 1. Executive Summary & Build Status Matrix

The earlier version of `microarchitecture.svg`, `microarchitecture.html`, and `microarchitecture_VALIDATION.md` pre-dated commit `45fa59b` and still claimed `l2_bank.sv` was an unimplemented stub with `req_ready = 0`. Both diagrams and this validation report have been rebuilt to match the actual codebase at `60f42aa` and audited visually at full and zoomed resolution.

| Subsystem / Artifact | Repo / RTL Status (`60f42aa`) | Diagram Visual Encoding | Key Ground-Truth Details |
|---|---|---|---|
| `rtl/pkg/tile_pkg.sv` | **FROZEN** (`md5` OK) | Header / Legend / Tables | `N=2`, `TILE_COUNT=4`, `TILE_ID_W=2`, 64-bit flit (`9` flits/line), `L2_LINE_W=23`, `AGE_THRESH=5`, `BANK_ARB_TAP_FIRST` removed, `bank_src_e` (`SRC_TAP=0, SRC_REMOTE=1, SRC_L1=2`) |
| `rtl/l1/l1_mesi_ctrl.sv` | **FROZEN** (`md5` OK, scaffold) | Solid blue controller; dashed `tree-PLRU` / `word select`; green `RTL: FROZEN (Scaffold)` badge | 9-state MESI; 1-line (`addr_q/data_q`) + `vic_*` scaffold; `core_req_wdata[511:0]`; `bank_req_* = 0` tied off; B6 abort; folded 9-flit TX/RX |
| `rtl/directory/dir_ctrl.sv` | **FROZEN** (`md5` OK, scaffold) | Solid blue controller; dashed 32-entry `DIRECTORY ARRAY`; blue `RTL: Dir+L2Ctrl+L2Bank` container | `DMA_EN=0` (B4); 8-state FSM (`EVICT` unreachable OI-7); 1-entry scaffold; B7 per-VC RX `RESP>INV>FWD>REQ`; R3 `bank_req_valid` pulse + `bank_req_dirty`; B10 `valid` cleared only on `DIR_EVICT` |
| `rtl/l2/l2_ctrl.sv` | **IMPLEMENTED** (not frozen) | Solid blue container + `RTL: IMPLEMENTED` badge | B9 3×FIFO4 (`ARB_L1`, `ARB_REM`, `ARB_TAP`) + `rr_ptr` RR; `BANK_LATENCY=1` source-captured pipe to `l1_resp_*`/`rem_resp_*`; DTR regs; instantiates `l2_bank u_bank` |
| `rtl/l2/l2_bank.sv` | **IMPLEMENTED** (`45fa59b`, not frozen) | Solid green frame + amber arrays + `IMPLEMENTED (45fa59b)` badge | Real `8 sets × 4 ways × 64 B` (2 KB) bank; `23 b` word `{valid, addr[31:13], addr[7:6], dirty}`; `tree-PLRU` (`plru[8]`); `req_ready = !busy`; 1-cycle rsp; `victim_*`; pending P2.1 (`DIR_EVICT`/`WRITE_BACK`) |
| `tb_l2_joint` R3 Adapter | **TB Adapter** (`tb/directed/Makefile`) | Blue highlight box inside `l2_ctrl.sv` | Bridges `dir_ctrl` 1-cycle `bank_req_valid` (no `ready`) to `l2_ctrl.rem_req_*` (`ready/valid`) + `rem_resp_*` |
| `mem_tap.sv` (P2.2) & `intra_tile_mux.sv` (P2.3) | **PLANNED** (`0` RTL lines) | Dashed gray box + `PLANNED (P2.x)` amber pill | Off-NoC 1-cycle RD/WR memory backing slice (R4); local vs. remote `addr[12:11]` mux bypassing NIC/NoC on local home (R1) |
| `nic.sv` (P4.1) & `router.sv` (P4.2) | **PLANNED** (`0` RTL lines) | Dashed gray box + `PLANNED (P4.x)` amber pill | `4 VCs × 4 flits/VC`; 64-bit header flit + 8 body flits; XY router `RC→VA→SA→ST`; `T0` active ports `N (T1)`, `E (T2)`, tied-off corners `S`, `W` |
| Phase 3–6 arrays / top (`cpu_tile`, `mesh_top`, `fpga_top`) | **PLANNED** (`0` RTL lines) | Explicit `(Phase 3.1)` / `(Phase 3.2)` annotations + Inventory table | `4×4` L1 arrays + `tree-PLRU` (P3.1); 32-entry directory array (P3.2); top-level tile/mesh/FPGA integration (P4.3–P6); gated 4×4 DMA (`DMA_EN=0`) |

---

## 2. Critical Stale Claims & Architecture Bugs Resolved

1. **Removed Stale `L2 BANK — STUB (req_ready=0)` Claim (`45fa59b`):**
   The previous diagram and validation report showed `l2_bank` as a red stub returning `req_ready = 0` and claimed `l2_ctrl` arbiter fairness was blocked/untested. Commit `45fa59b` replaced the stub with a real 8×4×64B associative L2 bank, and commits `d93a853`/`60f42aa` added source-captured response routing plus the `tb_l2_joint` integration bench.
2. **Fixed the "L2 Bank Bypass" Architectural Defect:**
   The previous SVG drew arrows straight from `DIRECTORY CONTROLLER` into `L2 BANK`, bypassing `l2_ctrl`'s `BANK ARBITER`. All bank requests now route cleanly through `R3 ADAPTER → BANK ARBITER (B9: ARB_L1 / ARB_REM / ARB_TAP + RR) → u_bank`, and responses return through `RSP ROUTE + DTR → RESPONSE GEN`.
3. **Separated Implemented vs. Scaffold vs. Planned Boundaries:**
   Rather than presenting `l1_mesi_ctrl` and `dir_ctrl` as full set-associative multi-entry arrays or leaving planned Phase 2–6 modules unlabeled, the diagram now explicitly annotates the frozen 1-line/1-entry scaffolds (`l1_mesi_ctrl`, `dir_ctrl`), the implemented L2 subsystem (`l2_ctrl`, `l2_bank`), and the unbuilt Phase 2–6 modules (`mem_tap`, `intra_tile_mux`, `nic`, `router`, P3 arrays) with consistent badges (`RTL: FROZEN`, `IMPLEMENTED`, `PLANNED`).

---

## 3. Module-by-Module Cross-Reference vs. RTL & Specs

### 3.1 `rtl/pkg/tile_pkg.sv` (FROZEN `md5`)
- **Topology & widths:** `N = 2`, `TILE_COUNT = 4`, `TILE_ID_W = 2`, `X = TILE_ID[1]`, `Y = TILE_ID[0]` (`T0=(0,0)`, `T1=(0,1)`, `T2=(1,0)`, `T3=(1,1)` — Ruling Y).
- **Address map (32-bit physical, 64 B lines):**
  - Line offset: `addr[5:0]` (6 b)
  - L1 set index: `addr[7:6]` (2 b, 4 sets); L1 stored tag: `addr[31:8]` (24 b, `L1_TAG_W = 24`)
  - L2 set index: `addr[10:8]` (3 b, 8 sets); Home tile ID: `addr[12:11]` (`2*X + Y`)
  - L2 non-contiguous stored addr tag: `{addr[31:13], addr[7:6]}` (`L2_ADDR_TAG_W = 21`); full L2 tag entry `{valid, tag[20:0], dirty}` (`L2_LINE_W = 23` b).
  - Directory entry: `DIR_USED_W = 10` (`[9] valid | [8:5] sharers[4] | [4:3] owner[2] | [2:0] state[3]`) packed into `DIR_ENTRY_W = 32` b BRAM word (`[31:10]` zero pad).
- **NoC flit & VC rules:**
  - 64-bit header flit: `HDR_DEST[63:56]`, `SRC[55:48]`, `MSG[47:44]`, `VC[43:42]`, `HEAD[41]`, `TAIL[40]`, `WE[39]`, `EXCL[38]`, `LEN[37:32]`, `ADDR[31:0]`; line payloads add 8×64-bit body flits (`9` flits total).
  - `VC_DEPTH = 4`, `CREDIT_W = 4` (`credit[3:0]`, Ruling AC), `AGE_THRESH = 5` rounds (Rulings B1/D3).
  - `BANK_ARB_TAP_FIRST` removed per Rulings R2/B9 (`bank_src_e`: `SRC_TAP=0`, `SRC_REMOTE=1`, `SRC_L1=2`).
  - `msg_type_t`: 12 baseline core coherence messages (`0000`–`1011`), 2 gated DMA messages (`DMA_WRITE=1100`, `DMA_ACK=1101`, `4×4` only per B4), 2 reserved (`1110`–`1111`).

### 3.2 `rtl/l1/l1_mesi_ctrl.sv` (FROZEN `md5`)
- **FSM & scaffold:** 9-state MESI (`M, E, S, I, IS_D, IM_D, SM_D, EI_A, MI_A`); single-line storage scaffold (`addr_q`, `data_q`) plus conflict victim registers (`vic_*`), pending 4×4 L1 arrays and `tree-PLRU` in Phase 3.1.
- **Core interface discrepancy vs. LLD:** RTL declares line-granular `core_req_wdata[511:0]` and `core_rsp_rdata[511:0]` with `core_evict_valid`, whereas `tile_datapath_lld_fixed.mmd` depicts word-granular `[63:0]` data + word-select mux and `req_type[1:0]`. Both are explicitly annotated on the diagram.
- **Tied-off L2 bypass ports:** `l1_mesi_ctrl.sv:559-567` ties `bank_req_* = 0` (`bank_rsp_*` unused); all L1 fills arrive via directory `DATA` per R3.
- **Protocol rules:** Arb priority `core_evict > RX dispatch (Premise R) > core request` (`l1_mesi_ctrl.sv:158`). B2 conflict eviction releases victim first on `VC0` (`PUTM`/`PUTS`, `E`/`M` wait `PUTACK`, `S` no wait). B6 same-line `INV` aborts mid-miss (`clear data_q`, assert `abort_o`, send `INVACK` on `VC2` immediately). Implements accept-only on stale grants (no decline path); folded depth-4 TX queue + 9-flit serializer + single-buffered RX reassembler (`rx_oflow_o`, `tx_oflow_o`).

### 3.3 `rtl/directory/dir_ctrl.sv` (FROZEN `md5`)
- **Parameters & FSM:** `DMA_EN = 0` parameter (B4); 8-state FSM (`I, S, E, M, MEM_WAIT, FWD_WAIT, INV_WAIT, EVICT`) with 1-entry scaffold (`state`, `valid`, `dline`, `owner`, `sharers`, `pending_op`, `req_tile`, `phase`, `inv_mask`, `data_sent`, `serving`, `dtr_busy = (state != DIR_I)`). `DIR_EVICT` is currently unreachable (OI-7, `dir_ctrl.sv:488`), leaving `evict_sub_t` unused until P2.1.
- **Per-VC RX (B7.1):** 4 per-VC depth-4 mailboxes (`dir_ctrl.sv:684-691`) popped in fixed order `VC2 RESP > VC3 INV > VC1 FWD > VC0 REQ`; depth-4 TX queue + 9-flit serializer.
- **Bank & B10 rules:** `bank_req_valid` is a 1-cycle pulse (no `ready` input), includes `bank_req_dirty` (`dir_ctrl.sv:17`, N3a), while `bank_rsp_rstrb`/`bank_rsp_rlast` are unused. `valid` is cleared **only** on `DIR_EVICT` (B10/D1). Contains non-synth checks `A_VALID_NONEVICT` and `A_B4_NO_DMA_2X2`.

### 3.4 `rtl/l2/l2_ctrl.sv` & `rtl/l2/l2_bank.sv` (IMPLEMENTED, mutable)
- **`l2_ctrl.sv`:** `BANK_LATENCY = 1`; 3 per-source depth-4 FIFOs (`ARB_L1`, `ARB_REM`, `ARB_TAP`) + round-robin `rr_ptr` (B9); captures winning source at `bank_accept = bank_req_valid && bank_req_ready`, delays `BANK_LATENCY` cycles to `l1_resp_valid/hit/data` and `rem_resp_valid/hit/data/dirty` (no `tap_resp_*` port; `bank_resp_tag` unused). Holds internal DTR tracking (`dtr_busy`, `dtr_pending_op`, `dtr_addr`, `dtr_set_*`, `dtr_clear`) and instantiates `l2_bank u_bank`.
- **R3 Adapter & DTR Split Gap (`l2_ctrl.sv:10-16`):** `dir_ctrl` pulses `bank_req_valid` without backpressure while `l2_ctrl` exposes `ready`/`valid` FIFOs (`rem_req_*`) and `rem_resp_*`. Until `cpu_tile` integration (P4.3), the physical R3 adapter lives in `tb/directed/Makefile` (`tb_l2_joint.sv`), where `dtr_set_valid=0`, `l1_req_valid=0`, and `tap_req_valid=0`.
- **`l2_bank.sv` (`45fa59b`):** Real `8 sets × 4 ways × 64 B` (2 KB) associative bank with `{way_valid, way_tag[20:0], way_dirty}` tag RAM (`23 b`), `way_data` 512-bit RAM, tree-PLRU (`plru[8]`), `req_ready = !busy`, 1-cycle registered response, authoritative `req_dirty` (N3a), and `victim_data`/`dirty`/`tag`/`valid`. Pending P2.1: `DIR_EVICT -> Valid=0`, `WRITE_BACK` clearing dirty bit.

---

## 4. Visual & Interactive Diagram Corrections Applied

All visual layout and synchronization defects identified against the original files have been fixed and visually confirmed:

1. **Bottom Container Footers (`y=1109..1153`):** Moved all 5 subsystem container headers (`L1 CACHE`, `INTRA-TILE MUX`, `HOME SLICE`, `NIC`, `5-PORT XY ROUTER`) from top bars to dedicated bottom footer strips so vertical blue control wires (`y=350..440`) never strike through titles.
2. **NIC, Router & Corner Port Repairs:**
   - Removed the stray vertical line slicing through `RX FIFO × 4`, squarely terminated `RX FIFO × 4` (`y=815`) and `DECODE + VC CHECK` (`y=940`), and anchored `CreditOK` inside `NIC CONTROL`.
   - Widened `NIC ↔ 5-PORT XY ROUTER` gap (`95 px`) with zero-crossing planar TX (`y=695→878`) and RX (`y=918→815`) routing (`TX flit` / `RX flit` labeled).
   - Replaced active-looking bidirectional arrows on Tile 0 `(0,0)` corner ports `S` and `W` (`no neighbour`) with muted dashed corner stubs and `✕ TIED 0` indicators, keeping active links exclusively on `N (→ T1)` and `E (→ T2)`.
   - Centered `flit + cred[3:0]` (`x=3650`) on ports `N` and `E`, and widened `2×2 MESH (Ruling Y)` mini-map (`245 px`) so bottom topology notes have generous vertical margins.
3. **Zero-Crowding Corridor Expansion & Open-Space Wire Routing:**
   - Routed `L1 fill DATA[511:0] ← RX ROUTE` along `y=1046` beneath the `0/1` mux (`y=920..1028`) turning up externally (`x=366 → 395,1000`) so it never crosses behind `"1"` or crowds `core_rsp_rdata` (`y=1080`).
   - Expanded `L1 ↔ MUX` (`135 px`), `MUX ↔ HOME` (`160 px`), `RX QUEUES ↔ DIR + DTR` (`95 px`), `DIR ↔ l2_ctrl` (`85 px`), `l2_ctrl ↔ L2 BANK` (`50 px`), and `HOME ↔ NIC` (`110 px`) corridors.
   - Kept `state, owner, sharers` (`x=1860`) and `DirWE, Next` (`x=1880`) completely clear of `"h_msg"` and `"entry"`, routed `mem_rdata fill → ARB_TAP` cleanly up the open `x=2136` corridor instead of behind `RSP ROUTE + DTR`, and routed `mem_wdata` (`x=2658`) & `mem_rd, mem_wr` (`x=2738`) cleanly around `LOCAL MEMORY TAP` (`PLANNED P2.2`).
4. **Added Reference Panels & Interactive Animated Walkthrough (`microarchitecture.html`):**
   - Added **2×2 Mesh Topology Mini-Map** (Ruling Y: `T0..T3`, active/corner ports, 4×4 DMA gated note) and **64-bit Header Flit Layout** bar (`dst`..`addr`, including `WE[39]` dirty N3b & `LEN[37:32]`).
   - Synchronized SVG and HTML legend swatches, status badges (`RTL: FROZEN`, `IMPLEMENTED`, `PLANNED`), and arrow colors.
   - Added **Subsystem Layer Isolation** controls, **Static Fallback View**, and **6 Click-Through CSS-Animated Coherence Flows** with step-level floating canvas labels (`tag` pills directly on active segments) covering L1 Hit/E→M, Local-Home L2 Hit, Cold Miss Mem Tap Fill, Remote-Home XY Mesh, B6 Abort + B7 Per-VC Upgrade Race, and B2 Conflict Evict + N3b Owner Forward.

---

## 5. Verification Evidence & Open Boundaries

### 5.1 Checks Run Directly After Final Diagram Regeneration (`60f42aa`)
- **SVG Visual Render:** `rsvg-convert -w 2800 microarchitecture.svg` (`2800×1613` full-page + high-res crops across L1 fill mux, L1↔MUX↔HOME↔DIR, `l2_ctrl`↔`l2_bank`↔`mem_tap`, NIC↔Router↔Mesh ports, and `2×2` mini-map) — inspected via `read_file`; zero wire/text overlaps or clipped labels observed.
- **HTML Visual & Animated Flow Render:** Headless Chromium (`playwright screenshot --viewport-size=1600,1100 --full-page`) on `microarchitecture.html` (static view and `?flow=remote_xy&step=1` / `?flow=cold_mem&step=2` animated views) — inspected via `read_file`; animated dashed path overlays and segment label pills align cleanly with SVG wires.
- **Patch-Set Spec Consistency Gate:** `python3 scripts/verify_patch_set.py` → **`RESULT: PASS - 137/137 checks passed`** (4 optional HTML/4x4/2x2 LLD checks skipped because those external files are absent in workspace).
- **Frozen RTL Integrity Check:** `md5sum -c rtl/FROZEN.md5` → **3/3 `OK`** (`tile_pkg.sv`, `l1_mesi_ctrl.sv`, `dir_ctrl.sv` untouched).
- **Lint & Verilator Elaboration Gate:** `python3 lint/check_rules.py --verilator` → **`RESULT: PASS - 49/49 coding-rule checks passed`** (including `ELAB_L2_V` on `l2_ctrl` + `l2_bank` with `-Wall`, 0 warnings/errors).

### 5.2 Repo-Recorded Verification Boundaries (`tb_rtl_evidence/SUMMARY.md` & `REPORT.md`, Not Re-Run Here)
- **Directed RTL Tests Recorded in Repo:** `tb_l2_bank` (`8/8 PASS`), `tb_l2_joint` (`4/4 PASS` via generated R3 adapter), `directed_l2_arb` (`4/4 PASS`), `directed_b10_putm` (`3/3 PASS`), `owner_evict` (`2/2 PASS`), `upgrade_race` (`1/1 PASS`), `vc0_fifo` (`1/1 PASS`).
- **Open Verification Scope:** `sby_k64` formal property status is **OPEN** (conditional on `assume(!dir_oflow)` while NIC credits are unimplemented). B8.1 re-issue ordering is verified in `ref_model` + `directed_vc0_fifo` (`l1_mesi_ctrl` implements accept-only). Phases 2–6 RTL modules remain unimplemented.
