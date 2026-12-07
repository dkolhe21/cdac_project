# 00 — Architecture & Microarchitecture Specification

> **Document Purpose**: Definitive technical specification and microarchitecture reference for the cache-coherent tiled multicore fabric, detailing cache hierarchies, coherence protocols, interconnect routing, and address mapping.  
> **Writing Standard**: Formatted with explicit adherence to ~80% ASD-STE100 (Simplified Technical English) language standards — direct declarative phrasing, unambiguous numeric citations, and strict active-voice descriptions.

**Status**: describes the landed RTL on branch `rtl-build` at commit `6319982` (Phase G final
acceptance). Every number below cites the specification source it came from; the RTL is the
implementation of record and the two are checked against each other by the doc gate
(`scripts/check_docs.py`) and the package gate (`scripts/verify_patch_set.py`).

## Scope

This document covers the coherence fabric only: L1/L2 caches, directory, NIC, router, mem_tap, and the
integration tiles. Processor-core RTL is **out of scope** (WP §1.4). Stimulus is provided via JTAG
testbench bridge on FPGA and cocotb directed tests in simulation.

**Configurations in scope**:
- **2×2** (4 CPU tiles) — ZedBoard XC7Z020 FPGA target @ 100 MHz. The committed FPGA build.
- **4×4** (15 CPU tiles + 1 DMA tile) — simulation configuration. The DMA tile is gated on the
  Week-8 gate (Ruling B4) and is **not** part of the 2×2 FPGA build.

**Out of scope, explicitly**:
- Processor cores, instruction/data memories, CSRs, performance counters (WP §1.4). The core is an
  external stimulus source at the `cpu_tile` `core_req`/`core_rsp` port.
- The DMA tile is **not claimed as a project contribution** — WP §1.3 withdraws it: a primary
  contribution cannot simultaneously be "under evaluation" and "droppable". The DMA track is a
  gated extension evaluated on the 4×4 configuration only.
- The 4×4 configuration is **simulated only**: it has no placement, routing, bitstream or board
  bring-up (Phase E is deferred to the college machine).

## Module Map

Sixteen modules are landed under `rtl/`. The build order is the dependency order (the machine-readable
form is `docs/BUILD_ORDER.csv`; the human-readable form is `docs/BUILD_ORDER.md`).

| Module | File | Build # | Description | Status |
|---|---|---|---|---|
| `tile_pkg` | `rtl/pkg/tile_pkg.sv` | 0 | Single-source-of-truth parameter package | Done (frozen) |
| `l2_bank` | `rtl/l2/l2_bank.sv` | 1 | 8×4 tag+data SRAM; {valid,tag,dirty} per line; tree-PLRU | Done (frozen) |
| `l2_ctrl` | `rtl/l2/l2_ctrl.sv` | 2 | L2 bank controller + DTR; per-source FIFOs, round-robin source arbitration (B9) | Done |
| `l1_mesi_ctrl` | `rtl/l1/l1_mesi_ctrl.sv` | 3 | L1 MESI FSM; 9 states; forward release; conflict eviction | Done (frozen) |
| `dir_ctrl` | `rtl/directory/dir_ctrl.sv` | 4 | Directory FSM; 8 states; 32-entry array; DTR; the DMA service | Done (unfrozen twice by supervisor authorisation) |
| `nic` | `rtl/nic/nic.sv` | 5 | Network interface; flit packetizer / depacketizer; credit mgr | Done |
| `router` | `rtl/router/router.sv` | 6 | 5-port wormhole router; XY routing; 4 VCs; 5-round age escape | Done |
| `mem_tap` | `rtl/mem_tap/mem_tap.sv` | 7 | Behavioural backing store for the tile's home slice; **simulation only** | Done |
| `intra_tile_mux` | `rtl/tile/intra_tile_mux.sv` | 8 | Packet-atomic intra-tile arbitration bus | Done |
| `home_decode` | `rtl/tile/home_decode.sv` | 9 | Intra-tile home decode — the only routing input to the mux | Done |
| `cpu_tile` | `rtl/tile/cpu_tile.sv` | 10 | Full CPU tile integrator (L1, mux, dir, L2, NIC, router) | Done |
| `mesh_top` | `rtl/mesh/mesh_top.sv` | 11 | N×N mesh instantiation with TILE_ID and the corner tie-offs | Done (2×2 and 4×4) |
| `dma_tile` | `rtl/dma/dma_tile.sv` | 12 | **Gated 4×4 only** — DMA engine + register file + L1-lite | Done (gated) |
| `dma_mesh_tile` | `rtl/dma/dma_mesh_tile.sv` | 13 | **Gated 4×4 only** — the DMA engine as a mesh slot (router + TX shim FIFO) | Done (gated) |
| `fpga_mem` | `rtl/mesh/fpga_mem.sv` | 14 | The FPGA build's per-tile BRAM-backed main memory | Done |
| `fpga_top` | `rtl/mesh/fpga_top.sv` | 15 | ZedBoard XC7Z020 wrapper; clock/reset; on-chip self-test | Done (synthesis deferred) |

## System Overview
- **Architecture**: Cache-Coherent Tiled Multicore on a 2D Mesh Network-on-Chip (NoC).
- **Configurations**:
  - **2×2 (4 CPU Tiles)**: Target for ZedBoard XC7Z020 FPGA implementation @ 100 MHz (10 ns clock).
  - **4×4 (15 CPU Tiles + 1 DMA Tile)**: Simulation configuration (WP §3.11, ruling B4).
- **Topology**: 2D Mesh with XY deterministic wormhole packet routing.
- **Flit Format**: 64-bit flit; 1-flit control packets, 9-flit cache-line packets (1 header + 8 data flits).
- **Line Granularity**: 64 Bytes (512 bits) per cache line.

## Mesh Geometry and Tile Mapping (WP §3.6)

The mesh is defined by **coordinates**, not by a hand-written peer table:

| Rule | Value | Source |
|---|---|---|
| Tile identity | `TILE_ID = N·X + Y` | WP §3.6 |
| X axis | west → east, `X = TILE_ID / N` | WP §3.6 |
| Y axis | south → north, `Y = TILE_ID % N` | WP §3.6 |
| N port | +Y (north) | WP §3.6 |
| S port | −Y (south) | WP §3.6 |
| E port | +X (east) | WP §3.6 |
| W port | −X (west) | WP §3.6 |
| Route order | **X first, then Y** (dimension order) | `rtl/router/router.sv` (XY route) |
| Home field (2×2) | `addr[12:11]` | WP §3.6 |
| Home field (4×4) | `addr[14:11]` | WP §3.6 |
| L2 set / L1 set | `addr[10:8]` / `addr[7:6]` | WP §3.6 |

The formula reproduces the normative 2×2 corner table exactly (T0:N,E / T1:S,E / T2:N,W / T3:S,W)
and extends it to the 4×4:

| Corner (4×4) | Coordinates | Active ports | Tie-off |
|---|---|---|---|
| T0 | (0,0) | N, E | S, W |
| T3 | (0,3) | S, E | N, W |
| T12 | (3,0) | N, W | S, E |
| T15 | (3,3) — the DMA slot | S, W | N, E |
| T1, T2 | (0,1), (0,2) | — | W |
| T4, T8 | (1,0), (2,0) | — | S |
| T7, T11 | (1,3), (2,3) | — | N |
| T13, T14 | (3,1), (3,2) | — | E |

A tied-off port is observable: its `in_valid` is 0 and its `out_ready` is 0, so the router can never
put a flit on it and its per-VC output credit stays at 4.

## Coherence & Memory Hierarchy
- **Coherence Protocol**: Directory-based MESI (4 stable L1 states + 5 transient states; 4 stable directory states + 4 transient states).
- **L1 Cache (Private)**:
  - 1 KB per tile (4 sets × 4 ways × 64 B).
  - Write-back, write-allocate.
  - Tree-PLRU replacement (3 bits/set).
- **L2 Bank (Shared, Distributed)**:
  - Static-NUCA distributed address interleaved across tiles.
  - 2 KB bank per CPU tile (8 sets × 4 ways × 64 B). Total L2: 8 KB (2×2), 30 KB (4×4, 15 CPU banks).
  - Write-back, write-allocate; Tree-PLRU replacement (3 bits/set).
  - Per-line word: `{valid, tag, dirty}` (23 bits at 2×2, 21 bits at 4×4).
  - **Bank Port Interface (R3 — frozen)**:
    - `req`: `valid`, `is_write`, `addr[31:0]`, `wdata[511:0]`, `wstrb[63:0]`, `source : bank_src_e`
    - `rsp`: `valid`, `rdata[511:0]`, `rstrb[63:0]`, `rlast`
    - `status`: `dtr_busy` (one transaction per bank, N4/N5)
    - `source` enum: `SRC_TAP` (mem_tap), `SRC_REMOTE` (NoC), `SRC_L1` (local L1) — R2 arbiter input
- **Directory**:
  - Separate full-map tracking array (32 entries per bank, 10 bits used @ 2×2, 24 bits used @ 4×4).
  - Directory Transaction Record (DTR) per bank tracks pending operations (5 codes) and evictions (4 sub-states).
- **Virtual Channels (4 VCs per port)**:
  - VC0: `REQ` (GETS, GETM, PUTS, PUTM, DMA_WRITE)
  - VC1: `FWD` (FWD_GETS, FWD_GETM)
  - VC2: `RESP` (DATA, DATAFWD, INVACK, UNBLOCK, PUTACK, DMA_ACK)
  - VC3: `INV` (INV)
  - Flow control: 4-bit credit counter (FIFO depth = 4 flits per VC).
- **Router Microarchitecture**:
  - 5-port module (LOCAL, N, S, E, W).
  - 4-stage pipeline: Route Compute (RC) → VC Allocation (VA) → Switch Arbitration (SA) → Switch Traversal (ST).
  - Arbitration: RESP > INV > FWD > REQ with 5-round age-escape threshold, port-granular output round-robin (derived 13-round fairness bound).

## The DMA Tile as a Coherence Consumer (WP §3.11)

The DMA tile is a **structural variant** of a CPU tile, not an identical tile: a core-less DMA engine
with two channels, a memory-mapped register file, an L1-lite cache (2 sets × 2 ways × 64 B), a NIC
and a router. It has **no L2 bank, no directory and no memory tap**. It is a consumer of coherence:
the directories of the other tiles track its copies exactly as they track an ordinary cache (WP §3.11).

| Property | Value | Source |
|---|---|---|
| Mesh slot | the **16th** tile of the 4×4 (T15); 15 CPU tiles + 1 DMA tile = 15 L2 banks | WP §3.11 |
| Home code of the DMA slot | **reserved / unmapped** — a request decoding to it is a protocol error (assertion A8.4) | WP §3.6 |
| Tile-local master port | the DMA's **register** port (the DMA has no core) | WP §3.11 (no core) |
| L1-lite | 2 sets × 2 ways × 64 B, **clean only** | WP §3.11 |
| DMA read | a **GETS** — it does not invalidate the other sharers | WP §3.11 |
| DMA write | a **DMA_WRITE** serviced with GETM semantics; the directory answers `DMA_ACK` | WP §3.11 |
| Ordering | the owner's write-back reaches the bank **before** the DMA's inline data | WP §3.11 |
| Eviction | the L1-lite **releases** an evicted line (PUTS) — the directory tracks the DMA tile's copy | WP §3.11 |
| Build gate | 4×4 simulation only; no DMA tile, no DMA home code and no DMA sharer arithmetic in the committed 2×2 build | Ruling B4 |

The DMA's NoC port is fire-and-forget while the router's LOCAL port is ready/valid, so
`rtl/dma/dma_mesh_tile.sv` carries a **TX shim FIFO** (depth 64) between the engine and the router;
the shim preserves the packet's VC per flit (the VC is taken from the header flit).

## L2 Bank Arbitration (R2 / R3 / B9)

The L2 bank serves three request sources: memory tap (fills/write-backs), remote NoC requests, and local L1 requests. The service order is **not fixed by the specification** (WP §12 item 9); **ruling B9** (WP §13 row AK) settles it: the arbitration is **per-source FIFOs of depth 4 with round-robin selection across sources**, and the `BANK_ARB_TAP_FIRST` priority parameter is **removed**. No source is preferentially served, including the tap. The implementation is `rtl/l2/l2_ctrl.sv` (`rr_ptr` round-robin over `ARB_L1`/`ARB_REMOTE`/`ARB_TAP`).
