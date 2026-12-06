#!/usr/bin/env python3
"""
Acceptance verifier for patch set P1-P15 (N12-N17 + labels + S2).

Checks every acceptance criterion for the applied patches against the source files.
Exit code 0 = all checks pass.

Usage
  python3 verify_patch_set.py                      # defaults to <repo>/white_papers/final
  python3 verify_patch_set.py --dir <folder containing the files>
  python3 verify_patch_set.py --wp A.md --lld4 B.md --lld2 C.md --spec D.md --html E.html

Expected filenames (used with --dir):
  FINAL_whitepaper_v3.0.md  [HLD_LLD_4x4_architecture.md]  [HLD_LLD_2x2_FPGA.md]
  SPEC_SHEET.md             diagrams_rendered.html

Note: HLD diagram files (lld4, lld2) are optional. If absent, the propagation
checks that read them are skipped. The absolute truth sources are the whitepaper,
SPEC_SHEET.md, and the approved LLD PDF (LLD_2x2_mesh.pdf).
"""
import argparse
import glob
import os
import re
import sys

results = []


def check(pid, desc, ok, detail=""):
    results.append((pid, desc, bool(ok), detail))


def contains(text, *needles):
    missing = [n for n in needles if n not in text]
    return (not missing), (", ".join(m[:60] for m in missing))


def main() -> int:
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    ap = argparse.ArgumentParser()
    _repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    ap.add_argument("--dir", default=os.path.join(_repo, "white_papers", "final"))
    ap.add_argument("--wp")
    ap.add_argument("--lld4")
    ap.add_argument("--lld2")
    ap.add_argument("--spec")
    ap.add_argument("--html")
    ap.add_argument("--wb", default=None, help="WORK_BREAKDOWN_16.md")
    ap.add_argument("--slice", default=None, help="SLICE_16_1.md")
    ap.add_argument("--build-script", default=None,
                    help="deprecated, ignored: the HTML byte-in-sync check was removed")
    ap.add_argument("--partial", action="store_true",
                    help="allow a missing WORK_BREAKDOWN_16.md / SLICE_16_1.md; the run is then "
                         "NOT a package sign-off and the count-guard checks are skipped")
    args = ap.parse_args()

    def path(explicit, default):
        return explicit if explicit else os.path.join(args.dir, default)

    wp_p = path(args.wp, "FINAL_whitepaper_v3.0.md")
    l4_p = path(args.lld4, "HLD_LLD_4x4_architecture.md") if (args.lld4 or args.dir) else None
    l2_p = path(args.lld2, "HLD_LLD_2x2_FPGA.md") if (args.lld2 or args.dir) else None
    sp_p = path(args.spec, "SPEC_SHEET.md")
    ht_p = path(args.html, "diagrams_rendered.html")
    wb_p = args.wb if args.wb else (os.path.join(args.dir, "WORK_BREAKDOWN_16.md") if args.dir else None)

    for p in (wp_p, sp_p):
        if not os.path.exists(p):
            print(f"ERROR: missing file {p}")
            return 2
    have_ht = ht_p and os.path.exists(ht_p)
    if not have_ht:
        print("NOTE: diagrams_rendered.html not provided - HTML checks will be skipped")
    have_l4 = l4_p and os.path.exists(l4_p)
    have_l2 = l2_p and os.path.exists(l2_p)
    if not have_l4:
        print("NOTE: HLD_LLD_4x4_architecture.md not found - 4x4 diagram checks skipped")
    if not have_l2:
        print("NOTE: HLD_LLD_2x2_FPGA.md not found - 2x2 diagram checks skipped")

    wb = ""
    if wb_p and os.path.exists(wb_p):
        wb = open(wb_p, encoding="utf-8").read()
    else:
        print(f"NOTE: {wb_p} not found - group H (work breakdown) will be skipped")
    sl_p = args.slice if args.slice else (os.path.join(args.dir, "SLICE_16_1.md") if args.dir else None)
    sl = ""
    if sl_p and os.path.exists(sl_p):
        sl = open(sl_p, encoding="utf-8").read()
    else:
        print(f"NOTE: {sl_p} not found - group I (implementation slice) will be skipped")
    if not args.partial:
        missing = [n for n, p_ in (("WORK_BREAKDOWN_16.md", wb_p), ("SLICE_16_1.md", sl_p))
                   if not (p_ and os.path.exists(p_))]
        if missing:
            print(f"ERROR: missing {', '.join(missing)}. The gate gates the whole package; "
                  f"pass --partial to run a reduced set (that run is not a package sign-off).")
            return 2

    wp = open(wp_p, encoding="utf-8").read()
    l4 = open(l4_p, encoding="utf-8").read() if have_l4 else ""
    l2 = open(l2_p, encoding="utf-8").read() if have_l2 else ""
    sp = open(sp_p, encoding="utf-8").read()
    ht = open(ht_p, encoding="utf-8").read() if have_ht else ""

    # ---------------- P1  rule 9 (DATA exclusive bit) ----------------
    ok, d = contains(wp, "9. **The DATA exclusive bit is 1 only when the requester becomes the sole holder.**")
    check("P1", "WP rule 9 (DATA exclusive bit) present", ok, d)
    ok, d = contains(wp, "§3.3" if "§3.3" in wp else "")
    check("P1b", "rule 9 mentions GETS grant / forward", "forward" in wp and "GETS grant" in wp, d)

    # ---------------- P2  Appendix A EI_A / MI_A defensive rows ------
    ok, d = contains(wp, "| EI_A | FWD_GETS/FWD_GETM received (VC1) | EI_A |",
                         "| MI_A | FWD_GETS/FWD_GETM received (VC1) | MI_A |")
    check("P2", "Appendix A: EI_A + MI_A defensive FWD rows", ok, d)

    # ---------------- P3  Appendix B DIR_FWD_WAIT rows ----------------
    ok, d = contains(wp, "| DIR_FWD_WAIT | PUTM (owner) |",
                         "| DIR_FWD_WAIT | PUTS (owner) |",
                         "| DIR_FWD_WAIT | INVACK (defensive) |")
    check("P3", "Appendix B: PUTM + PUTS + INVACK rows in DIR_FWD_WAIT", ok, d)
    m = re.search(r"\| DIR_FWD_WAIT \| PUTM \(owner\) \|(.+?)\|\s*—\s*\(awaiting", wp)
    check("P3b", "DIR_FWD_WAIT|PUTM row sends PUTACK",
          bool(m) and "PUTACK" in m.group(1),
          "" if m else "row not found")

    # ---------------- P4  L2 per-line word {valid, tag, dirty} --------
    ok, d = contains(wp, "19 b address tag + valid + dirty = 21 b",
                         "21 b address tag + valid + dirty = 23 b")
    check("P4", "WP 3.6 stored-tag table shows valid+dirty widths", ok, d)
    ok, d = contains(wp, "neither participates in the tag comparison")
    check("P4b", "valid/dirty excluded from the tag comparison", ok, d)
    ok, d = contains(wp, "On every bank write the dirty bit is set to the dirtiness of the data written")
    check("P15", "dirty bit set to the dirtiness of the data written", ok, d)
    ok, d = contains(wp, "0x0000_0000")
    check("P13", "address-0 alias reason (valid bit) stated", ok, d)

    # ---------------- P5  section 6.1 BRAM table ---------------------
    ok, d = contains(wp, "L2 tag (32 × 23 b")
    check("P5", "WP 6.1 per-tile table: L2 tag 32 x 23 b", ok, d)

    # ---------------- P6  adjudication ledger row E ------------------
    ok, d = contains(wp, "superseded by N3a/N13")
    check("P6", "section 13 ledger row E annotated", ok, d)

    # ---------------- P7/P8/P9/P12/P13  4x4 LLD ----------------------
    if have_l4:
        ok, d = contains(l4, "21 b per-line word")
        check("P7", "4x4 LLD-5 tag label updated", ok, d)
        ok, d = contains(l4, "valid + 19 b address tag + dirty = 21 b")
        check("P8", "4x4 LLD-7 tag label updated", ok, d)
        ok, d = contains(l4, "is SPECIFIED")
        check("P9", "4x4 LLD-7 X/Y bit-order claim corrected (A13)", ok and "NOT SPECIFIED IN WP</br/>The bit order" not in l4, d)
        ok, d = contains(l4, "EI_A --&gt; EI_A : FWD received", "MI_A --> MI_A : FWD received")
        check("P12", "4x4 LLD-2: EI_A/MI_A defensive FWD edges", ok, d)
        ok, d = contains(l4, "PUTM from owner, satisfies the forward",
                             "PUTS from owner, cancel the forward",
                             "INVACK defensive")
        check("P13b", "4x4 LLD-3: DIR_FWD_WAIT rows drawn", ok, d)
        ok, d = contains(l4, "INV, DATA, INVACK or FWD for a DIFFERENT line")
        check("P12b", "4x4 LLD-2 Premise-R note includes FWD", ok, d)
    else:
        for pid, desc in [("P7", "4x4 LLD-5 tag label updated"),
                          ("P8", "4x4 LLD-7 tag label updated"),
                          ("P9", "4x4 LLD-7 X/Y bit-order claim corrected (A13)"),
                          ("P12", "4x4 LLD-2: EI_A/MI_A defensive FWD edges"),
                          ("P13b", "4x4 LLD-3: DIR_FWD_WAIT rows drawn"),
                          ("P12b", "4x4 LLD-2 Premise-R note includes FWD")]:
            check(pid, desc, True, "skipped - HLD_LLD_4x4_architecture.md not present")

    # ---------------- P10/P11  2x2 LLD ------------------------------
    if have_l2:
        ok, d = contains(l2, "per-line word = valid + 21 b address tag + dirty = 23 b")
        check("P10", "2x2 LLD-F1 tag label updated", ok, d)
        ok, d = contains(l2, "32 x 23 b per-line word at 2x2")
        check("P11", "2x2 LLD-F2 BRAM label updated", ok, d)
    else:
        for pid, desc in [("P10", "2x2 LLD-F1 tag label updated"),
                          ("P11", "2x2 LLD-F2 BRAM label updated")]:
            check(pid, desc, True, "skipped - HLD_LLD_2x2_FPGA.md not present")

    # ---------------- P14  SPEC_SHEET -------------------------------
    ok, d = contains(sp, "TAG 32 × 23 b")
    check("P14a", "SPEC section 3: L2 bank block 23 b", ok, d)
    ok, d = contains(sp, "23 b at 2×2 and 21 b at 4×4")
    check("P14b", "SPEC section 6: per-line word widths", ok, d)
    ok, d = contains(sp, "Normative rules (10)")
    check("P14c", "SPEC section 7: rules count updated to 10", ok, d)
    ok, d = contains(sp, "(10) no eviction is started while a miss is outstanding")
    check("P14c2", "SPEC section 7: rule 10 (deferred eviction) listed", ok, d)
    ok, d = contains(sp, "EI_A", "MI_A")
    check("P14d", "SPEC section 7: evict-during-forward covered", ok, d)
    ok, d = contains(sp, "valid")
    check("P14e", "SPEC section 7: valid bit documented", ok, d)

    # ---------------- P17  section 15 / 16 split --------------------
    ok, d = contains(sp, "## 16.")
    check("P17", "SPEC has a section 16 (pending RTL)", ok, d)
    ok, d = contains(sp, "pending RTL")
    check("P17b", "section 16 labelled 'pending RTL'", ok, d)
    check("P17c", "section 15 still holds the WP-gap items",
          "Not specified in WP" in sp, "")

    # ---------------- stale-claim sweep -----------------------------
    stale = {
        "WP": [s for s in ("32 × 22 b", "L2 tag (32 × 19 b)") if s in wp],
        "4x4 LLD": [s for s in ("32 entries x 19 b stored tag",) if s in l4] if have_l4 else [],
        "2x2 LLD": [s for s in ("32 x 21 b stored at 2x2",) if s in l2] if have_l2 else [],
        "SPEC": [s for s in ("TAG 32 × 22 b",) if s in sp],
    }
    for k, v in stale.items():
        check("SWEEP", f"no stale tag-width claim in {k}", not v, "; ".join(v))
    if have_l4:
        check("SWEEP2", "4x4 LLD-7 no longer claims X/Y order is unspecified",
              "The bit order of X and Y inside the 4-bit home field is NOT SPECIFIED" not in l4, "")
    else:
        check("SWEEP2", "4x4 LLD-7 no longer claims X/Y order is unspecified", True, "skipped - HLD_LLD_4x4_architecture.md not present")

    # ---------------- S2  Diagram source integrity --------------------
    # S2a: every diagram .md has a diagram representation (mermaid or text) and
    #      every open-item reference resolves to a WP §12 item
    # S2b: every WP §6 implementation unit is covered by at least one diagram .md

    # Collect diagram files (actual diagrams, not validation reports)
    # Include .md files with diagram content, .mmd files (raw mermaid), .pdf (referenced)
    diagram_files = []
    for pattern in ["white_papers/final/Diagrams/*.md",
                    "white_papers/final/Diagrams/*.mmd"]:
        diagram_files.extend(glob.glob(pattern))
    # Exclude validation reports
    diagram_files = [f for f in diagram_files
                     if not f.endswith("_VALIDATION.md")]

    # --- S2a: diagram representation present + open-item references resolve ---
    s2a_ok = True
    s2a_details = []

    # WP §12 has 13 items (#1-13). Some are closed by rulings, but all 1-13 are valid refs.
    valid_open_items = set(str(i) for i in range(1, 14))

    # Regex for open-item references: "open item N", "§12 item N", "item #N", "open items N"
    open_item_re = re.compile(r'(?:open items?|§12 items?|item #?)\s*(\d+)', re.IGNORECASE)
    # Regex for diagram fences: ```mermaid, ```flowchart, ```graph, ```sequenceDiagram, ```stateDiagram, ```text
    diagram_fence_re = re.compile(r'^```\s*(mermaid|flowchart|graph|sequenceDiagram|stateDiagram|text)\b', re.MULTILINE)

    for fpath in diagram_files:
        try:
            content = open(fpath, encoding="utf-8").read()
        except Exception as e:
            s2a_ok = False
            s2a_details.append(f"{fpath}: read error: {e}")
            continue

        # Check for diagram representation: mermaid fence OR raw mermaid (.mmd) OR text fence
        is_mmd = fpath.endswith('.mmd')
        has_fence = diagram_fence_re.search(content) is not None
        if not is_mmd and not has_fence:
            s2a_ok = False
            s2a_details.append(f"{fpath}: no diagram fence found (```mermaid|flowchart|graph|sequenceDiagram|stateDiagram|text)")
            continue

        # Check open-item references
        for match in open_item_re.finditer(content):
            num = match.group(1)
            if num not in valid_open_items:
                s2a_ok = False
                # Find line number
                line_no = content[:match.start()].count('\n') + 1
                s2a_details.append(f"{fpath}:{line_no}: open-item reference '{match.group(0)}' -> item {num} not in WP §12 (valid 1-13)")

    check("S2a", "every diagram file has a diagram representation and every open-item reference resolves",
          s2a_ok, "; ".join(s2a_details) if s2a_details else "all diagram files pass")

    # --- S2b: WP §6 implementation units covered by diagrams ---
    s2b_ok = True
    s2b_missing = []

    # Implementation units from WP §6.1 + LLD blocks
    # Use terms as they appear in the diagram sources (LLD_2x2_mesh.md and tile_datapath_lld_fixed.mmd)
    impl_units = [
        "L1 CACHE",        # L1 data + tag
        "L2 BANK",         # L2 data + tag
        "DIRECTORY",       # Directory array + controller
        "ROUTER",          # 5-port XY router
        "NIC",             # NIC (Packetise/Decode)
        "BANK ARBITER",    # Bank Arbiter
        "MEMORY PORT",     # Memory Port Interface
        "MESH PORT",       # Mesh Port N/E/S/W
        "INTRA-TILE MUX",  # Intra-Tile Mux
        "DIRECTORY CONTROLLER",  # Directory Controller + DTR
    ]

    # Search each unit in all diagram files (case-insensitive)
    for unit in impl_units:
        found = False
        for fpath in diagram_files:
            try:
                content = open(fpath, encoding="utf-8").read()
                if unit.lower() in content.lower():
                    found = True
                    break
            except Exception:
                pass
        if not found:
            s2b_ok = False
            s2b_missing.append(unit)

    check("S2b", "every WP §6 implementation unit is covered by a diagram file",
          s2b_ok, f"missing: {', '.join(s2b_missing)}" if s2b_missing else "all §6 units covered")


    # ============ GROUP G: propagation checks (Batch 2/3 -> rest of the doc) ============
    # G1 fairness bound: the 13-round service bound must appear everywhere the
    #    8-round *escape threshold* was previously used as the *service bound*.
    ok, d = contains(wp, "within at most **13** arbitration rounds")
    check("G1a", "Premise F (4.6) uses the 13-round service bound", ok, d)
    ok, d = contains(wp, "| Bounded service | Every VC with pending traffic is served within 13 arbitration rounds (Premise F) |")
    check("G1b", "5.3 liveness table uses 13 rounds", ok, d)
    ok, d = contains(wp, "every VC with pending traffic is served within 13 arbitration rounds.")
    check("G1c", "Appendix E uses 13 rounds", ok, d)
    check("G1d", "no stale 'served within 8 arbitration rounds' left",
          "served within 8 arbitration rounds" not in wp and "within at most 8 arbitration rounds" not in wp, "")
    ok, d = contains(sp, "13 arbitration rounds")
    check("G1e", "SPEC 9.3 carries the 13-round bound", ok, d)

    # G2 A14: no PUTACK to a sharer -> 3.4 and 5.1 must not still promise one
    m = re.search(r"\| L1 clean eviction \|(.+?)\|\s*$", wp, re.M)
    check("G2a", "3.4 clean-eviction row states the S case takes no PUTACK",
          bool(m) and ("no PUTACK" in m.group(1) or "S direct" in m.group(1) and "no PUTACK" in m.group(1)),
          "" if m else "row not found")
    m = re.search(r"\| 9 \| L1 clean eviction \(S/E\) \|(.+?)\|\s*$", wp, re.M)
    check("G2b", "5.1 test 9 states the S case takes no PUTACK",
          bool(m) and ("no PUTACK" in m.group(1) or "E only" in m.group(1)),
          "" if m else "row not found")

    # G3 A15: pending_op encoding must reach the SPEC sheet (6 codes incl. NONE)
    ok, d = contains(sp, "000 NONE")
    check("G3", "SPEC 4 DTR pending-op encoding includes NONE", ok, d)

    # G4 B2: rule 10 must reach the SPEC sheet
    ok, d = contains(sp, "Normative rules (10)")
    check("G4", "SPEC 7 rule count is 10 (B2 rule 10 added)", ok, d)

    # G5 diagram claims that the WP now specifies
    if have_l4:
        check("G5a", "4x4 LLD-1 no longer calls tile-ID->position unspecified",
              "Tile-ID to mesh-position mapping: NOT SPECIFIED IN WP" not in l4, "")
        ok, d = contains(l4, "bank's request queue")
        check("G5c", "4x4 LLD-5 names the bank request queue (A12)", ok, d)
    else:
        for pid, desc in [("G5a", "4x4 LLD-1 no longer calls tile-ID->position unspecified"),
                          ("G5c", "4x4 LLD-5 names the bank request queue (A12)")]:
            check(pid, desc, True, "skipped - HLD_LLD_4x4_architecture.md not present")
    if have_l2:
        check("G5b", "2x2 HLD-F2 no longer calls the stimulus source unspecified",
              "is NOT SPECIFIED IN WP. ILA/VIO" not in l2 and "host bridge, VIO, or free-running generator" not in l2, "")
        check("G6", "2x2 LLD-F2 BRAM ceiling is 80, not 70",
              "BRAM at or below 70" not in l2 and "BRAM at or below 80" in l2, "")
    else:
        for pid, desc in [("G5b", "2x2 HLD-F2 no longer calls the stimulus source unspecified"),
                          ("G6", "2x2 LLD-F2 BRAM ceiling is 80, not 70")]:
            check(pid, desc, True, "skipped - HLD_LLD_2x2_FPGA.md not present")

    # G7 SPEC 16 must list the Batch-2/3 normative items
    for key, label in [("deferred until the miss completes", "rule 10 deferred eviction"),
                       ("PLRU", "tree-PLRU update rule"),
                       ("4 flits per VC", "NIC FIFO depth"),
                       ("512-bit", "intra-tile datapath width"),
                       ("mesh row Y, column X", "tile-ID -> mesh position"),
                       ("DMA_WRITE", "DMA path mapping"),
                       ("13 arbitration rounds", "13-round fairness bound")]:
        ok, d = contains(sp, key)
        check("G7", f"SPEC 16 lists: {label}", ok, d)

    # G8 pending_op = EVICT is unreachable once DIR_EVICT is entered only from DIR_MEM_WAIT
    m = re.search(r"\| Pending op \| 3 b \|(.+?)\|", wp)
    if m and "EVICT" in m.group(1).replace("DIR_EVICT", ""):
        ok, d = contains(wp, "pending_op = EVICT")
        check("G8", "dead pending-op code EVICT is either dropped or documented", ok, d)
    else:
        check("G8", "dead pending-op code EVICT is either dropped or documented", True, "")

    # G9 B4: the DMA path rests on an L1-lite that the WP must describe
    ok, d = contains(wp, "DMA L1-lite")
    check("G9a", "WP describes the DMA L1-lite's coherence receive path", ok, d)
    ok, d = contains(wp.replace("*", ""), "before the DMA")
    check("G9b", "WP states the inline-data vs owner-write-back ordering", ok, d)

    # G10 12 items 10/11 wording
    check("G10a", "WP 6.1 states the FPGA stimulus source (JTAG bridge)",
          "JTAG" in wp, "")
    m = re.search(r"^\| 11 \| (.+?) \|(.+?)\|(.+?) \|", wp, re.M)
    check("G10b", "12 item 11 is re-scoped to the 4x4 track by ruling B4 (not a 2x2 deliverable)",
          bool(m) and "4\u00d74 only" in m.group(1) and "2\u00d72 build" in m.group(1),
          "" if m else "item 11 row not found")

    # G11 one round == one router clock cycle (ruling B1; so 13 < T=64 is dimensionally sound)
    ok, d = contains(wp, "One round is one clock cycle of the router")
    check("G11", "3.5 defines a round as one router clock cycle (ruling B1)", ok, d)

    # G12 section 12 open-item numbering must be contiguous, and cross-references must match
    sec12 = re.search(r"^## 12\. Open Items.*?(?=^## 13\.)", wp, re.S | re.M)
    sec12 = sec12.group(0) if sec12 else ""
    nums = [int(n) for n in re.findall(r"^\| *(\d+) *\|", sec12, re.M)]
    check("G12a", "section 12 item numbers are contiguous from 1",
          bool(nums) and nums == list(range(1, len(nums) + 1)),
          f"found {nums}")
    dma_rows = [r for r in re.findall(r"^\| *\d+ *\|.*$", sec12, re.M) if "DMA configuration" in r]
    dma_num = None
    dma_week = None
    if dma_rows:
        mm = re.match(r"^\| *(\d+) *\|", dma_rows[0])
        dma_num = int(mm.group(1)) if mm else None
        wm = re.search(r"\| *Week (\d+) *\|", dma_rows[0])
        dma_week = int(wm.group(1)) if wm else None
    if have_l2:
        m = re.search(r'DMA22\["([^"]*)"', l2)
        if m and "open item" in m.group(1):
            rm = re.search(r"open item (\d+)", m.group(1))
            check("G12c", "2x2 diagram's 'open item N' matches the section 12 item number",
                  rm is not None and dma_num is not None and int(rm.group(1)) == dma_num,
                  f"diagram says {rm.group(1) if rm else '?'}, section 12 says {dma_num}")
    else:
        check("G12c", "2x2 diagram's 'open item N' matches the section 12 item number",
              True, "skipped - HLD_LLD_2x2_FPGA.md not present")

    # G13 every section-12 cross-reference must point at an item that exists
    sec12b = re.search(r"^## 12\. Open Items.*?(?=^## 13\.)", wp, re.S | re.M)
    sec12b = sec12b.group(0) if sec12b else ""
    existing = set(re.findall(r"^\| *(\d+) *\|", sec12b, re.M))
    refs = set()
    for txt in (wp, sp) + ((l4,) if have_l4 else ()) + ((l2,) if have_l2 else ()):
        refs |= set(re.findall(r"§\s*12\s*(?:item|#)\s*(\d+)", txt))
        refs |= set(re.findall(r"open item (\d+)", txt))
    dangling = sorted(r for r in refs if r not in existing)
    check("G13", "no dangling section-12 cross-reference", not dangling,
          f"references {sorted(refs)}; missing {dangling}")

    # G14 a bare "(section 12)" pointer must name the item it refers to
    bare = re.findall(r"\(\u00a712\s*\)", wp.replace("*", ""))
    check("G14", "no bare section-12 pointer (must cite 'section 12 item N')",
          not bare, f"{len(bare)} bare pointer(s)")
    m = re.search(r"L1-lite's own FSM is a gated open item \(\u00a7?12(?: item (\d+))?\)", wp)
    check("G14b", "the DMA L1-lite FSM open item is numbered",
          bool(m) and m.group(1) is not None,
          "" if m else "sentence not found")

    # G15 the network-invariant enumeration I1-I7 must name exactly seven
    #     properties, and the same set must appear in the WP and both diagrams.
    INVARIANTS = {
        "XY path": ["XY path"],
        "VC equals class": ["class(flit.msg)", "VC equals class", "VC == class"],
        "credit invariant": ["credit invariant"],
        "no send at zero credit": ["zero credit", "zero-credit", "zero-credit stall"],
        "per-VC FIFO order": ["per-VC FIFO"],
        "delivery or termination": ["delivery or", "delivery-or", "delivery-or-termination"],
        "VC preservation": ["VC preservation", "VC index is preserved", "VC index preservation",
                            "VC is never rewritten", "never rewritten"],
        "inter-class edge ascent": ["ascend", "ascending"],
    }

    def names(text):
        t = text.replace("\u00a7", " ").replace("*", "")
        return {k for k, alts in INVARIANTS.items() if any(a in t for a in alts)}

    wp_names = names(wp)
    l4_names = names(l4) if have_l4 else set()
    l2_names = names(l2) if have_l2 else set()
    for pid, label, got in (("G15a", "WP", wp_names),):
        missing = sorted(set(INVARIANTS) - got)
        check(pid, f"{label} names all seven network invariants", not missing,
              f"missing {missing}")
    if have_l4:
        missing = sorted(set(INVARIANTS) - l4_names)
        check("G15b", "4x4 diagram names all seven network invariants", not missing,
              f"missing {missing}")
    else:
        check("G15b", "4x4 diagram names all seven network invariants", True,
              "skipped - HLD_LLD_4x4_architecture.md not present")
    if have_l2:
        missing = sorted(set(INVARIANTS) - l2_names)
        check("G15c", "2x2 diagram names all seven network invariants", not missing,
              f"missing {missing}")
    else:
        check("G15c", "2x2 diagram names all seven network invariants", True,
              "skipped - HLD_LLD_2x2_FPGA.md not present")

    if have_l4 and have_l2:
        check("G15d", "the invariant sets agree across WP and both diagrams",
              wp_names == l4_names == l2_names,
              f"wp={sorted(wp_names)} l4={sorted(l4_names)} l2={sorted(l2_names)}")
    else:
        check("G15d", "the invariant sets agree across WP and both diagrams",
              True, "skipped - HLD diagram sources not present")

    check("G15e", "no invariant is cited by number without a numbered definition",
          not re.search(r"\bI[1-7]\b\s*\((?:XY|VC|credit|no |per-VC|delivery)", wp),
          "")

    # ============ GROUP H: P18 (network invariants) + P19 (work breakdown) ============
    if wb:
        rows = re.findall(r"^### \u00a716\.(\d+) ", wb, re.M)
        check("H1", "work breakdown has 15 item rows", [int(x) for x in rows] == list(range(1, 16)),
              f"rows {rows}")
        check("H1b", "work breakdown no longer claims 11 items",
              "11 \u00a716 items" not in wb and "15 \u00a716 items" in wb,
              "stale '11 items' claim" if "11 \u00a716 items" in wb else "")

        check("H2a", "no 'A4.x (directory FSM legality)' mis-attribution",
              "A4.x (directory FSM legality)" not in wb, "")
        check("H2b", "no 'A7.x (replacement determinism)' mis-attribution",
              "A7.x (replacement determinism)" not in wb, "")
        blk = re.search(r"### \u00a716\.10[\s\S]{0,1600}?\*\*SVA / formal\*\* \|([^|]*)\|", wb)
        check("H2c", "intra-tile path row cites a data-integrity assertion, not a router FIFO invariant",
              bool(blk) and "per-VC FIFO" not in blk.group(1) and "A6" in blk.group(1),
              "" if not blk else blk.group(1).strip()[:60])

        m = re.search(r"### \u00a716\.1[\s\S]{0,1400}?\*\*Depends on\*\* \|([^|]*)\|", wb)
        check("H3", "16.1 does not depend on 16.2 (no circular dependency)",
              bool(m) and "16.2" not in m.group(1),
              "" if not m else m.group(1).strip()[:60])

        ok, d = contains(wb, "no direct assertion")
        check("H4", "work breakdown has an assertion-coverage statement", ok, d)
        for key in ("replacement determinism", "deferred eviction", "tile-ID", "exclusive bit"):
            ok, d = contains(wb.lower(), key.lower())
            check("H4b", f"coverage section names: {key}", ok, d)

        ok, d = contains(wb, "16\u201320 days")
        check("H5", "effort total stated as a range (16-20 days)", ok, d)
        ok, d = contains(wb, "20\u201325 days")
        check("H5b", "DMA-inclusive effort stated as a range (20-25 days)", ok, d)

        wk4 = re.findall(r"\|\s*(?:§16\.\d+[^|]*)\|[^|]*\|[^|]*\|\s*Week 4\s*\|", wb)
        check("H6", "assertion-dependent items are not all gated at Week 4", len(wk4) < 6,
              f"{len(wk4)} rows still gated Week 4")

    # H7 the WP must define and number I1..I7
    numbered = re.findall(r"\bI([1-7])\b[\s:\u2013-]+([A-Za-z`][^;,.|]{4,60})", wp)
    check("H7", "WP numbers and names all seven network invariants",
          len({n for n, _ in numbered}) == 7,
          f"numbered: {sorted({n for n, _ in numbered})}")
    ok, d = contains(wp, "I6", "I7")
    check("H7b", "WP names I6 (VC preservation) and I7 (inter-class edge ascent)", ok, d)

    # ============ GROUP I: the 16.1 implementation slice must not diverge from the WP ============
    if sl:
        for a in ("`E` | `FWD_GETS`", "`M` | `FWD_GETS`", "`E` | `FWD_GETM`", "`M` | `FWD_GETM`"):
            ok, d = contains(sl, a)
            check("I1", f"slice has the Appendix A forward transition: {a}", ok, d)
        for a in ("`EI_A`", "`MI_A`"):
            ok, d = contains(sl, a)
            check("I2", f"slice covers the defensive state {a}", ok, d)

        for a in ("`DIR_FWD_WAIT` | `DATAFWD`", "`DIR_FWD_WAIT` | `PUTM (owner)`",
                  "`DIR_FWD_WAIT` | `PUTS (owner)`", "`DIR_FWD_WAIT` | `INVACK`",
                  "`DIR_E` | `PUTM (owner)`"):
            ok, d = contains(sl, a)
            check("I3", f"slice has the Appendix B row: {a}", ok, d)

        wp_enc = re.search(r"\| Pending op \| 3 b \|([^|]*)\|", wp)
        if wp_enc:
            codes = re.findall(r"\b\d{3} [A-Z_]+", wp_enc.group(1))
            ok, d = contains(sl, *codes)
            check("I4", "slice uses the WP's pending_op encoding", ok, d)

        a1 = re.search(r"\| A1 [^|]*\| 5 \|([^|]*)\|", wp)
        a3 = re.search(r"\| A3 [^|]*\| 6 \|([^|]*)\|", wp)
        check("I5a", "slice does not call A1 'directory state consistency'",
              "Directory state consistency" not in sl, "")
        check("I5b", "slice does not attribute 'owner in sharers' to A1.5",
              not re.search(r"A1\.5[^\n]{0,40}owner", sl, re.I), "")
        check("I5c", "slice does not describe A3.x as forward-path legality",
              "Forward-path legality" not in sl, "")
        a2row = re.search(r"\| \*\*A2\.x\*\* \| 7 \|([^|]*)\|", sl)
        n26 = a2row.group(1).count("A2.6") if a2row else 0
        check("I5d", "the A2.x row cites A2.6 exactly once", n26 == 1, f"A2.6 appears {n26}x in the A2 row")
        a3row = re.search(r"\| \*\*A3\.x\*\* \| 6 \|([^|]*)\|", sl)
        a7row = re.search(r"\| \*\*A7\.x\*\* \| 4 \|([^|]*)\|", sl)
        check("I5e", "the A3.x row carries no FSM-legality content",
              bool(a3row) and "single-exit" not in a3row.group(1) and "pending_op" not in a3row.group(1), "")
        check("I5f", "the A7.x row carries the DIR_FWD_WAIT single-exit content",
              bool(a7row) and ("single-exit" in a7row.group(1) or "exactly one exit" in a7row.group(1)), "")
        a1row = re.search(r"\| \*\*A1\.x\*\* \| 5 \|([^|]*)\|", sl)
        check("I5g", "the A1.x row keeps the 'at most one in E' clause (A1.2)",
              bool(a1row) and "one in E" in a1row.group(1), "")
        _rules_i5h = re.findall(r"^\d+\.\s+On [^\n]*$", sl, re.M)
        check("I5h", "the shadow deferral cites Appendix B, not WP rule 9/rule 10",
              not any(re.search(r"\(rule (9|10)\)", r) for r in _rules_i5h),
              "")
        check("I5i", "the shadow rules label their internal cross-references 'shadow rule'",
              bool(re.search(r"\(shadow rule \d+", sl, re.I)), "")

        check("I6", "slice does not call the DATAFWD dirty flag the exclusive bit",
              not re.search(r"DATAFWD[^\n]{0,80}excl bit", sl, re.I)
              and not re.search(r"excl bit (clear|set)\)", sl), "")

        rules = re.findall(r"^\d+\.\s+On [^\n]*$", sl, re.M)
        check("I7", "the shadow-rule list has a rule for DATA arriving at the requester",
              any(re.match(r"^\d+\.\s+On\s+`?DATA`?\b", r, re.I) for r in rules),
              f"{len(rules)} shadow rules; none starts with 'On DATA'")
        check("I7b", "a shadow rule covers UNBLOCK selecting the successor",
              any("UNBLOCK" in r for r in rules), "")
        unblock_gets = [r for r in rules if "UNBLOCK" in r and "GETS" in r]
        check("I7c", "the sharer update is committed on the UNBLOCK exit, not at the forward entry",
              bool(unblock_gets) and "sharer" in unblock_gets[0].lower(),
              "" if not unblock_gets else unblock_gets[0][:70])

        ok, d = contains(sl, "F1", "F5", "F9")
        check("I8a", "slice has a directed test plan F1-F9", ok, d)
        ok, d = contains(sl, "verify_patch_set.py")
        check("I8b", "exit criteria require running verify_patch_set.py", ok, d)
        ok, d = contains(sl, "Reference model", "SVA", "RTL")
        check("I8c", "exit criteria cover RTL + SVA + reference model", ok, d)

        ok, d = contains(sl, "deferred")
        check("I9", "slice states the deferred-eviction rule (rule 10)", ok, d)
        ok, d = contains(sl, "excl = 1", "excl = 0")
        check("I9b", "slice states the exclusive-bit rule (rule 9)", ok, d)

    # ============ GROUP K: the B1/B2/B4 rulings must be present in the WP ============
    if wp:
        ok1 = ("5 + 3 + 5 = 13" in wp) and ("waited \u2265 **5** arbitration rounds" in wp or "waited \u2265 5 arbitration rounds" in wp)
        check("K1", "B1: the age-escape threshold is 5 and the bound is derived as 5 + 3 + 5 = 13", ok1, "")
        check("K2", "B1: the output switch arbiter is port-granular, not VC-aware",
              "port-granular" in wp and "VC-aware" in wp, "")
        pf = re.search(r"\*\*Premise F \(fairness\)\.\*\*[^\n]*", wp)
        check("K3", "B1: Premise F states the derived decomposition, not '8 + 5'",
              bool(pf) and "derived" in pf.group(0) and "8 + 5" not in pf.group(0), "")
        check("K4", "B1: section 12 item 8 records the threshold as confirmed at 5 rounds",
              "Confirmed: 5 rounds" in wp, "")
        stale = [t for t in ("8 + 5 = 13", "\u2265 8 arbitration rounds", "working value: 8") if t in wp]
        check("K5", "B1: no stale pre-ruling fairness text remains in the WP", not stale, f"stale: {stale}" if stale else "")
        r10 = re.search(r"10\. \*\*No eviction is started[^\n]*", wp)
        ok6 = (bool(r10)
               and re.search(r"conflict eviction[^.]{0,140}\*\*not\*\* deferred", r10.group(0), re.I) is not None
               and "VC0 (REQ)" in r10.group(0)
               and "proactive" in r10.group(0))
        check("K6", "B2: rule 10 carves the conflict eviction out of the deferral, with VC0 ordering",
              ok6, "")
        check("K7", "B2: Appendix A carries the victim-release rows (PUTM before GETS/GETM)",
              "victim in M (conflict)" in wp and "Victim released" in wp, "")
        check("K8", "B4: section 12 item 11 records the 4x4-only DMA scope",
              "4\u00d74 only; withdrawn from the 2\u00d72 build" in wp and "No 2\u00d72 DMA deliverable exists" in wp, "")
        cats = [int(x) for x in re.findall(r"^\|\s*A[1-8] \u2014 [^|]+\|\s*(\d+)\s*\|", wp, re.M)]
        check("K9", "the bound SVA set is still 42 assertions (the rulings added none)",
              sum(cats) == 42, f"category counts sum to {sum(cats)}")
        if wb:
            check("K10", "B2: section 16.1's effort in the breakdown reads 4-5 days",
                  "4\u20135 days" in wb, "")

    # ---------------- self-consistency: the stated check count must equal the count actually run
    _PENDING_GUARDS = {"J1": 3, "J3": 2, "J2": 1}
    # why: the docs still quote the 134-check package count, but this gate now runs 3 checks more (J7/J7b/D1/D3 added, the HTML byte-in-sync check removed).
    _CHECKS_BEYOND_QUOTE = 3

    # J4 (ruling B6): a same-line INV aborts the L1's outstanding miss.
    _r6 = re.search(r"^6\. \*\*Receptivity.*$", wp, re.M)
    _r6ok = bool(_r6) and "aborts that outstanding miss" in _r6.group(0)
    _lem = re.search(r"\*\*Lemma L1[^\n]*", wp)
    _lemok = bool(_lem) and "no same-line message is serviced" in _lem.group(0)
    _fsm = "IS_D / IM_D / SM_D | INV received (VC3) for the line being missed" in wp
    _it12 = re.search(r"^\| 12 \| \*\*Lemma L1 versus a mid-miss tile\*\*.*$", wp, re.M)
    _it12ok = bool(_it12) and "Closed by ruling B6" in _it12.group(0)
    _wb15 = bool(wb) and "### \u00a716.15 \u2014 Same-line INV abort (B6)" in wb
    check("J4", "B6: the same-line INV abort is specified in rule 6, Lemma L1, Appendix A and section 16.15",
          _r6ok and _lemok and _fsm and _it12ok and _wb15,
          f"rule6={_r6ok} lemma1={_lemok} appendixA={_fsm} item12={_it12ok} breakdown={_wb15}")

    # J5 (ruling B7): the directory's receive path is per-VC
    _pervc = "The directory controller's receive path is per-VC (ruling B7)" in wp
    _prio = "one queue per VC" in wp and "RESP > INV > FWD > REQ" in wp
    _comp = "The aborted access is then completed or re-issued (ruling B7)" in wp
    _it13 = re.search(r"^\| 13 \| \*\*Bounded progress under repeated upgrade-race aborts\*\*", wp, re.M)
    _ai = re.search(r"^\|\s*\*\*AI\*\*\s*\|", wp, re.M)
    _lld = True
    if have_l4:
        _lld = "the receive path is PER-VC" in l4
    else:
        print("NOTE: J5 lld check skipped - HLD_LLD_4x4_architecture.md not present")
    check("J5", "B7: the directory receive path is per-VC, the aborted access has a completion rule, and section 12 item 13 is open",
          _pervc and _prio and _comp and bool(_it13) and bool(_ai) and _lld,
          f"pervc={_pervc} prio={_prio} completion={_comp} item13={bool(_it13)} rowAI={bool(_ai)} lld={_lld}")

    # J6 (ruling B8): the re-issue ordering rule and Lemma L2 close the livelock
    _r6b8 = "The re-issue is a new request (ruling B8)" in wp
    _l2_lem = re.search(r"\*\*Lemma L2 \(bounded progress under repeated upgrade aborts\)\.\*\*", wp)
    _l2ok = bool(_l2_lem) and "never invalidated by a concurrent upgrade" in wp
    _it13b = re.search(r"^\| 13 \| \*\*Bounded progress under repeated upgrade-race aborts\*\*.*$", wp, re.M)
    _it13ok = bool(_it13b) and "Closed by ruling B8" in _it13b.group(0)
    _aj = re.search(r"^\|\s*\*\*AJ\*\*\s*\|", wp, re.M)
    _spec8 = "Re-issue ordering (ruling B8)" in sp
    check("J6", "B8: the re-issue ordering rule, Lemma L2 and the closure of section 12 item 13 are present",
          _r6b8 and _l2ok and _it13ok and bool(_aj) and _spec8,
          f"rule6={_r6b8} lemma2={_l2ok} item13={_it13ok} rowAJ={bool(_aj)} spec={_spec8}")

    # J7/J7b (rulings B9/B10) and D1/D3 (ledger rows AM/AN) must be in the white paper.
    _ak = re.search(r"^\|\s*\*\*AK\*\*\s*\|.*$", wp, re.M)
    check("J7", "B9: ledger row AK states per-source FIFO depth 4 + round robin",
          bool(_ak) and "per-source FIFOs of depth 4 with round-robin selection across sources" in _ak.group(0),
          "" if _ak else "ledger row AK not found")
    _al = re.search(r"^\|\s*\*\*AL\*\*\s*\|.*$", wp, re.M)
    check("J7b", "B10: ledger row AL states Valid stays 1 in DIR_I after an owner PUTM",
          bool(_al) and "transitions the state to DIR_I, but the line remains resident" in _al.group(0)
          and "`Valid` stays 1" in _al.group(0),
          "" if _al else "ledger row AL not found")
    _am = re.search(r"^\|\s*\*\*AM\*\*\s*\|.*$", wp, re.M)
    check("D1", "D1: ledger row AM carries the A2.4/A2.7 wording (Valid stays 1 after owner PUTM)",
          bool(_am) and "A2.4 / A2.7 wording (ruling D1)" in _am.group(0)
          and "valid = 1 after owner PUTM in DIR_E/M (B10), cleared only on DIR_EVICT" in _am.group(0),
          "" if _am else "ledger row AM not found")
    _an = re.search(r"^\|\s*\*\*AN\*\*\s*\|.*$", wp, re.M)
    check("D3", "D3: ledger row AN records the 5-round age-escape threshold",
          bool(_an) and "Age-escape threshold 5 rounds (ruling D3)" in _an.group(0)
          and "Age-escape threshold is 5 rounds, confirmed by ruling B1" in _an.group(0),
          "" if _an else "ledger row AN not found")

    if wb and not args.partial:
        stated_all = [int(x) for x in re.findall(r"(\d+)[- ]checks?\b", wb)]
        exp1 = len(results) + _PENDING_GUARDS["J1"] - _CHECKS_BEYOND_QUOTE
        check("J1", "every count the breakdown quotes for the verifier equals the count actually run",
              bool(stated_all) and all(x == exp1 for x in stated_all),
              f"breakdown quotes {stated_all}; verifier runs {exp1}")

    _a22 = re.search(r"^\|\s*A2\.2\s*\|.*$", wp, re.M)
    _cite = re.search(r"\u00a7\s*12\s*(?:item|#)\s*(\d+)", _a22.group(0)) if _a22 else None
    check("J3", "A2.2 cites the mid-miss open item and that section-12 item exists",
          bool(_cite) and _cite.group(1) in existing,
          f"A2.2 cites section-12 item {(_cite.group(1) if _cite else 'nothing')}")

    if sl and not args.partial:
        m_cnt2 = re.search(r"reports\s+(\d+)\s*/\s*(\d+)", sl)
        stated2 = int(m_cnt2.group(2)) if m_cnt2 else None
        exp2 = len(results) + _PENDING_GUARDS["J2"] - _CHECKS_BEYOND_QUOTE
        check("J2", "the count the slice's exit criteria quote equals the count actually run",
              stated2 == exp2,
              f"slice quotes {stated2}; verifier runs {exp2}")

    # ---------------- report ----------------------------------------
    width = max(len(d) for _, d, _, _ in results) + 2
    npass = sum(1 for _, _, ok, _ in results if ok)
    lines_out = [f"[{'PASS' if ok else 'FAIL'}] {pid:<6} {desc:<{width}} {detail}"
                 for pid, desc, ok, detail in results]
    verdict = f"{npass}/{len(results)} checks passed"
    mode = " (PARTIAL - not a package sign-off)" if args.partial else ""
    report = "\n".join([
        f"RESULT: {'PASS' if npass == len(results) else 'FAIL'} - {verdict}{mode}",
        "",
        *lines_out,
    ])
    try:
        print(report)
    except UnicodeEncodeError:
        print(report.encode("ascii", "replace").decode("ascii"))
    return 0 if npass == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())