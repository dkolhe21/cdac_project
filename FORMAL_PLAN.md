# Formal Verification Plan — assertions, environment, 20-core tournament, eqy

**Date:** 2026-12-08
**Tree:** branch `fpga/synthesis-tuning` at `0c849ed`
**Scope of this document:** what formal assets exist today, the exact environment, and the plan to
run a multi-engine portfolio on 20 cores with eqy as an equivalence gate. Nothing here was
executed beyond the environment check and the depth-5 smoke run recorded below.

---

## 0. Status in one table

| Item | Exact state |
|---|---|
| Last full BMC (K=64 target) | **OPEN** — reached depth **30/64**, 0 violations, no status file |
| Declared cells in source today | **37 asserts + 5 assumes + 2 covers** |
| Cells in the last elaborated run | **32 asserts + 4 assumes = 36 `$check` cells** (source is ahead of the run) |
| Spec set | 42 bound properties A1–A8 + 7 invariants I1–I7 = **49** |
| Categories with zero harness cells | **A4 (8), A5 (4), A6 (4), A8 (4), I1–I7 (7)** |
| Shallow run in this audit | depth 5 **PASS** in **2m20s** on 1 core |
| Toolchain | `sby v0.71-7`, Yosys 0.71+140, slang, boolector, bitwuzla, z3, eqy, super_prove (WSL OSS CAD Suite) |

---

## 1. Environment check (measured 2026-12-08)

| Resource | Exact value |
|---|---|
| CPU | Intel Core i7-14700, **28 logical CPUs** visible in WSL (20 physical cores + SMT) |
| RAM | **31 GiB total**, 29 GiB free at check |
| OS | WSL2, Ubuntu 22.04 |
| `sby` | v0.71-7-gb21f778 |
| `yosys` | 0.71+140 (slang plugin present) |
| SMT solvers | boolector, bitwuzla, z3 |
| ABC portfolio | `abc` engines via sby; `super_prove` binary present |
| `eqy` | EQY v0.71-3-gd35005d |
| `make` | **missing** (cocotb suites run through the Python runner API instead) |
| cocotb | 2.1.0.dev0 on the suite's Python 3.11 |

**Core budget for this plan:** use **20 of the 28 logical CPUs** for formal processes
(`taskset -c 0-19`), leaving 8 for the OS, editor and Vivado.
**Memory budget:** 31 GiB total → at most **8 concurrent deep BMC engines** at a 3.5 GiB cap each
(8 × 3.5 = 28 GiB), or 20 concurrent engines only for shallow/short tasks at ≤1 GiB each.

---

## 2. Assertion inventory we have today (exact)

### 2.1 `tb_rtl_evidence/sby_k64/sva_l1_dir.sv` — the checker

| Group | Cells | Exact names |
|---|---|---|
| A1 MESI invariants | 5 | `a1_1`, `a1_2`, `a1_3`, `a1_4a`, `a1_4b` |
| A2 directory invariants | 7 | `a2_1`, `a2_2`, `a2_3`, `a2_4`, `a2_6`, `a2_6b`, `a2_7` |
| A3 message protocol (half) | 4 | `a3_1_data`, `a3_1_dst`, `a3_1_fwd_state`, `a3_1_fwd_dst` |
| A7 FSM legality | 15 | `a7_dir_exit`; per L1 × 2 tiles: `a7_{0,1}_{isd,imd,smd,eia,mia}` (10); `a7_{0,1}_data`; `a7_{0,1}_ack` |
| D2 ruling (UNBLOCK ordering) | 2 | `a_d2_unblk_before_req_0/1` |
| Q29 ruling (one DATAFWD) | 2 | `a_datafwd_single_0/1` |
| Covers | 2 | `c_stale_bit_0/1` |
| **Total** | **35 asserts + 2 covers** | |

### 2.2 `tb_rtl_evidence/sby_k64/fml_l1_dir.sv` — the harness environment

| Kind | Count | Exact names |
|---|---|---|
| Asserts | 2 | `env_no_ovf`, `env_no_dir_oflow` |
| Assumes | 5 | `env_dir_rx_msg`, `env_dir_dst`, `env_unblk_after_data`, `env_q29_dfw_single_0`, `env_q29_dfw_single_1` |

### 2.3 Procedural checks embedded in RTL (`$error`, not SVA)

| File | Count | IDs |
|---|---|---|
| `rtl/directory/dir_ctrl.sv` | 3 | `A_DATAFWD_SINGLE`, `A_VALID_NONEVICT`, `A_B4_NO_DMA_2X2` |
| `rtl/mesh/mesh_top.sv` | 1 | `A_MESH_N` |
| `rtl/mesh/fpga_top.sv` | 1 | `A_FPGA_NO_DMA_2X2` |

These only fire in simulation (`ifndef SYNTHESIS`); they are not formal cells.

---

## 3. Coverage against the whitepaper (exact)

| Spec group | Spec count | In harness | Note |
|---|---|---|---|
| A1 | 5 | 4 IDs (5 cells) | A1.5 shared data equality missing |
| A2 | 7 | 6 IDs (7 cells) | A2.5 is coding style, not SVA-expressible |
| A3 | 6 | partial | DATA/FWD half only |
| A4 flow control | 8 | **0** | router/NIC not in the slice |
| A5 bounded liveness | 4 | **0** | not checkable by BMC |
| A6 data integrity | 4 | **0** | no L2 array / memory in the slice |
| A7 | 4 | 15 cells | category IDs map 1-to-many |
| A8 address/routing | 4 | **0** | no NIC/router in the slice |
| I1–I7 invariants | 7 | **0** | router/NIC properties |

The gap is **scope**, not solver power: more cores cannot add A4/A6/A8/I coverage.

---

## 4. Runtime reality (measured, not estimated)

| Point | Exact measurement |
|---|---|
| Depth 5, 1 core (this audit) | **140 s** wall (2m20s), PASS |
| Depth 30, prior run | **28m46s** wall at the last logged step, 0 violations (different machine) |
| Resume from step k | **not supported** — `sby -f` restarts; incremental solving exists only inside one solver process |

No exact projection for depth 64 is possible from these two points; it must be measured.

---

## 5. The 20-core tournament plan

### 5.1 What sby gives us (exact from `sby --help`)

```
-j <N>        maximum number of processes to run in parallel
--sequential  run tasks in sequence, not in parallel
```

So sby already runs engines/tasks in parallel by default and `-j 20` caps it at 20. There is no
shared state between engines: each is an independent search, and the first conclusive result wins.

### 5.2 Engine roster

| Engine | Mode | Role in the tournament |
|---|---|---|
| `smtbmc boolector` | bmc, prove | fast bit-level counterexample search |
| `smtbmc z3` | bmc, prove | different heuristic path; good default |
| `smtbmc bitwuzla` | bmc | arithmetic/wide-state alternative |
| `abc pdr` | prove | unbounded proof by IC3, no depth limit |
| `abc bmc3` | bmc | cheap deep bit-level search |
| `aiger suprove` | prove, live | portfolio prover for hard proofs |
| `super_prove` | prove | external ABC portfolio (already in the suite) |

### 5.3 Task decomposition (this is what makes 20 cores useful)

Split the checker by assertion group, one `.sby` per task, each with 2–3 engines:

| Task | Assertion groups | Engines | Concurrency |
|---|---|---|---|
| `t_a12` | A1 (5) + A2 (7) | boolector, z3, abc pdr | 3 |
| `t_a37` | A3 (4) + A7 (15) | boolector, z3, abc pdr | 3 |
| `t_d2q29` | D2 (2) + Q29 (2) | boolector, bitwuzla | 2 |
| `t_env` | env asserts (2) under the 5 assumes | boolector, z3 | 2 |
| `t_cover` | 2 covers | smtbmc z3 | 1 |

This launches **11 processes** at full depth; with `sby -j 20` there is room to add a second depth
ladder or a second solver per task. The constraint is memory, not cores: cap deep BMC at 8
concurrent processes (see §1).

### 5.4 Depth ladder with no resume

Because there is no checkpoint, use an escalating ladder and keep the artifacts:

```
depth 5  → 10 → 20 → 40 → 64
```

Each rung is a fresh run of the same task; a task stops at the first counterexample, and the VCD
(`engine_0/trace.vcd`) is copied aside before the next rung overwrites it. PDR runs (`abc pdr`)
have no depth ladder: give them a wall-clock timeout instead.

### 5.5 Launch sketch

```bash
source /home/vlsi/eda/oss-cad-suite/environment
cd /mnt/c/Users/VLSI-User/Downloads/synth/formal_run

# pin the formal team to 20 logical CPUs, then run the portfolio
taskset -c 0-19 sby -j 20 -f t_a12.sby &
taskset -c 0-19 sby -j 20 -f t_a37.sby &
taskset -c 0-19 sby -j 20 -f t_d2q29.sby &
taskset -c 0-19 sby -j 20 -f t_env.sby &
taskset -c 0-19 sby -j 20 -f t_cover.sby &
wait
```

Per-process memory guard inside each task shell:

```bash
ulimit -v 3670016   # 3.5 GiB in KiB
```

### 5.6 What this buys and what it does not

- **Buys:** throughput across assertion groups and solver diversity; a counterexample from any
  engine stops the group early; PDR can prove properties BMC cannot reach.
- **Does not buy:** a 20× faster single BMC run (each engine is single-threaded), shared solver
  state between engines, or any new assertion coverage.

---

## 6. eqy plan (equivalence, not acceleration)

### 6.1 What eqy is

`eqy` proves that two designs are functionally equivalent after matching their internal
partitions. It is **not** a BMC accelerator and it does **not** save or resume solver state.
It is the right tool for the RTL re-scope work, not for finishing the K=64 run.

### 6.2 Use cases in this project

| # | Gold | Gate | Purpose |
|---|---|---|---|
| E1 | current `dir_ctrl` | pipelined/re-scoped `dir_ctrl` | prove the timing fix changes no behavior |
| E2 | current `l2_bank` | BRAM-inferable `l2_bank` | prove the async-reset removal is behavior-preserving |
| E3 | current `intra_tile_mux` | FIFO-restructured mux | prove the queue change is equivalent |
| E4 | current `router` | single-FIFO router | prove the buffer change is equivalent |
| E5 | `N=2` elaboration | `N=2` after package edits | catch accidental geometry drift |

### 6.3 Minimal config template (one `.eqy` per pair)

```
[gold]
read_verilog -sv rtl_gold/pkg/tile_pkg.sv rtl_gold/directory/dir_ctrl.sv
prep -top dir_ctrl

[gate]
read_verilog -sv rtl_gate/pkg/tile_pkg.sv rtl_gate/directory/dir_ctrl.sv
prep -top dir_ctrl
```

Run: `eqy e1_dir_ctrl.eqy`

Partition matching may need hints (`match` / `partition` commands) for a heavily restructured
module; that is expected work, not a failure.

### 6.4 Gate rule

No re-scoped RTL is merged unless its eqy pair reports equivalent, and the directed cocotb
suites still pass (23/23 today).

---

## 7. Phases and exit criteria

| Phase | Work | Exit criterion |
|---|---|---|
| P0 | Land the post-5.2 harness run of the current subset | K=64 completes with 0 violations, or a real counterexample is triaged |
| P1 | Split into the 5 tasks of §5.3 and run the 20-core tournament | each task has a conclusive per-engine result |
| P2 | Add the missing spec categories (A4 credits, A6 data integrity, A8 routing, I1–I7) | new harness cells traced to WP IDs |
| P3 | eqy gates E1–E4 for the synthesis re-scope | every re-scoped module equivalent + TBs pass |
| P4 | Regression: shallow depth-5 as CI smoke | passes in ≤ 5 min |

P0/P1 can run today with the existing harness. P2 needs harness authoring (sv-formal work).
P3 depends on the re-scope.

---

## 8. Risks

- **Memory:** 8 deep BMC engines × 3.5 GiB = 28 GiB of 31 GiB; anything above that swaps or OOMs.
- **No resume:** a killed run loses its search; keep depth ladders and traces.
- **Assumptions:** all results are conditional on the 5 assumes in `fml_l1_dir.sv`; a proof is
  only as strong as they are.
- **Scope:** a green K=64 on this harness does not mean the 49 spec properties are proven.
- **eqy matching:** a restructured module can fail partition matching for non-functional reasons;
  budget time for match hints.

---

## 9. Measured results (2026-12-08, WSL OSS CAD Suite)

| Run | Config | Outcome |
|---|---|---|
| Shallow BMC | depth 5, boolector | **PASS** 2m20s |
| BMC K=64 solo | boolector, 12 GiB | reached **step 24**, 18m24s (stopped) |
| BMC portfolio | yices/boolector/z3/bitwuzla, 12 GiB each | **ERROR** 1h48m: bitwuzla OOM at depth 23; max depths boolector 28, bitwuzla 23, yices 19, z3 ~9 |
| PDR | `abc pdr`, 24 GiB | **TIMEOUT** 2h: frame 30, `PRV=15`, `T/O=19`, no trace |
| Portfolio prover | `aiger suprove`, 24 GiB | **FAIL**: counterexample for `a2_1` at step 45 (1h36m) |

### The `a2_1` counterexample (needs attribution)

Trace `formal_run/l1_dir_suprove/engine_0/trace.vcd`, decoded with `audit_run/trace_history.py`:

| Time | Event |
|---|---|
| 0 | reset state: DIR_I, both L1s I, owner 0 |
| 100 | L1_0 enters `L1_IS_D` (GETS) |
| 170 | directory `DIR_MEM_WAIT`, pending GETS |
| 300 | L1_0 gets DATA in E (`L1_E`), queues UNBLOCK |
| 320 | L1_0 silently upgrades to `L1_M` (store), sends UNBLOCK |
| 350 | directory `DIR_E`, owner 0, sharers `0001` |
| 370 | directory drops to **DIR_I**, sharers `0000`, while **L1_0 is still `L1_M`** |
| 400 | L1_1 enters `L1_IS_D` |

The mailbox head at the release is `MSG_PUTS` from **tile 1** while `owner = 0`. In
`rtl/directory/dir_ctrl.sv:821-830`, a PUTS in `DIR_E` releases the line only when
`h_src == owner`; a non-owner PUTS only clears its own sharer bit. The visible head alone
therefore does not explain the release (the head may lag the pop by a cycle). Attribution needs
one instrumented replay of `trace_tb.v` in xsim with a full VCD dump - no long solver run.
Two possible explanations, both worth knowing:
1. the directory releases on a non-owner release (RTL robustness bug), or
2. the owner L1 sent a PUTM/PUTS while remaining in `L1_M` (RTL L1 bug), or
3. the harness environment injected a message no conforming L1 could send (harness artefact).
