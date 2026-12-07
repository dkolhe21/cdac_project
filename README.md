# Cache-Coherent Tiled Multicore on a 2D Mesh NoC

SystemVerilog RTL and verification environment for a parameterisable, cache-coherent tiled
multicore fabric: private MESI L1 caches, distributed shared L2 banks, a distributed directory,
and a packet-switched 2D mesh NoC, plus cocotb directed tests, SVA formal harnesses, a Python
reference model, and a documentation gate.

## Status

| Area | State |
|---|---|
| RTL | Landed for **2×2** (4 CPU tiles) and **4×4** (15 CPU tiles + 1 DMA tile) |
| FPGA target | **2×2** on ZedBoard **XC7Z020** at 100 MHz |
| Synthesis (XC7Z020) | ⚠️ Runs but over budget — 277,324 LUTs vs 20k target; WNS −111.8 ns (~8 MHz). See [syn/fpga/SYNTHESIS_NOTES.md](syn/fpga/SYNTHESIS_NOTES.md) and [docs/10_PROJECT_REPORT.md §5](docs/10_PROJECT_REPORT.md). |
| 4×4 | **Simulation only** — no place-and-route, bitstream or board bring-up |
| DMA tile | **Gated**, 4×4 only, and not claimed as a project contribution |
| Formal | SVA harnesses and historical evidence under `tb_rtl_evidence/`; see `docs/06_VERIFICATION_PLAN.md` |
| CI | GitHub Actions (`.github/workflows/ci.yml`): the package gate, the docs gate and both lint runs on every push and PR |

## Architecture at a glance

- **Topology**: 2D mesh, XY deterministic wormhole routing, 5-port routers (LOCAL, N, S, E, W).
- **Flits**: 64-bit; 1-flit control packets, 9-flit cache-line packets (1 header + 8 body).
- **Line size**: 64 bytes (512 bits).
- **Virtual channels**: 4 per port — VC0 `REQ`, VC1 `FWD`, VC2 `RESP`, VC3 `INV`; credit flow control, FIFO depth 4.
- **L1**: 1 KB per tile (4 sets × 4 ways × 64 B), MESI with transient states, write-back/write-allocate.
- **L2**: 2 KB bank per CPU tile (8 sets × 4 ways × 64 B), distributed and address-interleaved.
- **Directory**: 32 entries per bank, full-map sharer vector, per-VC receive path.
- **Hierarchy**: `fpga_top` → `mesh_top` → `cpu_tile` × N² (+ `dma_mesh_tile` on 4×4). Each CPU tile contains L1, intra-tile mux, directory, L2 bank/adapter, NIC and router.

The full module map is in [`docs/00_ARCHITECTURE.md`](docs/00_ARCHITECTURE.md); the dependency
order is in [`docs/BUILD_ORDER.md`](docs/BUILD_ORDER.md).

## Repository layout

```
rtl/                  synthesizable RTL (pkg, l1, l2, directory, nic, router, mem_tap, tile, mesh, dma)
tb/                   cocotb testbenches (smoke, directed, ref_model)
tb_rtl_evidence/      SVA/formal evidence and directed-test logs
lint/                 canonical coding rules + Verilator wrapper
syn/fpga/             FPGA constraints (.xdc) only
scripts/              docs gate, package verifier, diagram build
docs/                 architecture, decision log, problem log, verification plan, report
white_papers/final/   authoritative specification package
REPORT.md, QUESTIONS.md   audit trail of the verification work
```

## Getting started

Requirements: Python 3 with cocotb and Icarus Verilog 13 for simulation, Verilator for lint,
SymbiYosys for formal, and Vivado for synthesis.

```sh
# Simulation (cocotb + Icarus)
make -C tb/smoke
make -C tb/directed                              # default: tb_l2_bank
make -C tb/directed MODULE=tb_l2_joint_direct    # dir_ctrl + l2_ctrl + l2_bank
make -C tb/directed MODULE=tb_l2_joint_mem       # with l2_mem_adapter + mem_tap

# Gates
python scripts/check_docs.py --docs docs --wp white_papers/final/FINAL_whitepaper_v3.0.md --build-order docs/BUILD_ORDER.csv
python scripts/verify_patch_set.py
python lint/check_rules.py --verilator
```

Re-run for this README on 2026-12-07: docs gate **47/47 PASS**, package gate **137 checks, 0 failures**.
The cocotb targets were not run here (cocotb/Icarus are not installed on this machine).

## Verification

- **Directed cocotb suites** for L2 bank, joint directory/L2 paths, memory adapter and others in `tb/directed/`.
- **SVA + SymbiYosys** bounded model checking, k-induction and mutation/negative controls, documented in [`docs/06_VERIFICATION_PLAN.md`](docs/06_VERIFICATION_PLAN.md).
- **Python reference model** in `tb/ref_model/` for transaction-level shadow comparison.
- **Gates**: documentation checker (47 checks) and package verifier (137 checks).

One evidence caveat: the committed K=128 SymbiYosys run under
`formal_history/` is historical (pre-B6) and failed on `a2_2`; it is preserved
for the audit trail, not as a current result.

## Limitations

- **FPGA fit**: the design synthesizes but exceeds the XC7Z020 LUT budget by 13.9×. The overflow is architectural (buffering sized for a larger device), not a synthesis-attribute issue. Re-architecture (Path A) is a 4–6 week scope; the project as committed is a **simulation-verified deliverable** (Path C).
- **Timing**: WNS −111.8 ns at the 100 MHz target (~8 MHz achieved). Any FPGA path needs pipelining, which is a re-architecture, not a pin change.
- **Formal verification**: the K=64 re-run is deferred to the college machine (no sby/yosys on this host). The `college-formal` branch is stale — it predates the Phase D and Phase F1 dir_ctrl unfreezes — and must be rebased before any formal run.
- **Interface refactor**: the long mesh_top port list is real debt; deferred until the FPGA path is decided.
- The 4×4 configuration is simulated only; the DMA track is gated.
- CI runs the Python gates and the lint only; the cocotb suites are run manually (they need cocotb + Icarus and take long).

## License

Apache-2.0. See [`LICENSE`](LICENSE).
