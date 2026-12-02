# College Machine Formal Replay Package (`l1_dir` K=64 BMC)

Self-contained SymbiYosys package for running the Ruling D2 + Ruling B5 formal BMC (`K=64`) on `l1_mesi_ctrl` + `dir_ctrl`.

## Contents

- `l1_dir.sby` — SymbiYosys configuration (`mode bmc`, `depth 64`, `smtbmc boolector`) for `fml_l1_dir.sv`
- `l1_dir_lean.sby` — SymbiYosys configuration for `fml_l1_dir_lean.sv`
- `fml_l1_dir.sv` — 2-tile single-line formal harness (with `env_unblk_after_data` history flag)
- `fml_l1_dir_lean.sv` — **fallback model, not proof** (lean model, environment changed; 512-bit free inputs `c0d`/`c1d` and `mf0`/`mf1` 64×64 FIFOs removed, `env_no_ovf` replaced by `env_no_dual_req`)
- `sva_l1_dir.sv` — SVA assertions (including Ruling B5 `a2_2` A2.2a/A2.2b, `c_stale_bit_{0,1}` covers, and Ruling D2 `a_d2_unblk_before_req_{0,1}`)
- `rtl/pkg/tile_pkg.sv`, `rtl/l1/l1_mesi_ctrl.sv`, `rtl/directory/dir_ctrl.sv` — RTL under verification

## Expected Counts, RAM & Checkpoint

- **Expected elaborated `$check` counts (`fml_l1_dir.sv` and `fml_l1_dir_lean.sv`):** **40 `$check` cells = 34 asserts + 4 assumes + 2 covers** (`env_no_ovf` is replaced by `env_no_dual_req` in `fml_l1_dir_lean.sv`).
- **Cover reachability requirement:** Both covers (`c_stale_bit_0`, `c_stale_bit_1`) must each report **`"reached"`** in the college BMC run; a missing cover means the A2.2b relaxation is untested.
- **RAM needed:** `boolector` reached ~7.9 GB RSS (+ ~1.3 GB swap) at step 47–48 on `fml_l1_dir.sv`; **≥ 16 GB RAM (+ ≥ 16 GB swap)** is recommended to clear step 48 and push toward K=64.
- **Checkpoint:** **step 48: last failed point in the laptop run; passing it is required but not sufficient.**

## Run Command

```bash
export PATH="$HOME/.local/oss-cad-suite/bin:$PATH"
sby -f l1_dir.sby
# Lean variant (fallback model, not proof):
# sby -f l1_dir_lean.sby
```
