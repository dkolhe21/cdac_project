# Open spec questions

Format: `Q<n> | raised by | question | status`.
A question stays OPEN until it is answered in writing; an explicit `OPEN` marker is acceptable for the final audit.

## Q1 | m1t1 explorer (G1) | `dir_ctrl.sv` "port list unchanged" vs "commit as-is"

**Question.** The G1 worker step 3 says: commit `rtl/directory/dir_ctrl.sv` **as-is, port list unchanged**, and the G1 critic check says "dir_ctrl.sv port lines unchanged vs main". But the worktree file `rtl/directory/dir_ctrl.sv` already differs from `main` in its port area *before* any G1 action:

| | `git show main:rtl/directory/dir_ctrl.sv` | worktree |
|---|---|---|
| header | `module dir_ctrl import tile_pkg::*; (` (line 8) | `#( parameter bit DMA_EN = 1'b0 )` (lines 8-10) |
| ports | `bank_req_valid`, `bank_req_is_write`, `bank_req_addr`, ... (lines 8-42) | adds `output logic bank_req_dirty` (line 17) |
| ports | ... `output logic dtr_busy` (line 41) | adds `output logic valid_o` (line 45) |

So a commit containing that file as-is necessarily carries those three port-area additions relative to `main`, and the critic's literal check "port lines unchanged vs main" cannot be satisfied simultaneously with "commit as-is".

**Recommended resolution (needs confirmation).** The hard rule "do not change the port list of `rtl/pkg/tile_pkg.sv`, `rtl/l1/l1_mesi_ctrl.sv`, `rtl/directory/dir_ctrl.sv`" is a rule on **this project's actions**, i.e. no step in G1..P6 may *itself* edit a port list. The G1 step therefore commits the file **byte-identical** to the pre-existing worktree state and adds nothing to the port area. The checkable criterion is byte identity with the pre-G1 worktree file, not equality with `main`:

```
md5sum rtl/directory/dir_ctrl.sv                      # worktree -> 99e687bfbdc963c52fe36f14866f7409
git show rtl-build:rtl/directory/dir_ctrl.sv | md5sum # committed -> must be identical
```

**Status:** OPEN - awaiting confirmation from the project owner / orchestrator. The worker proceeds with the byte-identity interpretation unless told otherwise; it does not modify the file.

## Q2 | m1t1 explorer (G1) | Acceptance command `git log --diff-filter=D --name-only rtl-build` cannot be empty

**Question.** The G1 acceptance criterion is literally "`git log --diff-filter=D --name-only rtl-build` -> empty". Measured on this repo at HEAD `6ce3ae0`:

```
$ git log --diff-filter=D --name-only main | wc -l
715
$ git log --diff-filter=D --name-only main..HEAD | wc -l
0
```

`main` already contains 9 historical deletion commits (`ca52bd3`, `937fa3a`, `9ae963f`, `7d4427b`, `0470d41`, `e3dd06e`, `dd089d0`, `39f9ffc`, `5fd5e46`), so the **unscoped** form prints 715 lines no matter what G1 does. The scoped form `main..rtl-build` is empty, and `git show --diff-filter=D --name-only HEAD` (the G1 commit itself) is empty.

**Recommended resolution (needs confirmation).** Use the scoped check `git log --diff-filter=D --name-only main..rtl-build` (and/or `git show --diff-filter=D --name-only HEAD`) as the "no deletions" acceptance; treat the unscoped 715-line output as pre-existing history, not a G1 regression. Every later milestone (m8, m9) quotes the same unscoped form and should be read the same way.

**Status:** OPEN - awaiting confirmation. No destructive action is implied either way.

## Q3 | m1t1 explorer (G1) | FROZEN hash for `rtl/pkg/tile_pkg.sv` is the concurrent (uncommitted) hash

**Question.** The G1 worker step 2 requires the three FROZEN entries to be "md5sum of the CURRENT worktree content". For `rtl/pkg/tile_pkg.sv` the worktree content carries the concurrent, **not mine** `BANK_ARB_TAP_FIRST` removal, so the FROZEN line must be `6e8f3b414943fd81f365554cace0f095`, while the committed `main` version of that file hashes `b6ece1864f1ce6ddf5b6976775d34485`. Consequence, measured in a scratch clone after the rehearsal commit:

```
$ md5sum -c rtl/FROZEN.md5
rtl/pkg/tile_pkg.sv: FAILED
rtl/l1/l1_mesi_ctrl.sv: OK
rtl/directory/dir_ctrl.sv: OK
md5sum: WARNING: 1 computed checksum did NOT match
```

In the real (dirty) worktree the same command prints 3x OK, because the concurrent `tile_pkg.sv` edit is present on disk.

**Recommended resolution (needs confirmation).** This is the intended consequence of the plan's wording plus "`rtl/pkg/tile_pkg.sv` is concurrent/not mine and must not be committed in G1". It resolves as soon as the owner of the `tile_pkg.sv` edit commits it. G1's acceptance is measured in the dirty worktree (3x OK); the auditor should not treat the clean-clone `tile_pkg` FAILED as a G1 defect, and should re-check after the concurrent edit is committed.

**Status:** OPEN - awaiting confirmation.

**UPDATE (m2t2 worker, G2): Q3 IS NOW RESOLVED.** While G2 was running, the owner of the
concurrent `tile_pkg.sv` edit committed it as `fe06b1e` ("tile_pkg: remove BANK_ARB_TAP_FIRST
(ruling B9); no port change", `rtl/pkg/tile_pkg.sv | 2 --`, 1 file changed). G2's own commit
`9ba0361` is a child of `fe06b1e` and changes only `scripts/verify_patch_set.py`. The FROZEN
manifest's `tile_pkg.sv` hash now matches the committed blob, so a clean export of `rtl-build`
is self-consistent for the first time:

```
$ rm -rf /tmp/opencode/m2t2_clean && mkdir -p /tmp/opencode/m2t2_clean
$ git archive rtl-build | tar -x -C /tmp/opencode/m2t2_clean
$ cd /tmp/opencode/m2t2_clean && md5sum -c rtl/FROZEN.md5
rtl/pkg/tile_pkg.sv: OK
rtl/l1/l1_mesi_ctrl.sv: OK
rtl/directory/dir_ctrl.sv: OK
clean_export_frozen_exit=0
```

Q3 can be closed by the project owner. Q6 (the "lint -> 49/49" string depending on the
uncommitted `lint/check_rules.py` edit) is unaffected and remains OPEN.

## Q4 | m1t2 worker (G1) | Worker notes on Q1/Q2/Q3 after executing G1

**Q1 (port list vs "as-is").** G1 executed the byte-identity interpretation recommended in Q1: `rtl/directory/dir_ctrl.sv` was staged and committed byte-identical to its pre-G1 worktree content (md5 `99e687bfbdc963c52fe36f14866f7409`, verified with `git show rtl-build:rtl/directory/dir_ctrl.sv | md5sum` == `md5sum rtl/directory/dir_ctrl.sv`). G1 itself changed zero bytes of that file and added zero ports. The `DMA_EN` parameter, `bank_req_dirty` and `valid_o` additions relative to `main` are pre-existing concurrent work, committed as-is because step 3 mandates "commit `rtl/directory/dir_ctrl.sv` as-is". The critic's literal "port lines unchanged vs main" check is therefore not satisfiable simultaneously with "as-is"; the checkable criterion G1 satisfies is byte identity with the pre-G1 worktree file.

**Q2 (deletion-check form).** Measured after the G1 commit: `git log --diff-filter=D --name-only rtl-build | wc -l` -> 715 (all inherited from `main`'s 9 historical deletion commits, unchanged by G1); `git log --diff-filter=D --name-only main..rtl-build | wc -l` -> 0; `git show --diff-filter=D --name-only HEAD | wc -l` -> 0; `git diff --name-status main..rtl-build` lists exactly the six in-scope paths with no `D` entries. G1 introduced zero deletions. The auditor should read the scoped forms as the G1-introduced check.

**Q3 (FROZEN tile_pkg hash).** `rtl/FROZEN.md5` was regenerated from the CURRENT worktree content, so the `rtl/pkg/tile_pkg.sv` line carries the concurrent (uncommitted) hash `6e8f3b414943fd81f365554cace0f095`. `md5sum -c rtl/FROZEN.md5` -> 3x OK in this dirty worktree. On a clean checkout of `rtl-build` the tile_pkg line will read FAILED until the concurrent `BANK_ARB_TAP_FIRST` edit is committed by its owner; `rtl/pkg/tile_pkg.sv` was deliberately NOT committed by G1 (it is concurrent/not-mine).

**Status:** OPEN - Q1/Q2/Q3 remain open for the project owner; Q4 records the worker's measured evidence for each. No destructive action is implied.

## Q5 | m1t4 challenger (G1) | Independently re-verified answers to Q3 and Q1 on the committed tree

**Q3 (FROZEN tile_pkg hash) — independently re-verified, not merely inherited.** The challenger re-ran the manifest check against two *clean* `git archive` exports (not the dirty worktree), to separate "G1 committed a broken manifest" from "the manifest is intentionally ahead of the tree":

```
$ cd .teamwork/scratch/m1t4/exp_build && md5sum -c rtl/FROZEN.md5
rtl/pkg/tile_pkg.sv: FAILED
rtl/l1/l1_mesi_ctrl.sv: OK
rtl/directory/dir_ctrl.sv: OK
md5sum: WARNING: 1 computed checksum did NOT match
exit=1

$ cd .teamwork/scratch/m1t4/exp_main && md5sum -c rtl/FROZEN.md5
rtl/pkg/tile_pkg.sv: OK
rtl/l1/l1_mesi_ctrl.sv: OK
rtl/directory/dir_ctrl.sv: FAILED
rtl/l2/l2_bank.sv: FAILED
rtl/l2/l2_ctrl.sv: FAILED
md5sum: WARNING: 3 computed checksums did NOT match
exit=1
```

Reading: on a clean checkout `rtl-build` fails **1 of 3** hashes (the concurrent `tile_pkg.sv` line), while `main` fails **3** hashes on its own clean checkout. `rtl-build` is strictly closer to a self-consistent tree than `main` was. The G1 commit therefore did not introduce the failure — it reduced it from 3 mismatches to 1, and the single remaining mismatch is exactly the concurrent `tile_pkg.sv` edit that Q3 says is deliberately not committed by G1.

**Operational caveat (unchanged, still open).** `WAKE_UP.sh:65-71` hard-aborts (`exit 1`) when `md5sum -c rtl/FROZEN.md5` fails, so a clean checkout of `rtl-build` cannot pass `WAKE_UP.sh` until the `tile_pkg.sv` owner commits that edit. This is a consequence of the plan's "hash the CURRENT worktree" wording, not of G1's commit scope, but it is a real gate and must be re-checked once the concurrent edit lands.

**Q1 (port area vs "as-is") — independently re-verified.** The challenger's clean-export diff of `main` vs `rtl-build` for the three frozen files shows exactly one file changed, and its committed blob is byte-identical to the pre-G1 worktree copy:

```
$ git show rtl-build:rtl/directory/dir_ctrl.sv | md5sum
99e687bfbdc963c52fe36f14866f7409  -
$ md5sum rtl/directory/dir_ctrl.sv
99e687bfbdc963c52fe36f14866f7409  rtl/directory/dir_ctrl.sv
$ grep -n dir_ctrl .teamwork/scratch/m1t2/dirt_hashes_before.txt
9:99e687bfbdc963c52fe36f14866f7409  rtl/directory/dir_ctrl.sv
```

The three port-area deltas vs `main` (`DMA_EN` parameter, `bank_req_dirty`, `valid_o`) are therefore pre-existing concurrent work, carried in unchanged. G1 added **zero** ports and changed **zero** bytes of the file's port area. The frozen-file guard is satisfied in the only checkable sense that G1 could satisfy it: no G1 action altered a port list.

**Status:** OPEN - Q1/Q2/Q3 remain open for the project owner; this entry records the challenger's independent re-verification of Q1 and Q3 against the committed tree and adds the `WAKE_UP.sh` operational caveat to Q3. No destructive action is implied.

## Q6 | m1t5 auditor (G1) | The acceptance string "lint -> 49/49" depends on the UNCOMMITTED concurrent `lint/check_rules.py` edit

**Question.** The G1 acceptance criterion is literally "`python3 lint/check_rules.py --verilator`
-> RESULT: PASS - 49/49 coding-rule checks passed". Measured on a clean `git archive rtl-build`
export, the same command prints **48/48**, not 49/49:

```
$ rm -rf /tmp/opencode/aud_g1_clean && mkdir -p /tmp/opencode/aud_g1_clean && git archive rtl-build | tar -x -C /tmp/opencode/aud_g1_clean
$ cd /tmp/opencode/aud_g1_clean && python3 lint/check_rules.py --verilator 2>&1 | tail -3
[PASS] CR25  dir_ctrl         no match
RULES: 25 canonical rules in coding_rules.json
RESULT: PASS - 48/48 coding-rule checks passed

$ cd /tmp/opencode/aud_main && python3 lint/check_rules.py --verilator 2>&1 | tail -3
RESULT: PASS - 48/48 coding-rule checks passed
```

Cause, measured:

```
$ git show rtl-build:lint/check_rules.py | grep -n "ELAB_L2"     # committed script has no ELAB block
(none)
$ git ls-tree rtl-build lint/
100644 blob 79be696c06bfc7c4bb3fa5272f2ad59f2d293314	lint/check_rules.py
100644 blob f65edbce81d92ed9aa1067f1ce68dde0c03ddf9a	lint/coding_rules.json
$ git status --porcelain | grep -E "lint/"
 M lint/check_rules.py
?? lint/verilator.vlt
```

The 49th check (`ELAB_L2_V l2_ctrl+l2_bank`) exists only in the **uncommitted** concurrent
`lint/check_rules.py` edit, together with the **untracked** `lint/verilator.vlt`. The plan lists
`lint/check_rules.py` explicitly as preserved concurrent/not-mine dirt that G1 must NOT commit, so
G1 was right to leave it alone. In the working tree the acceptance command therefore prints 49/49
(as recorded in REPORT.md), and a clean checkout prints 48/48 — one check fewer, both PASS.

**Recommended resolution (needs confirmation).** Read the m8/m9 lint acceptance as "lint PASSes",
and treat the exact `49/49` count as worktree-dependent until the owner of the concurrent
`lint/check_rules.py` edit commits it (at which point a clean checkout also prints 49/49). This is
the same class of risk as Q3 (`tile_pkg.sv`): the acceptance string is only reproducible while the
concurrent edit stays in the worktree. Neither Q3 nor Q6 is a G1 defect; both must be re-checked
after the concurrent edits land.

**Status:** OPEN - awaiting confirmation. No destructive action is implied.

## Formal verification — deferred (out of scope until further notice)

Formal is OUT OF SCOPE until further notice. Do NOT run sby / yosys / boolector; no new formal runs.
The following formal items are **deferred to the college machine**:

- **a2_2** (A2.2 sharer accuracy formal result; see tb_rtl_evidence/FORMAL_*; K=64 status OPEN) — deferred to the college machine.
- **D2 SVA** (ruling D2: UNBLOCK may leave the L1 late, but before any later request; corresponding SVA/formal check) — deferred to the college machine.
- **step 5.2** (P5.2: replace formal `assume`s about missing credit with real credit logic; re-run formal on the new design) — deferred to the college machine.

(Recorded per user instruction; no formal tooling invoked.)

## Q7 | m2t2 worker (G2) | "new total = 134 + 3 new checks" (=137) vs "three added checks" (=136) — ruling used

**Question.** The G2 milestone asks for three things that cannot all hold at once:

* (a) remove the S2c HTML-sync check  -> **-1** check;
* (b) add "J7 (B9/B10 ruling text)" plus the "D1 and D3 row checks" -> **+3** checks if J7 is one
  check covering both B9 and B10, **+4** if B9 and B10 are two separate checks (`J7` + `J7b`);
* (c) acceptance: "new total = **134 + 3 new checks**" (= **137**) AND "explicit offset/subtraction
  for the added J7/D1/D3 checks" (an offset of **-3**).

(a)+(b) give 134 - 1 + 3 = **136**, which contradicts the acceptance number 137. 137 needs
134 - 1 + 4, i.e. four checks added against one removed.

**Ruling applied (variant B, the recommended option in the m2t1 context packet).** B9 and B10 are
checked as two separate checks — `J7` (ledger row **AK**, ruling B9) and `J7b` (ledger row **AL**,
ruling B10) — which is also the house style of this script (`P1b`, `P3b`, `I7b`, `I7c`, `G1a`…).
Together with `D1` (row **AM**) and `D3` (row **AN**) that is 4 checks added, 1 removed, so the
gate runs **137** — matching the acceptance number — and the J1/J2 count guards subtract an
explicit offset of **3** (`_CHECKS_BEYOND_QUOTE = 3`), matching the acceptance's "-3" wording.
`WORK_BREAKDOWN_16.md` and `SLICE_16_1.md` keep their 134/134 quotes and were not edited.

The alternatives were rejected: variant A (one J7 for B9+B10) totals 136, not the accepted 137;
variant C (also dropping S2a/S2b) totals 134 but deletes two checks the task did not ask to
remove (scope creep).

**Status:** OPEN - the ruling above is the worker's implementation choice; it is fully reversible
by collapsing `J7b` into `J7` and changing the offset to 2. No destructive action is implied.

## Q8 | m2t2 worker (G2) | The no-flags run crashed before any check (`--dir` had no default)

**Question.** The G2 goal says "scripts/verify_patch_set.py runs to PASS with no flags", but the
pre-G2 script had no default for `--dir`, so a bare invocation died inside the `path()` helper
before the first check could run:

```
$ python3 scripts/verify_patch_set.py
TypeError: expected str, bytes or os.PathLike object, not NoneType at scripts/verify_patch_set.py:65
EXIT=1
```

(the same crash for `--partial` alone). Making the goal literally true therefore required a
default, which is a behaviour change beyond "remove the S2c check and the --build-script
requirement".

**Ruling applied.** `--dir` now defaults to `<repo>/white_papers/final` (derived from
`__file__`, so it works from any CWD). A bare run now executes the full non-partial package set
(the same set as `--dir white_papers/final`) and prints `RESULT: PASS - 137/137 checks passed`.
Any explicit `--dir` / `--wp` / `--spec` still overrides the default.

**Status:** OPEN - needs confirmation that a repository-relative default is the intended
behaviour for later milestones (m3-m9 also invoke the gate).

## Q9 | m2t3 critic (G2) | The gate passes only in the dirty worktree: rows AM/AN and the 134/134 slice quote are NOT on the branch

**Question.** G2 adds the D1 and D3 row checks against ledger rows **AM** and **AN** of
`white_papers/final/FINAL_whitepaper_v3.0.md`, and the plan asserts that those rows exist. They
exist only in the UNCOMMITTED working-tree copy of the white paper (4 added lines: row AM, a blank
line, row AN, a blank line) - the committed blob on `rtl-build` has neither row:

```
$ git show HEAD:white_papers/final/FINAL_whitepaper_v3.0.md | grep -c -F -- "**AM**"
0
$ git show HEAD:white_papers/final/FINAL_whitepaper_v3.0.md | grep -c -F -- "**AN**"
0
$ grep -c -F -- "**AM**" white_papers/final/FINAL_whitepaper_v3.0.md     # working tree
1
$ grep -c -F -- "**AN**" white_papers/final/FINAL_whitepaper_v3.0.md     # working tree
1
```

The same applies to the slice's quoted count: the working-tree `SLICE_16_1.md` says "still reports
134/134" (the G2 baseline the J1/J2 guards expect) while the committed one says "135/135". A clean
export of the branch therefore does not pass the gate:

```
$ git archive rtl-build | tar -x -C /tmp/opencode/m2t3_clean
$ cd /tmp/opencode/m2t3_clean && python3 scripts/verify_patch_set.py --dir white_papers/final
RESULT: FAIL - 132/137 checks passed
[FAIL] S2a    HTML contains 19 cards                                       found 6
[FAIL] S2b    HTML carries the new LLD-2 / LLD-3 content                   EI_A --> EI_A, PUTS from owner, cancel the forward
[FAIL] D1     D1: ledger row AM carries the A2.4/A2.7 wording (...)        ledger row AM not found
[FAIL] D3     D3: ledger row AN records the 5-round age-escape threshold   ledger row AN not found
[FAIL] J2     the count the slice's exit criteria quote equals ...          slice quotes 135; verifier runs 134
```

**Assessment.** NOT a G2 defect: the G2 worker changed exactly one file
(`scripts/verify_patch_set.py`) and was explicitly forbidden from touching `white_papers/` or
`docs/`; the uncommitted white-paper / slice edits are pre-existing concurrent dirt that was
already dirty at G1. The G2 acceptance command in the working tree passes 137/137 and the gate
SCRIPT itself is correct (the D1/D3 checks genuinely fail when the anchors are absent - proved on
scratch copies).

**Open for the lead.** Two sub-questions for m9 (and for whoever owns the paper edits):

1. Who owns the white-paper ledger rows **AM**/**AN** and the 134/134 slice quote, and in which
   commit do they land? Without them the branch alone cannot pass its own gate.
2. The committed `SLICE_16_1.md` quotes 135/135 while the working tree quotes 134/134 - which of
   the two is the intended quote after G2? (The G2 ruling pins the quote at 134/134 and reconciles
   the gate with an explicit -3 offset, so the 134/134 text is the intended one; the committed
   135/135 text is stale relative to the G2 gate.)

**Status:** OPEN - no action taken by this track (read-only over the paper).

## Q10 | m2t5 auditor (G2) | Independent confirmation of Q9, plus the 48/49 lint counterpart

**Question.** The auditor re-measured Q9 from scratch on a clean `git archive rtl-build` export and
confirms it exactly, and found the same ownership split for the lint acceptance string.

```
$ cd /tmp/opencode/m2t5_clean && python3 scripts/verify_patch_set.py --dir white_papers/final
RESULT: FAIL - 132/137 checks passed
[FAIL] S2a    HTML contains 19 cards                                       found 6
[FAIL] S2b    HTML carries the new LLD-2 / LLD-3 content                   EI_A --> EI_A, PUTS from owner, cancel the forward
[FAIL] D1     D1: ledger row AM carries the A2.4/A2.7 wording (...)        ledger row AM not found
[FAIL] D3     D3: ledger row AN records the 5-round age-escape threshold   ledger row AN not found
[FAIL] J2     the count the slice's exit criteria quote equals ...          slice quotes 135; verifier runs 134
EXIT=1
$ cd /tmp/opencode/m2t5_clean && python3 lint/check_rules.py --verilator | tail -2
RESULT: PASS - 48/48 coding-rule checks passed
```

The clean export's gate is 132/137 for two independent reasons, neither of them a G2 defect:

1. **White paper (Q9).** Ledger rows **AM**/**AN** and the 134/134 slice quote are uncommitted
   concurrent dirt. G2 was forbidden to commit them.
2. **HTML artifact.** The committed `white_papers/final/diagrams_rendered.html` predates the
   19-card layout (`found 6`), while the working-tree copy is deleted, so S2a/S2b are *skipped*
   (counted PASS) in the dirty tree and *fail* in the clean export. Also pre-existing dirt, also
   not G2's to fix.

**Assessment.** NOT a G2 defect and NOT a fabrication: the G2 gate SCRIPT is correct and its new
checks are genuine - the auditor's own tamper probe on scratch COPIES shows J7/J7b/D1/D3 each
failing exactly their own check when their anchor text is removed, and the PRE-G2 gate
(`git show a0dd275:scripts/verify_patch_set.py`) PASSES those same tampered copies at 134/134.
The 49/49 lint acceptance string likewise depends on the uncommitted `lint/check_rules.py`
(inherited from G1's Q6): the clean export lints at 48/48 because the 49th check
(`ELAB_L2_V`) lives in that uncommitted file.

**Open for the lead (same as Q9, plus one item).** In addition to Q9's two sub-questions:

3. The `lint/check_rules.py` ELAB_L2/ELAB_L2_V addition must be committed by whoever owns
   `lint/` before the m9 "lint -> 49/49" acceptance string is reproducible from a clean checkout.

**Status:** OPEN - no action taken by this track (read-only over the paper and over `lint/`).

## Q11 | m3t2 worker (P1) | The joint test's SystemVerilog top has no home in the repo

**Question.** Step 1.4 asks for a joint test of `dir_ctrl + l2_ctrl + l2_bank` in the new file
`tb/directed/tb_l2_joint.py`. A cocotb test needs a SystemVerilog top (the three RTL blocks
plus the R3 adapter between `dir_ctrl`'s frozen bank port and `l2_ctrl`'s REM source), but the
m3t2 file list is `rtl/l2/l2_bank.sv`, `rtl/l2/l2_ctrl.sv`, `tb/directed/tb_l2_bank.py`,
`tb/directed/tb_l2_joint.py`, `tb/directed/Makefile`, `REPORT.md`, `ram.log`, `QUESTIONS.md` —
there is no `tb/directed/*.sv` path in it, so a new repo file for the top is out of scope.

**Ruling applied.** `tb/directed/Makefile` GENERATES the top into `$(SIM_BUILD)/tb_l2_joint.sv`
(`sim_build_joint/`, gitignored by the pre-existing `sim_build*/` rule) and compiles it as a
prerequisite of the simulator image. The committed test stays a single `.py`; the wrapper is
reproducible from the Makefile and is never part of a commit.

**Question for the owner.** Should the wrapper become a committed repo file (e.g.
`tb/directed/tb_l2_joint.sv`) in a later milestone, so that the joint bench can be edited
directly instead of through a Makefile `define`? As long as the worker's file list is the one
above, the generated top is the only option.

**Status:** OPEN - no action implied; the joint suite is green with the generated top.

## Q12 | m3t2 worker (P1) | How does `dir_ctrl` drive the DTR interface of `l2_ctrl`?

**Question.** `l2_ctrl` exposes a DTR interface to the directory (`dtr_set_valid`,
`dtr_set_op`, `dtr_set_addr`, `dtr_clear` in; `dtr_busy`, `dtr_pending_op`, `dtr_addr` out),
but `dir_ctrl` (frozen, port list unchanged) has no such port: it computes its own
`dtr_busy = (state != DIR_I)` and never sees the bank's DTR. In the joint top the DTR inputs
of `l2_ctrl` are therefore tied off (`dtr_set_valid=0`, `dtr_clear=0`) and its DTR outputs are
left unconnected.

**Question for the owner.** Is the intended integration for `dir_ctrl` to drive
`l2_ctrl.dtr_set_*` / `dtr_clear` in a later milestone (which needs a port change on the
frozen `dir_ctrl`), or is `l2_ctrl`'s DTR meant to stay internal to the L2 tile (and the
directory's own `dtr_busy` is the authoritative one)? The joint test cannot answer this
without a port change on a frozen file.

**Status:** OPEN - the joint suite ties the DTR off and does not depend on it; P2 (DIR_EVICT)
may need the answer.

## Q13 | m3t2 worker (P1) | The R3 adapter of the joint test holds one request and maps everything onto the REM source

**Question.** `dir_ctrl`'s R3 bank port has no ready: it pulses `bank_req_valid` for exactly
one cycle, while `l2_ctrl`'s source queues are ready/valid FIFOs. The joint test therefore
needs an adapter, which lives in the generated top:

1. the one-cycle `bank_req_valid` pulse is latched and held until `l2_ctrl` takes it, and the
   answer (`bank_rsp_valid` / `bank_rsp_rdata`) is forwarded back only for a READ (a write
   answer is dropped, so the directory never sees a spurious response);
2. the whole port is mapped onto `l2_ctrl`'s REM source, because `dir_ctrl` drives
   `bank_req_source = SRC_REMOTE` on every path it has today;
3. the adapter holds ONE directory request. The directory issues at most one bank request per
   directory transaction, but the PUTM path does not wait for the bank answer, so a second
   `bank_req_valid` pulse that arrives while the first request is still in flight would be
   dropped by the adapter. The joint test avoids this by waiting for the adapter to go idle
   between the PUTM and the following GETS.

**Question for the owner.** In the real integration (mesh_top, P5) the bank port needs either
a ready/valid handshake on the R3 port (a port change on the frozen `dir_ctrl`) or a
multi-entry request queue in front of `l2_ctrl`. Which of the two is intended?

**Status:** OPEN - the joint suite is green with the single-entry adapter; the question only
matters once the bank port is connected for real.

**Update (m3t2 worker re-dispatch, gate finding F1).** Point 3 was a DEFECT, not a test
convention: the one-deep holding register silently dropped the second of two consecutive
directory bank requests (a dropped dirty write-back = lost data). The adapter now queues the
directory's requests in a depth-8 FIFO and raises a sticky overflow flag when a request does
not fit (joint tests J5/J6/J7 pin this). The question above therefore stays open in its
"real integration" form - the adapter's queue is a testbench workaround for the missing
backpressure, not a contract the RTL may rely on: in mesh_top the bank port still needs either
a ready/valid handshake on the R3 port or an equivalent multi-entry queue in front of
`l2_ctrl`. The overflow flag makes the limit observable (9 requests buffered: 8 queued + 1 in
flight) instead of silent.

## Q14 | m3t2 worker (P1) | R2: the frozen bank port has no invalidate input and `dir_ctrl` has no victim path - who owns DIR_EVICT?

**Question (lead decision needed before P2).** P2 needs a write-back of an evicted line, but
the current interfaces cannot carry it:

1. the frozen bank port (`rtl/l2/l2_bank.sv:25-45`, identical to
   `tb_rtl_evidence/directed_l2_arb/mock_l2_bank.sv`) has NO invalidate input: the bank can
   only drop a line by overwriting the way with a new fill. That is consistent with B10 (which
   is about the DIRECTORY's Valid bit, `rtl/directory/dir_ctrl.sv:713-732`), but it means a
   DIR_EVICT cannot ask the bank to drop a line;
2. `l2_ctrl` exposes the victim's `dirty` / `tag` / `data` (`rtl/l2/l2_bank.sv:175-185`), but
   `dir_ctrl` has NO victim input and no DIR_EVICT implementation
   (`rtl/directory/dir_ctrl.sv:488`: `default: pop = 1'b1; // DIR_EVICT unreachable this round
   (OI-7)`);
3. `rtl/directory/dir_ctrl.sv` is byte-frozen (`rtl/FROZEN.md5`), so step 2.1 has to live in
   `l2_ctrl` - but `l2_ctrl` cannot command the directory without the DTR interface that
   Q12 asks about.

**Decision needed:** where does DIR_EVICT / WRITE_BACK live in P2 - (a) inside `l2_ctrl`
(using the DTR interface of Q12, with the victim data it already exposes), (b) as a port
change on the frozen `dir_ctrl` (unfreeze `rtl/directory/dir_ctrl.sv`), or (c) as a separate
write-back source (the TAP source of `l2_ctrl`)? And does the bank need an invalidate input
(the frozen port list would have to grow, which breaks the byte-identical port standard that
`mock_l2_bank.sv` pins), or is "evict = overwrite with the next fill" acceptable for P2?

**Status:** OPEN - blocked for P2 only; step 1.4 (joint coherence test) is not affected.

## Q15 | m1t1 explorer re-dispatch (G1, third pass) | The literal G1 acceptance command `git show --stat HEAD` no longer shows the six G1 paths

**Question.** The G1 acceptance criterion is literally "`git show --stat HEAD` lists exactly the six
in-scope paths and no deletions", and the Critic track's check is "`git diff --name-status
main..rtl-build` must list only the six in-scope paths". Since G1 landed, **six further commits
were added on top of it** (`fe06b1e` tile_pkg, `9ba0361` G2 gate, `45fa59b` P1 1.2, `d93a853`
P1 1.3, `60f42aa` P1 1.4, `9ed0693` P1 1.4 rework), so the branch tip is now `9ed0693` and both
literal commands measure the WRONG commit:

```
$ git show --stat HEAD | tail -8
 rtl/l2/l2_bank.sv          |   2 +
 rtl/l2/l2_ctrl.sv          |   8 +++
 tb/directed/Makefile       |  97 ++++++++++++++++---------
 tb/directed/tb_l2_joint.py | 174 +++++++++++++++++++++++++++++++++++++++++++++
 4 files changed, 246 insertions(+), 35 deletions(-)

$ git diff --name-status main..rtl-build | wc -l
12
$ git diff --name-status main..a0dd275 | wc -l
6
```

**Recommended resolution (needs confirmation).** The G1-scoped forms are the meaningful ones and
they all pass:

```
git show --stat a0dd275                              # -> exactly the six G1 paths, no deletions
git diff --name-status main..a0dd275                # -> 6 lines, 2 M + 4 A, zero D
git show --diff-filter=D --name-only --format='' a0dd275   # -> 0
git log --diff-filter=D --name-only main..rtl-build # -> 0 (the branch added no deletions either)
```

The branch-level check that matters for m9 is `git diff --name-status main..rtl-build` containing
**zero `D` entries** (it has 12 lines now: G1's 6 + G2's 1 + P1's 5, all `M`/`A`). The literal
`git show --stat HEAD` form is only meaningful while HEAD *is* the G1 commit.

**Status:** OPEN - needs confirmation that the m8/m9 acceptance commands are read in their
G1-scoped form (`a0dd275` / `main..a0dd275`) rather than against the moving branch tip.

## Q16 | m1t1 explorer re-dispatch (G1, third pass) | Q3 independently re-verified RESOLVED; Q2 and Q6 re-confirmed still OPEN

**Question.** Status re-verification of the three inherited G1 questions, measured on the CURRENT
tree (`rtl-build` @ `9ed0693`) with read-only git commands:

**Q3 (FROZEN tile_pkg hash) — RESOLVED, independently re-verified.** The concurrent
`rtl/pkg/tile_pkg.sv` edit was committed by its owner as `fe06b1e` ("tile_pkg: remove
BANK_ARB_TAP_FIRST (ruling B9); no port change", `rtl/pkg/tile_pkg.sv | 2 --`, 1 file changed), so
the FROZEN manifest now describes the COMMITTED tree for the first time:

```
$ rm -rf /tmp/opencode/m1t1_r3_clean && mkdir -p /tmp/opencode/m1t1_r3_clean
$ git archive rtl-build | tar -x -C /tmp/opencode/m1t1_r3_clean
$ cd /tmp/opencode/m1t1_r3_clean && md5sum -c rtl/FROZEN.md5
rtl/pkg/tile_pkg.sv: OK
rtl/l1/l1_mesi_ctrl.sv: OK
rtl/directory/dir_ctrl.sv: OK
clean_export_frozen_exit=0
```

The committed blob md5s match the manifest byte-for-byte (`6e8f3b41…` / `0bc0d48f…` /
`99e687bf…`), and `git diff HEAD -- rtl/FROZEN.md5` is EMPTY. The `tile_pkg.sv` diff vs `main` is
ONLY the `BANK_ARB_TAP_FIRST` localparam/comment removal (2 hunks, NO port change).
**Q3 can be closed by the project owner.**

**Q2 (unscoped deletion log) — STILL OPEN, re-confirmed:**

```
$ git log --diff-filter=D --name-only rtl-build | wc -l
715
$ git log --diff-filter=D --name-only main..rtl-build | wc -l
0
$ git show --diff-filter=D --name-only --format='' HEAD | wc -l
0
```

**Q6 (lint 49/49 vs 48/48) — STILL OPEN, re-confirmed:**

```
$ cd /tmp/opencode/m1t1_r3_clean && python3 lint/check_rules.py --verilator 2>&1 | tail -3
[PASS] CR25  dir_ctrl         no match
RULES: 25 canonical rules in coding_rules.json
RESULT: PASS - 48/48 coding-rule checks passed
```

The 49th check (`ELAB_L2_V`) still lives only in the uncommitted concurrent `lint/check_rules.py`
edit plus the untracked `lint/verilator.vlt`. The working tree prints 49/49; a clean checkout
prints 48/48. Both PASS. As with Q3, this resolves when the owner of the `lint/` edit commits it.

**Status:** OPEN - Q3 is resolved and can be closed; Q2 and Q6 remain open for the project owner.
No destructive action is implied.

## Q17 | m1t1 explorer re-dispatch (G1, third pass) | `git add -A` / `git add .` now also stage a RENAME of a white-paper asset

**Question.** The original G1 packet warned that `git add scripts/` stages 6 deletions and that
`git add -A` stages the 12 pre-existing deletions. On the CURRENT tree the blanket forms are
**worse** than recorded: they stage 48 paths, i.e. 11 `D` entries **plus** an `R100` RENAME
(measured with a scratch `GIT_INDEX_FILE`; the real index stayed empty):

```
$ GIT_INDEX_FILE=/tmp/... git read-tree HEAD ; git add -A ; git diff --cached --name-status | grep -E '^(D|R)'
D	SRS_final_v2.docx
D	scripts/apply_b78_repo.py
D	scripts/extract_docx.py
D	scripts/fix_srs_v2.py
D	scripts/md_to_docx.py
D	scripts/verify_landing.py
D	scripts/verify_srs_v2.py
D	white_papers/final/Diagrams/diagrams_rendered.html
R100	white_papers/final/mermaid.min.js	white_papers/final/Diagrams/mermaid.min.js
D	white_papers/final/SRS_REVIEW.md
D	white_papers/final/SRS_final_v2.docx
D	white_papers/final/diagrams_rendered.html
```

The 12th pre-existing deletion (`white_papers/final/mermaid.min.js`) is presented as a **RENAME**
because the same content now exists untracked at `white_papers/final/Diagrams/mermaid.min.js`
(git's rename detection fires on the identical blob). So a blanket add would silently MOVE a
white-paper asset and commit 11 other deletions — 12 collateral path changes in one step.

**Recommended resolution.** Keep the rule already in the brief ("stage them explicitly by path")
and extend it to the dot form: **`git add .` is equally unsafe as `git add -A`** (both stage 48
paths). Only explicit per-path `git add <path> …` is safe. For any milestone that legitimately
touches a file under `white_papers/`, name the exact path.

**Status:** OPEN - informational; no action taken by this track (read-only).

## Q18 | m1t1 explorer re-dispatch (G1, fourth pass) | The branch already violates "one commit per green step" twice - how should m9 read the criterion?

**Question.** The brief and the m9 milestone both require **"one commit per green step"**, and m9's
git-hygiene proof is literally "`git log --oneline rtl-build` shows one commit per green step".
Measured on the CURRENT branch (`rtl-build` @ `9ed0693`, 7 commits over `main`), the mapping of
commits onto steps does **not** hold:

```
$ git rev-list --count main..rtl-build
7
$ git log --oneline --diff-filter=A main..rtl-build -- tb/directed/Makefile
45fa59b P1 1.2: real 8x4 L2 bank (tree-PLRU, per-way valid/tag/dirty + 512b data) behind the frozen R3 port
$ git log --oneline main..rtl-build -- tb/directed/tb_l2_joint.py
9ed0693 P1 1.4 rework: the R3 adapter queues directory bank requests (no silent drop)
60f42aa P1 1.4: joint dir_ctrl + l2_ctrl + l2_bank coherence test (GETS miss, GETM, owner PUTM, read-back)
$ git log --oneline main..rtl-build -- rtl/pkg/tile_pkg.sv
fe06b1e tile_pkg: remove BANK_ARB_TAP_FIRST (ruling B9); no port change
```

1. **Step 1.1 has NO commit of its own.** The plan's step 1.1 is "TEST FIRST - extend
   `tb/directed/tb_l2_bank.py` … + add `tb/directed/Makefile`". Both 1.1 artifacts
   (`tb/directed/Makefile` ADDED, `tb/directed/tb_l2_bank.py` MODIFIED) landed inside the **1.2**
   commit `45fa59b`, together with the 1.2 RTL. Steps 1.1 and 1.2 therefore share one commit.
   (The TEST-FIRST *evidence* is intact - REPORT.md row 10 shows the failing run before the RTL
   change - so this is a commit-hygiene deviation, NOT a test-first violation.)
2. **Step 1.4 has TWO commits** (`60f42aa` then the gate-driven rework `9ed0693`), and **one
   commit (`fe06b1e`, tile_pkg) maps to no plan step at all** - it is the concurrent owner's commit
   that resolved Q3.

Net: 7 commits for 6 delivered steps (G1, G2, 1.1, 1.2, 1.3, 1.4) plus 1 non-step commit.

**Recommended resolution (needs confirmation).** Read the m9 criterion as **"each green step is
represented by a distinct commit"** rather than "commit count == step count", and record the two
deviations here. Do **not** repair this by rewriting history: `45fa59b` and `fe06b1e` are ancestors
of 6 further commits, and a rebase/squash would violate both the "one commit per green step" rule
and the "never discard concurrent work" hard rule far worse than the present, fully-auditable
history.

**Impact if ignored.** m9's auditor could read "7 commits, 6 steps" as a hygiene failure and either
falsely report a pass or be pushed toward a history rewrite that the hard rules forbid.

**Status:** OPEN - needs confirmation that m9 reads the criterion in the per-step sense above. No
action taken by this track (read-only over the git history).

## Q19 | m1t2 worker re-dispatch (G1) | G1 is already committed as `a0dd275` — must a re-dispatch create a SECOND G1 commit?

**Question.** This track (G1 worker) was re-dispatched after G1 had already been executed and
committed by the previous attempt. Measured on the CURRENT tree:

```
$ git branch --show-current
rtl-build
$ git rev-parse --short HEAD
9ed0693
$ git diff --name-status main..a0dd275
M	rtl/FROZEN.md5
M	rtl/directory/dir_ctrl.sv
A	scripts/build_diagrams_html.py
A	scripts/build_diagrams_html_v2.py
A	scripts/verify_patch_set.py
A	scripts/verify_patch_set_v2.py
$ git diff --name-status HEAD -- rtl/directory/dir_ctrl.sv rtl/FROZEN.md5 scripts/verify_patch_set.py scripts/verify_patch_set_v2.py scripts/build_diagrams_html.py scripts/build_diagrams_html_v2.py
(empty = all six in-scope paths are byte-identical to HEAD; nothing left to stage)
$ git diff --cached --name-status | wc -l
0
```

The worker step 3 says "Commit ONLY these paths in one commit", and the acceptance says
"`git show --stat HEAD` lists exactly the six in-scope paths". But:

1. all six paths are already committed (as `a0dd275`) and byte-identical to `HEAD`, so there is
   nothing to stage — a fresh commit would be **empty** (`0 files changed`), which does NOT make
   `git show --stat HEAD` list the six paths either;
2. `HEAD` is `9ed0693` (the P1 1.4 rework), because G2 and P1 landed on top of G1 — making `HEAD`
   the G1-scoped commit would require rewriting history (rebase/reset), which the hard rules
   forbid ("never discard concurrent work"; `45fa59b`/`fe06b1e` are ancestors of 6 commits and
   are not this track's to rewrite);
3. an empty or duplicate G1 commit would violate the "one commit per green step" hard rule and
   add history noise.

**Ruling applied.** **No new commit.** The existing `a0dd275` IS the G1 step's commit (one
commit, exactly the six in-scope paths, zero deletions, parent = `main` @ `6ce3ae0`). The
re-dispatch only re-verifies the acceptance set and records the evidence (REPORT.md
"G1-worker re-verification block"). The G1-scoped acceptance forms are
`git show --stat a0dd275` and `git diff --name-status main..a0dd275` — consistent with Q15.

**Status:** OPEN - needs confirmation that a re-dispatched step whose commit already exists
reports "already committed, no new commit" rather than manufacturing an empty/duplicate commit.
No destructive action was taken; no history was rewritten.

**Attempt-3 confirmation (m1t2 worker re-dispatch, 2026-12-02, branch @ `9ed0693`).** The same
ruling was applied again, on fresh measurements: `git diff --name-status HEAD -- <the six paths>`
is empty, `git diff --cached --name-status | wc -l` -> 0, `git ls-files -u | wc -l` -> 0,
`git show --stat a0dd275` lists exactly the six in-scope paths with zero `D` entries, and
`md5sum -c rtl/FROZEN.md5` -> 3x OK. **Still no new commit**: an empty commit would show
`0 files changed` (it would not make `git show --stat HEAD` list the six paths) and a
duplicate-content commit would break the "one commit per green step" rule. Q15 and Q2 remain
OPEN for the same reason as above.

## Q20 | m1t4 challenger re-dispatch (G1) | The gate script dies with an unhandled `UnicodeDecodeError` on a non-UTF8 white paper (pre-existing, NOT introduced by G1)

**Question.** Should the patch-set gate fail with a clean error message instead of an uncaught
traceback when the white paper contains non-UTF-8 bytes? Measured on scratch COPIES of
`white_papers/final` (the real tree was never a target):

```
$ python3 .teamwork/scratch/m1t4/hostile_gate_probe.py
[non_utf8]      rc=1 wall=0.06s peak_child_rss_delta=0.0MB
    stderr: UnicodeDecodeError: 'utf-8' codec can't decode byte 0xff in position 1000: invalid start byte
```

The crash site is the unguarded file read (no `errors=` fallback):

```
$ for v in 'a0dd275:scripts/verify_patch_set.py' '937fa3a^:scripts/verify_patch_set.py' 'HEAD:scripts/verify_patch_set.py'; do
    echo "--- $v"; git show "$v" | grep -n 'open(.*encoding="utf-8").read()'
  done
--- a0dd275:scripts/verify_patch_set.py
90:        wb = open(wb_p, encoding="utf-8").read()
96:        sl = open(sl_p, encoding="utf-8").read()
111:    wp = open(wp_p, encoding="utf-8").read()
...
--- 937fa3a^:scripts/verify_patch_set.py        <-- the PRE-G1 tracked ancestor
108:    wp = open(wp_p, encoding="utf-8").read()
...
--- HEAD:scripts/verify_patch_set.py
104:    wp = open(wp_p, encoding="utf-8").read()
```

**Provenance: pre-existing, NOT introduced by G1.** The identical crash reproduces in the pre-G1
ancestor `937fa3a^` and in the current HEAD/worktree version:

```
$ for tag in G1_a0dd275 G2_9ba0361 worktree_HEAD; do ... python3 <script> --dir <hostile copy> --build-script ... ; done
G1_a0dd275      hostile  rc=1 traceback=True
G2_9ba0361      hostile  rc=1 traceback=True
worktree_HEAD   hostile  rc=1 traceback=True
$ python3 .teamwork/scratch/m1t4/gate_pre937fa3a.py --dir .teamwork/scratch/m1t4/hostile_wp_binary --build-script .teamwork/scratch/m1t4/gate_G1_a0dd275.py
UnicodeDecodeError: 'utf-8' codec can't decode byte 0xff in position 1000: invalid start byte
rc=1
```

G1 committed `scripts/verify_patch_set.py` byte-identical to the pre-commit worktree copy
(md5 `9d064c90e6d4b84bf1f6ceac60c3fbc5`), so G1 neither introduced nor fixed this. It **fails
closed** (exit 1, never a false PASS) and the real paper is valid UTF-8, so it is not a G1
acceptance blocker.

**Impact if ignored.** A hostile or corrupted white paper makes the verification gate die with a
raw traceback instead of a diagnosable "cannot decode" error, which obscures whether the gate
failed on content or on encoding. It is out of G1's scope and out of G2's (already-closed) scope.

**Status:** OPEN - informational; no code change was made by this track (read-only over
`scripts/` and over scratch copies only). A one-line `errors="replace"` on the paper reads, or an
`except UnicodeDecodeError` wrapper, would close it in a later step if the owner wants it.

## Q21 | m1t1 explorer re-dispatch (G1, fifth pass) | The m9 "no docs/white_papers path in any commit" check would FALSE-FAIL on the unscoped `git log --name-only rtl-build` form

**Question.** m9 worker step (c) asks for the git-hygiene proof
"no docs/ or white_papers/ path appears in any commit (`git log --name-only rtl-build | grep`)", and
the plan's hard rule is "do not edit docs or white_papers". Measured on the CURRENT branch
(`rtl-build` @ `9ed0693`):

```
$ git log --name-only --format='' rtl-build | grep -E '^(docs|white_papers)/' | wc -l
272
$ git log --name-only --format='' main       | grep -E '^(docs|white_papers)/' | wc -l
272
$ git log --name-only --format='' main..rtl-build | grep -E '^(docs|white_papers)/' | wc -l
0
$ diff <(git log --name-only --format='' rtl-build | grep -E '^(docs|white_papers)/' | sort -u) \
       <(git log --name-only --format='' main       | grep -E '^(docs|white_papers)/' | sort -u)
(no output — IDENTICAL_SETS: the branch introduced 0 new docs/white_papers paths)
```

The unscoped form prints **272 hits over 135 unique paths**, and **every single one is inherited from
`main`'s own history** — the two sets are byte-identical, so the branch introduced zero new
`docs/`/`white_papers/` paths. The scoped form (`main..rtl-build`) is 0, and
`git log --name-only --format='' main..rtl-build | sort -u` lists exactly the 12 paths the branch
touches (none under `docs/` or `white_papers/`).

**Recommended resolution (needs confirmation).** Read the m9 check in its scoped form
(`git log --name-only --format='' main..rtl-build | grep -E '^(docs|white_papers)/'` -> 0), or as the
set difference against `main` (identical sets). This is the third instance of the same pattern already
recorded as Q2 (unscoped deletion log = 715 lines from `main`'s 9 historical deletion commits) and Q15
(unscoped `git show --stat HEAD` now points at the P1 rework, not the G1 commit): **branch-level
acceptance commands must be scoped to `main..rtl-build` or expressed as a difference against `main`,
because the unscoped forms are polluted by `main`'s own history and can never be empty.**

**Impact if ignored.** The m9 auditor could read the 272-line unscoped output as a docs/white-paper
violation, falsely fail the final acceptance, or be pushed toward a history rewrite that the hard rules
forbid.

**Status:** OPEN - needs confirmation that m9 reads the criterion in its scoped form. No action taken
by this track (read-only over the git history).

## Q22 | m1t1 explorer re-dispatch (G1, fifth pass) | Byte-identity of `scripts/verify_patch_set.py` must be checked against HEAD, not against the G1 commit

**Question.** G1 committed `scripts/verify_patch_set.py` as `9d064c90e6d4b84bf1f6ceac60c3fbc5`. The
later G2 commit `9ba0361` legitimately changed that same file, so the current HEAD/worktree blob is
different. A verifier that compares the worktree against the **G1** blob would report a FALSE
"modified" finding:

```
$ git show a0dd275:scripts/verify_patch_set.py | md5sum | cut -d' ' -f1
9d064c90e6d4b84bf1f6ceac60c3fbc5
$ git show HEAD:scripts/verify_patch_set.py | md5sum | cut -d' ' -f1
5efb477df3a840b8121e05dbfea142eb
$ md5sum scripts/verify_patch_set.py | cut -d' ' -f1
5efb477df3a840b8121e05dbfea142eb
$ git log --oneline a0dd275..HEAD -- scripts/verify_patch_set.py
9ba0361 G2: gate drops the HTML byte-in-sync check and the --build-script requirement; adds J7/J7b/D1/D3
```

The worktree file IS clean and IS byte-identical to HEAD (the normal "no unstaged drift" check). The
other five G1 paths have not changed since G1 and match in all three places
(`dir_ctrl.sv` `99e687bfbdc963c52fe36f14866f7409`, `FROZEN.md5` `a09cb6d91e7e253f5383d3e3f5038a67`,
`verify_patch_set_v2.py` `d3e8afd1aea16f540d9bb98f2a8837ec`, both `build_diagrams_html*.py`
`174bbf2cdedaacc73f316a2c67034550`).

**Recommended resolution.** For "is the worktree clean for this path?" compare against **HEAD**. For
"did G1 change only these six paths?" compare the commit tree against `main..a0dd275`. Do not mix the
two baselines.

**Status:** OPEN - informational; measurement guidance only. No action taken by this track.

## Q23 | m1t1 explorer re-dispatch (G1, sixth pass) | The new untracked `college_formal/` tree contains a SECOND copy of the three frozen RTL files plus a runnable formal package — does m9 commit it?

**Question.** Since pass 5 (2026-12-01) the worktree gained a new untracked directory `college_formal/`
with 9 files. It is a self-contained SymbiYosys replay package (README line 3: "the Ruling D2 + Ruling
B5 formal BMC (K=64)"; run command at README line 25: `sby -f l1_dir.sby`), and it contains **its own
copy of all three frozen RTL modules**, currently **byte-identical** to the canonical ones:

```
$ git ls-files --others --exclude-standard college_formal/
college_formal/README.md
college_formal/fml_l1_dir.sv
college_formal/fml_l1_dir_lean.sv
college_formal/l1_dir.sby
college_formal/l1_dir_lean.sby
college_formal/rtl/directory/dir_ctrl.sv
college_formal/rtl/l1/l1_mesi_ctrl.sv
college_formal/rtl/pkg/tile_pkg.sv
college_formal/sva_l1_dir.sv
$ for f in rtl/pkg/tile_pkg.sv rtl/l1/l1_mesi_ctrl.sv rtl/directory/dir_ctrl.sv; do
      echo "$f"; md5sum "$f" | cut -d' ' -f1; md5sum "college_formal/$f" | cut -d' ' -f1; done
rtl/pkg/tile_pkg.sv
6e8f3b414943fd81f365554cace0f095
6e8f3b414943fd81f365554cace0f095
rtl/l1/l1_mesi_ctrl.sv
0bc0d48f4c830ca1a1b6c45a29077c4c
0bc0d48f4c830ca1a1b6c45a29077c4c
rtl/directory/dir_ctrl.sv
99e687bfbdc963c52fe36f14866f7409
99e687bfbdc963c52fe36f14866f7409
$ git check-ignore -v college_formal/l1_dir_lean.sby college_formal/fml_l1_dir_lean.sv
(no output — NOT ignored)
$ GIT_INDEX_FILE=/tmp/... git read-tree HEAD ; git add -A ; git diff --cached --name-status | wc -l
57
```

Three points for the project owner / m9:

1. The blanket staging forms would sweep these 9 paths in, including a **second copy of the frozen
   RTL**. Two copies of frozen modules in one tree is the exact "two sources of truth" the FROZEN
   mechanism exists to prevent; a later edit to `rtl/…` would silently diverge from the copy.
2. The package is a **runnable formal harness**, while the hard rule is "NO NEW FORMAL RUNS
   (no sby/symbiyosys)" and the user's selection was "no formal at all". Committing the `.sby`
   files does not run anything, but it puts a runnable formal package (whose own README labels
   `fml_l1_dir_lean.sv` a **"fallback model, not proof"**, README line 10) into the deliverable.
3. The directory is **live** (README mtime `2026-12-02 08:03`, `sva_l1_dir.sv` `2026-12-02 07:57`) —
   a concurrent agent is still writing there. Its `college_formal/rtl/*` copies match the canonical
   files *right now* only; nothing in git would record a future divergence.

**Recommended resolution.** Keep all 9 `college_formal/` paths **untracked** (the default, and the
only option that satisfies "no formal runs" and "one source of truth for frozen RTL"). If the owner
wants them preserved, add them to `.gitignore` rather than committing them, and keep the explicit
`git add <path> …` staging form.

**Status:** OPEN - needs a decision for m9. No action taken by this track (read-only).

## Q24 | m1t1 explorer re-dispatch (G1, sixth pass) | The G1 commit ALONE is not self-verifying — `md5sum -c rtl/FROZEN.md5` FAILS on a clean export of `a0dd275`

**Question.** The G1 acceptance criterion is `md5sum -c rtl/FROZEN.md5` → 3× OK. That is TRUE at the
branch tip, but FALSE on the G1 commit in isolation:

```
$ rm -rf /tmp/opencode/m1t1_r6_g1only && mkdir -p /tmp/opencode/m1t1_r6_g1only
$ git archive a0dd275 | tar -x -C /tmp/opencode/m1t1_r6_g1only
$ cd /tmp/opencode/m1t1_r6_g1only && md5sum -c rtl/FROZEN.md5
rtl/pkg/tile_pkg.sv: FAILED
rtl/l1/l1_mesi_ctrl.sv: OK
rtl/directory/dir_ctrl.sv: OK
md5sum: WARNING: 1 computed checksum did NOT match
g1only_exit=1
$ md5sum rtl/pkg/tile_pkg.sv          # at a0dd275
b6ece1864f1ce6ddf5b6976775d34485  rtl/pkg/tile_pkg.sv
$ cat rtl/FROZEN.md5                   # expects the WORKTREE hash of the concurrent edit
6e8f3b414943fd81f365554cace0f095  rtl/pkg/tile_pkg.sv
$ cd /tmp/opencode/m1t1_r6_clean && md5sum -c rtl/FROZEN.md5     # clean export of rtl-build @ 9ed0693
rtl/pkg/tile_pkg.sv: OK
rtl/l1/l1_mesi_ctrl.sv: OK
rtl/directory/dir_ctrl.sv: OK
```

Cause: G1 rebuilt the manifest from the **worktree** content of `rtl/pkg/tile_pkg.sv` (the concurrent
`BANK_ARB_TAP_FIRST` removal, which G1 correctly did *not* commit because it was not in G1's scope).
That hash only matches the committed tree after the later commit `fe06b1e` ("tile_pkg: remove
BANK_ARB_TAP_FIRST (ruling B9); no port change").

**Recommended resolution.** Verify the manifest against the **branch tip** (`rtl-build` / `HEAD`),
which is what the acceptance criterion means. Do not check out `a0dd275` alone to re-derive it, and
do not read the `tile_pkg.sv` FAILED line in an `a0dd275`-only export as a regression — it is the
documented consequence of the "CURRENT worktree content" wording plus the out-of-scope concurrent
edit. (This is the final form of the §6b caveat from the original G1 packet and of Q3.)

**Status:** OPEN - informational; measurement guidance only. No action taken by this track.


## Q25 | step 1.4 direct joint suite (W2) | A truncated PUTM (LEN=1) is executed as a full 512-bit ZERO write — silent line corruption, no error flag

**Question.** `dir_ctrl` treats any header with `HDR_LEN == 1` as a complete message and pushes it
into the RX queue with `rxq_data = '0` (`rtl/directory/dir_ctrl.sv:588-596`). For a write message that
is not a short message: `tile_pkg::msg_to_len()` declares `MSG_PUTM` as 9 flits
(`rtl/pkg/tile_pkg.sv:199-203`), so a 1-flit PUTM is malformed. The directory never compares
`HDR_LEN` against `msg_to_len(HDR_MSG)`; it executes the write anyway and overwrites the line with
zeros. Is that zero-fill intended tolerance, or should a malformed LEN be rejected/flagged?

**Observed.**
- `dir_ctrl.sv:588` branches on `LEN == 1` alone; the only `msg_to_len` uses are TX header
  construction (lines 129/132) and TX length (line 570) — nothing validates the RX length.
- `dir_ctrl.sv:594` stores `'0` as the payload, so the following bank write is a full 512-bit zero
  store that DESTROYS the previous line. RX-queue overflow raises `rx_oflow_o` (line 596); a bad
  length raises nothing.
- The step-1.4 suite depends on this: J5/J6 send a 1-flit PUTM and assert the line reads back zero
  ("the second write must overwrite"). With the pre-fix adapter (silent drop) J5/J6 FAIL, so the
  zero-write really does reach the bank — it is not a test artefact.
- Evidence: `tb_l2_joint_direct.py` J5 read-back = `0` after the truncated PUTM; with the pre-fix
  adapter the read-back is the old `0xC0FFEE…1234` payload.

**Options.**
1. Keep as-is: document "LEN=1 on a write message means zero-fill" in the LLD; no RTL change.
2. Reject on RX: if `HDR_LEN != msg_to_len(HDR_MSG)`, drop the flit and raise a sticky `len_err_o`
   (a new `dir_ctrl` port — currently forbidden by the frozen-port rule).
3. Accept LEN=1 only for non-write messages and reject truncated writes (smaller variant of 2).

**Recommended resolution.** Option 1 for this step (no port change, no RTL edit; the `DIR_EVICT` /
step 2.1 decision is still pending). Record the tolerance in the LLD and add a directed check that a
truncated GETS/GETM (LEN=1) is handled coherently too. If the owner wants robustness, option 2 is a
`dir_ctrl` port change and must be a separate approved step.

**Status:** OPEN — informational; no RTL change made.

## Q26 | step 2.2a worker | mem_tap behavioural model limits

**Question.** The standalone `mem_tap` (step 2.2a) is a simulation-only backing store: a flat
4M-line array (512-bit data + 1 written flag per line) covering the 256 MB window
`0x0000_0000-0x0FFF_FFFF`. Three limits are deliberate and recorded here for the 2.2b wiring:

1. **Persistence across reset.** The storage array is not cleared by `rst_n`; a line written
   before reset stays written after reset. This matches a backing store (memory does not lose
   data on a tile reset) but means a test that reuses an address across a reset sees stale data.
   The 2.2a tests use fresh addresses per scenario.
2. **Simulation only.** The flat array is not synthesizable and must never be mapped to
   FPGA/ASIC; the FPGA top (P6) needs a real memory interface or a block-RAM model.
3. **Outside the window.** Reads return 0 and writes are ignored; the WP's "unmapped" region
   fault (A8) is not modelled by the tap — the directory/top must catch it.

**Status:** OPEN (accepted limit for 2.2a) — no action until 2.2b/P6.

## Q27 | step 2.2b worker | victim address rebuild context

**Question.** The adapter rebuilds the victim's physical address from the victim_tag
plus the set/home context of the bank-accepted request. Originally it used
`last_wr_addr` (the most recent write's address), which is incorrect when a
victim arrives after a later tap install has updated `last_wr_addr`.

**Fix.** At `rem_accept` (bank accept), the adapter now captures the full
address of the accepted request into `rem_accept_addr`. The victim that comes
in the next cycle uses this captured context via `victim_addr_of(victim_tag,
rem_accept_addr)`. This is correct for the single-entry directory and does not
require a `victim_set` output from `l2_bank`.

**Test.** `test_h_victim_addr_rebuild_context` verifies: write to set A, then
fill-miss read to set B (which does a tap install), then pulse victim for set B.
The victim write must go to B's address. The test failed on the old adapter
and passes on the fixed one.

**Status:** CLOSED — fixed in `rtl/l2/l2_mem_adapter.sv` (commit with this
follow-up). No `l2_bank` port change needed.

**E3. Assumption (breaks if bank latency or outstanding count changes):** The victim address capture assumes the bank presents `req_ready = !busy` (exactly one request in flight). The victim arriving in the cycle after `bank_accept` belongs to that request. If bank latency increases (registered response >1 cycle) or the bank supports multiple outstanding requests, this assumption breaks and a `victim_set` or explicit `victim_addr` output from `l2_bank` would be required. Test `test_i_two_requests_different_sets_victim` verifies correct behavior under this assumption.

## Q28 | step 2.3 worker | `dir_ctrl` does not export its per-VC RX occupancy — the mux cannot meter per lane exactly

**Question.** The supervisor's step-2.3 rule is "the mux feeds one flit/cycle into `dir_ctrl` and
stops when that VC's RX queue could overflow". `dir_ctrl` has four per-VC mailboxes of
`RXQ_DEPTH = 4` entries each (`rtl/directory/dir_ctrl.sv:103-111`, `rxq_cnt[4]`) and a sticky
`rx_oflow_o` (`:759`, `:775`, `:800`). But it exports **no per-VC fullness**: the only occupancy
signal on its port list is `rxq_empty_o` (`:853-854`, `:868`), a single bit that is true only when
**all four** mailboxes are empty. `rxq_cnt` is internal. How should the mux satisfy a per-VC rule
with a global emptiness bit?

**Observed.**
- `dir_ctrl` has no ready/acknowledge on `noc_req_valid`; it consumes a message when the packet's
  last flit arrives (`rx_publish` `:806-818`, `rx_push_vc = msg_to_vc(msg)` `:813`).
- The VC of a message is derived from the **message type**, not from the header VC field
  (`tile_pkg.sv:188-197`), so the mux can predict the mailbox a message will land in.
- `rxq_empty_o` is asserted only when all four counters are zero.

**Implemented in 2.3 (interim):** the mux keeps its own per-VC counter of messages handed to
`dir_ctrl`, stops a lane at `DIR_RXQ_DEPTH = 4`, and releases the whole set of counters when
`dir_rxq_empty` (wired to `dir_ctrl.rxq_empty_o`) is asserted. Test
`test_T11_dir_metering_credit` shows the 5th message is held while the directory reports a
non-empty mailbox set, and leaves when it reports empty.

**Residual gap (honest).** The release is coarse: the mux frees **all four** lanes when **any**
drain makes the whole set empty, so between two drains a lane may be held even though its own
mailbox has room. Worst case the mux is more conservative than the rule, never less. It can never
overflow a mailbox: the mux hands over at most 4 messages per lane between two `rxq_empty`
assertions, and the mailbox holds 4.

**Options.**
1. Keep the interim credit (no `dir_ctrl` change). Conservative, never overflows, may under-use
   a lane.
2. Export a per-VC occupancy vector from `dir_ctrl` — a `dir_ctrl` port change, forbidden by the
   frozen-port rule without a separate approved step.
3. Export a 2-bit count per VC (worse port cost than option 2).

**Recommended resolution.** Option 1 for 2.3, with option 2 raised as the clean fix when a
`dir_ctrl` port change is next approved. No `dir_ctrl` edit was made in this step.

**Status:** OPEN — interim metering implemented; the exact per-VC rule needs either a port change
or an explicit ruling that the global-empty credit is acceptable.

## Q29 | step 2.3 worker | DATAFWD is routed to the directory — is a second, directory-side copy required?

**Question.** `MSG_DATAFWD` is a **dir-class** message: the LLD routing table puts it in the
"To local L2 directory controller" group (`cross-check-snapshot/HLD_LLD_4x4_architecture.md:400`,
`:412`), and the L1 sends it owner→home (`rtl/l1/l1_mesi_ctrl.sv:214-229`). The mux therefore
routes one DATAFWD copy to the directory. But the DATAFWD carries the **line payload**
(`msg_to_len(MSG_DATAFWD) = 9`, `tile_pkg.sv:199-203`), and the directory needs that payload to
update its line. Does the *holder* also need a copy, or is the single directory-side copy the
complete delivery?

**Observed.**
- The L1 issues exactly one DATAFWD per forwarded line (`l1_mesi_ctrl.sv:214/216/218` clean,
  dirty, defensive), with `HDR_WE` carrying the dirty bit.
- `dir_ctrl` consumes a DATAFWD in `DIR_E`/owner states (`dir_ctrl.sv:295`) and in the
  `DIR_FWD_WAIT` absorption path; it does not echo it to the L1.
- The mux has no second delivery point for a dir-class message: `DEST == TILE_ID` + dir-class goes
  to the directory, `DEST != TILE_ID` goes to the NIC, and a holder-class message for this tile
  goes to the L1. A DATAFWD is dir-class, so it never reaches the L1.

**Implemented in 2.3 (interim):** exactly one copy, to the directory. Test
`test_T10_datafwd_single_copy_to_dir` asserts the whole 9-flit packet arrives at the directory
port and **nothing** arrives on the L1 port. The test is deliberately named after today's
behaviour, so a ruling that changes the receiver forces the test to change with it — it cannot
silently pass under a different ruling.

**Options.**
1. Keep one copy (directory only). The directory owns the line and is the only consumer of the
   forwarded payload.
2. Deliver two copies (directory + holder). Needs a second sink and a duplication rule; the
   holder has no use for the payload in the LLD flow.
3. Split the payload: header to the directory, body elsewhere. Not expressible in the current
   packet format.

**Recommended resolution.** Option 1, but the supervisor must confirm it. Until then the routing
is recorded as interim and the test name pins it.

**Status:** OPEN — the mux implements option 1; the supervisor ruling is required to close it.

### Q29 confirmation — supervisor ruling R-B (applied, interim)

**Ruling (R-B):** the DATAFWD second-copy policy is **reject with error, not idempotent**.
A second DATAFWD for the same line from the same requester is a protocol violation: the
directory **drops** it (the message is consumed, not applied) and reports it with `$error`.

**What was changed (step 2.3, ruling R-B):**
- `rtl/directory/dir_ctrl.sv` — a per-episode guard (`dfw_guard_addr`, `dfw_guard_src_mask`)
  remembers the line and the requesters that already forwarded it in the current forward
  episode. A second DATAFWD for the same line from the same requester sets `dfw_dup`: the
  message is popped but **not** applied (no bank write, no DATA), and the simulation check
  `A_DATAFWD_SINGLE` fires `$error`. The guard is disarmed when the forward episode ends
  (the UNBLOCK that leaves `DIR_FWD_WAIT`).
- `tb_rtl_evidence/sby_k64/sva_l1_dir.sv` — the SVA `A_DATAFWD_SINGLE`: at most one DATAFWD
  in flight per line per requester. The directory consumes the head of its RX mailbox only
  in `DIR_FWD_WAIT`, so a cycle in which the head is a `MSG_DATAFWD` from requester X while
  the directory is in `DIR_FWD_WAIT` is one DATAFWD of X being accepted; the checker counts
  those per requester for the current episode and asserts the count never exceeds 1.

**Evidence:** ad-hoc bench `/tmp/opencode/tb_dfw_dup.sv` (not a repo file) drives
GETS(tile0) → `DIR_E`, GETS(tile1) → `DIR_FWD_WAIT`, then a DATAFWD from tile 0 (accepted,
one bank write) and a second DATAFWD from tile 0 for the same line:
`ERROR: rtl/directory/dir_ctrl.sv:861: [A_DATAFWD_SINGLE] duplicate DATAFWD for line 0x40
from tile 0 — dropped (Q29 reject-with-error)` and the bank-write count stays at 1 (the
duplicate is dropped, not applied). Raw output in `REPORT.md`.

**Open items attached to this ruling.**
- The formal *assume* (the environment never issues a second DATAFWD for the same line) is
  **deferred to the college machine** — until it is added, the SVA states the property but
  the unconstrained environment may violate it.
- The SVA counts *accepted* DATAFWDs at the directory's RX head. A duplicate that the
  directory drops is still counted (the message is consumed), so the property is a statement
  about the traffic, not about the drop. The RTL drop is the mitigation.
- The slice carries ONE directory line, so "per line" is implied in the SVA. With the
  multi-entry directory (step 3.1) the checker must compare the line address as well.

**Decision-agent sign-off (Q29 confirmed as reject-with-error, interim):**

```
Q29 ruling: reject-with-error, not idempotent        [confirmed]
Applied in: rtl/directory/dir_ctrl.sv, tb_rtl_evidence/sby_k64/sva_l1_dir.sv
Formal assume: deferred to the college machine
Decision agent: ______________________   date: ____________
```

**Status:** INTERIM — the ruling is applied and verified in simulation; it stays interim until
the formal assume lands on the college machine and the decision agent signs the block above.

## Q30 | step 2.3 worker | F8 #10 — the mux may drop an input flit when a source FIFO is full: when is that allowed?

**Question.** `intra_tile_mux` drops an input flit when the source FIFO for that lane is full
and raises the sticky flag `ovf_l1` / `ovf_dir` / `ovf_nic` (F8 weakness #10). The flag is the
only indication of the loss — from the protocol's point of view the drop is silent. Under
what condition is a drop acceptable?

**Ruling (F5, supervisor):**

> F8 #10 ruling: the mux may drop an input flit when a source FIFO is full only if every
> regression test asserts ovf_* == 0 at end-of-test. Step 3.1 entry criteria: all test files
> must end with an ovf_* == 0 check.

**What the ruling means.**
- The drop-and-flag behaviour **stays** (no RTL change in this round): the mux flags, it does
  not repair.
- The condition on the drop is a **test** condition, not a protocol change: a regression test
  that exercises the mux must end with `ovf_l1 == 0 && ovf_dir == 0 && ovf_nic == 0` (and
  `len_mismatch == 0` where the signal is visible), so a silent drop fails the suite.
- **Step 3.1 entry criteria: all test files must end with an ovf_* == 0 check.**
- The one deliberate exception is the test that *proves* the overflow flag fires (the
  full-lane test in `tb_rtl_evidence/directed_intra_tile_mux/test_intra_tile_mux.py`): it
  asserts the flag is SET and that reset clears it, so it must not assert `== 0`. It is the
  negative control for the flag.

**Measured state at step 2.3 (this round).**
- The flags exist and are sticky per lane: `rtl/tile/intra_tile_mux.sv:67-69` (ports),
  `:317-319` (set), `:284-286` (exported), `:290` (folded into the mux's `rx_oflow`).
- The only `ovf` assertions that exist today are the negative control above
  (`test_intra_tile_mux.py:340,345,355`). **No mux test ends with an `ovf_* == 0` check**:
  the 4x4 test does not look at the flags and the joint bench (`tb_l1_tile_mux.sv:105`)
  discards them into `_unused`. That is the gap the step-3.1 entry criterion closes.
- Step 3.1 also has to wire R-A's `rx_vc_occ_o` into the mux; the two go together — the
  occupancy port is what makes a "no drop" condition achievable rather than merely asserted.

**Status:** APPLIED (ruling recorded; no RTL change) — the `ovf_* == 0` end-of-test check is
a **step 3.1 entry criterion**, not a step-2.3 change.

## Q31 | step 3.1 worker | count drift in FINAL_whitepaper_v3.0.md and SLICE_16_1.md: quotes 134/134 vs gate 137/137

**Status:** OPEN — needs a W5-style correction commit when the concurrent docs work is
quiesced. Owner: docs agent (last commit `ca52bd3`). Not touched this round (the docs and
white-paper files carry another agent's uncommitted work).

## Q32 | step 3.1.3 worker | the mux raises `len_mismatch` on BODY flits — a false positive that makes the F5/Q30 invariant unsatisfiable

**Question.** Q30's ruling requires a mux test to end with `ovf_* == 0` **and**
`len_mismatch == 0` where the signal is visible. Step 3.1.3 implemented the `ovf_* == 0`
part, but `len_mismatch` cannot be held at 0 in the unit bench or in the joint bench: the
mux checks `len_bad()` on **every accepted flit that has the HEAD bit set**, and a body
flit carries raw line data — its bit 41 is data, not framing. A line whose data has bit 41
set therefore raises the flag although nothing is malformed. Should the check be restricted
to packet starts, or is the flag's scope "every flit with the HEAD bit set"?

**Observed (measured this round).**
- The check: `rtl/tile/intra_tile_mux.sv:150-151` (`len_bad`) and the three sticky-flag
  writes at `:320-328`. Each write is gated on `*_flit[HDR_HEAD]` only — **not** on "this
  flit starts a packet" (the mux knows that: `q_start` / `src_active`).
- The mux's own header comment (`:19-24`) says the opposite: "a body flit carries raw
  line data, so its framing bits cannot be read as framing". The length check does exactly
  that.
- Unit bench, T2 (a 9-flit PUTM with body `0xDEADBEEFCAFEF00D`): bit 41 of that body flit
  is 1 → `len_mismatch = 0001` (lane VC_REQ) although the PUTM header carries
  `LEN = 9 = msg_to_len(MSG_PUTM)`.
- Joint bench, the local-GETS test: the bank stub returns an all-ones line, so every body
  flit has bit 41 set → `len_mismatch = 0100` (lane VC_RESP).
- The 4x4 test (T9) sends headers only, so its `len_mismatch == 0` check passes.

**Impact.** The F5/Q30 ruling's drop evidence (`ovf_* == 0`) is implemented and passes
everywhere (step 3.1.3). The `len_mismatch == 0` half of the ruling is **not** satisfiable
without an RTL change to the flag logic — which this round's ruling explicitly forbids
("the mux flags, it never repairs"; no RTL change in this round). The flag is a false
positive, not a drop: `ovf_l1/ovf_dir/ovf_nic` are the drop evidence and they are clear in
every test.

**Options.**
1. Restrict the length check to packet starts (the mux already tracks them) — one RTL
   change, T8 (the negative control) still passes because its bad LEN is on a header.
2. Keep the flag as it is and amend the ruling: the invariant is `ovf_* == 0` only.

**Recommended resolution.** Option 1, in a step that is allowed to change the flag logic;
option 2 for the current round (what step 3.1.3 did — the `ovf_*` half is implemented and
the `len_mismatch` half is documented as unsatisfiable).

**Status:** RESOLVED in step 4.1 — option 1 was taken (the length check applies to packet
HEADERS only). The RTL change is `rtl/tile/intra_tile_mux.sv`: three new header predicates
(`hdr_l1` / `hdr_dir` / `hdr_nic` = `!src_active[MSRC_X] && flit[HDR_HEAD]`) gate the three
sticky-flag writes. The mux already tracked "a packet is being received" per source
(`src_active`), so this is the same predicate the queue uses for `q_start` — no new state.
T13 is the red-first test (a body flit crafted to be a false positive: bit 41 set, MSG=PUTM,
LEN=1); it failed against the pre-4.1 mux and passes now. T8 (the negative control) still
passes: its bad LEN is on a header. The F5/Q30 invariant `len_mismatch == 0` is now
satisfiable and is asserted in both the unit bench and the joint bench.

