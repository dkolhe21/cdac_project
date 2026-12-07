# Formal verification history

This directory holds past formal verification runs that are no longer the
current state. Each subdirectory is a pinned snapshot with an explanation.

## sby_k128_2026-11-06_pre_B6 — the FAIL that drove B6

**Run date:** 2026-11-06, elapsed 4:30:44
**Result:** FAIL — `failed assertion fml_l1_dir.\u_sva.a2_2 at sva_l1_dir.sv:74.5-75.65 step 48`
(quoted verbatim from the run's `FAIL` file; the `\u` is the tool's own escape)

**Root cause:** the formal harness allowed the requester L1 to send UNBLOCK
while still in transient (SM_D), which the real L1 RTL never does. The
counterexample is a harness-assumption gap, not an RTL bug.

**Fix:** B6 added `env_unblk_installed` to `fml_l1_dir.sv` — an assumption
that UNBLOCK is only sent after DATA has been received and the L1 has
reached S/E/M.

**Current state:** the K=64 / K=128 BMC re-run with the B6 assumption is
deferred to the college machine (no sby/yosys/boolector on this host).
Expected: a2_2 clears with the assumption.

**What's kept here:** the FAIL text, status, and config.sby from the run.
The model/ and engine_0/ dirs (SMT solver state) are .gitignored — they
are transient and regenerable.

**Why it's kept:** reproducibility of the failure that drove a specific
fix. A future maintainer can see the assertion, the step, the harness
version, and verify the claim in the B6 commit message.
