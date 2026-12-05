# ram_history.md - append-only hourly memory history (one line per entry).
#
# Format: <timestamp> | <context> | Mem total=.. used=.. free=.. shared=.. buff/cache=.. available=.. | Swap total=.. used=.. free=..
#
# This file replaces the gitignored runtime log `ram.log` (supervisor ruling R-C).
# The source history (2026-11-29 .. 2026-12-03) was converted from the multi-line
# `free -m` blocks; new entries are appended as one line per hour.

2026-11-29T12:05:37+05:30 | (m1t1 explorer, G1 dirt map) | Mem total=15774 used=4455 free=7322 shared=708 buff/cache=5023 available=11319 | Swap total=7887 used=0 free=7887
2026-11-29T12:11:23+05:30 | (m1t1 explorer, G1 context packet written) | Mem total=15774 used=4876 free=1934 shared=808 buff/cache=10141 available=10898 | Swap total=7887 used=0 free=7887
2026-11-29T12:52:23+05:30 | (m1t1 explorer re-verification pass, G1 context packet §9) | Mem total=15774 used=4272 free=1814 shared=473 buff/cache=10494 available=11502 | Swap total=7887 used=0 free=7887
2026-11-29T13:02:44+05:30 | (m1t2 worker, G1 branch/FROZEN/scoped commit) | Mem total=15774 used=4334 free=1723 shared=522 buff/cache=10572 available=11440 | Swap total=7887 used=0 free=7887
2026-11-29T13:24:31+05:30 | (m1t3 critic, G1 commit scope review) | Mem total=15774 used=5168 free=800 shared=727 buff/cache=10866 available=10606 | Swap total=7887 used=0 free=7887
2026-11-29T15:04:06+05:30 | (m1t4 challenger, G1 collateral damage probe) | Mem total=15774 used=4818 free=1044 shared=709 buff/cache=10954 available=10956 | Swap total=7887 used=0 free=7887
2026-11-29T15:41:09+05:30 | (m1t5 auditor, G1 independent verification) | Mem total=15774 used=4908 free=934 shared=694 buff/cache=10959 available=10866 | Swap total=7887 used=0 free=7887
2026-11-29T16:31:37+05:30 | (m2t2 worker, G2 gate fix and new checks) | Mem total=15774 used=6657 free=1826 shared=932 buff/cache=8557 available=9117 | Swap total=7887 used=0 free=7887
2026-11-29T16:50:46+05:30 | (m2t3 critic, G2 gate logic review) | Mem total=15774 used=4323 free=3582 shared=595 buff/cache=8797 available=11451 | Swap total=7887 used=0 free=7887
2026-11-29T17:08:28+05:30 | (m2t4 challenger, G2 gate tampering probe) | Mem total=15774 used=4403 free=3199 shared=617 buff/cache=9123 available=11371 | Swap total=7887 used=0 free=7887
2026-11-29T17:54:54+05:30 | (m2t5 auditor, G2 independent gate run) | Mem total=15774 used=4404 free=3078 shared=622 buff/cache=9248 available=11370 | Swap total=7887 used=0 free=7887
2026-11-29T17:54:54+05:30 | (m2t5 auditor, G2 independent gate run) | Mem total=15774 used=4423 free=3023 shared=612 buff/cache=9273 available=11351 | Swap total=7887 used=0 free=7887
2026-11-29T20:06:16+05:30 | (m3t2 worker, P1 step 1.4 joint dir_ctrl+l2_ctrl+l2_bank suite) | Mem total=15774 used=7336 free=651 shared=676 buff/cache=8796 available=8438 | Swap total=7887 used=0 free=7887
2026-11-29T20:47:03+05:30 | (m3t3 critic, P1 bank RTL review - acceptance re-run, PLRU property check, response-routing probe) | Mem total=15774 used=9963 free=731 shared=780 buff/cache=6192 available=5811 | Swap total=7887 used=7 free=7880
2026-11-29T20:53:12+05:30 | (m3t4 challenger, P1 bank corner cases) | Mem total=15774 used=9985 free=1074 shared=791 buff/cache=5840 available=5789 | Swap total=7887 used=7 free=7880
2026-11-29T21:52:28+05:30 | (m3t4 challenger, P1 bank corner cases - final) | Mem total=15774 used=10987 free=1701 shared=854 buff/cache=4273 available=4787 | Swap total=7887 used=332 free=7555
2026-11-29T22:39:25+05:30 | (m3t2 worker re-dispatch, P1 1.4 rework - R3 adapter queue fix) | Mem total=15774 used=11095 free=1500 shared=775 buff/cache=4495 available=4679 | Swap total=7887 used=331 free=7556
2026-11-30T22:42:20+05:30 | (m1t1 explorer re-dispatch, pass 3 - G1 scope + dirt map re-verification) | Mem total=15772 used=7979 free=3732 shared=548 buff/cache=4942 available=7793 | Swap total=7887 used=0 free=7887
2026-11-30T23:51:31+05:30 | (m1t1 explorer re-dispatch, pass 4 - G1 scope + dirt map re-verification) | Mem total=15772 used=9526 free=1902 shared=535 buff/cache=5212 available=6246 | Swap total=7887 used=0 free=7887
2026-12-01T00:03:09+05:30 | (m1t2 worker re-dispatch, G1 - branch/FROZEN/scoped-commit re-verification) | Mem total=15772 used=9788 free=1631 shared=492 buff/cache=5177 available=5983 | Swap total=7887 used=0 free=7887
2026-12-01T00:13:45+05:30 | (m1t3 critic re-dispatch, G1 - commit scope re-verification) | Mem total=15772 used=9734 free=1659 shared=503 buff/cache=5214 available=6037 | Swap total=24271 used=0 free=24271
2026-12-01T01:14:18+05:30 | (m1t4 challenger re-dispatch, G1 - collateral damage probe attempt 2, branch @ 9ed0693) | Mem total=15772 used=10151 free=1091 shared=542 buff/cache=5404 available=5620 | Swap total=24271 used=0 free=24271
2026-12-01T07:05:42+05:30 | (m1t1 explorer re-dispatch, G1 - scope + dirt map pass 5, branch @ 9ed0693) | Mem total=15772 used=12734 free=1767 shared=465 buff/cache=2073 available=3037 | Swap total=24271 used=492 free=23779
2026-12-02T08:31:14+05:30 | (m1t1 explorer re-dispatch, G1 - scope + dirt map pass 6, branch @ 9ed0693) | Mem total=15772 used=2702 free=9578 shared=348 buff/cache=4173 available=13070 | Swap total=7887 used=0 free=7887
2026-12-02T08:50:05+05:30 | (m1t2 worker re-dispatch attempt 3, G1 - branch + 3-file FROZEN + scoped 6-path commit, branch @ 9ed0693) | Mem total=15772 used=2688 free=9589 shared=356 buff/cache=4184 available=13083 | Swap total=7887 used=0 free=7887
2026-12-02T09:08:28+05:30 | (m1t3 critic re-dispatch attempt 3, G1 - commit scope re-review on the moved branch tip @ 9ed0693) | Mem total=15772 used=2708 free=9565 shared=358 buff/cache=4190 available=13064 | Swap total=7887 used=0 free=7887
2026-12-02T14:04:38+05:30 | (step 2.2a mem_tap, pre-commit) | Mem total=15772 used=2944 free=7347 shared=349 buff/cache=6163 available=12827 | Swap total=7887 used=0 free=7887
2026-12-02T14:38:03+05:30 | (step 2.2b adapter, pre-commit) | Mem total=15772 used=3015 free=7250 shared=356 buff/cache=6196 available=12757 | Swap total=7887 used=0 free=7887
2026-12-02T14:39:58+05:30 | (step 2.2b complete) | Mem total=15772 used=2989 free=7273 shared=356 buff/cache=6199 available=12783 | Swap total=7887 used=0 free=7887
2026-12-02T14:47:43+05:30 | (step 2.2b follow-up complete) | Mem total=15772 used=2975 free=7281 shared=351 buff/cache=6201 available=12797 | Swap total=7887 used=0 free=7887
2026-12-02T14:58:20+05:30 | (step 2.2b fix complete) | Mem total=15772 used=3084 free=7117 shared=356 buff/cache=6260 available=12688 | Swap total=7887 used=0 free=7887
2026-12-02T15:10:00+05:30 | (step 2.3 phase 1 read-only) | Mem total=15772 used=3024 free=7167 shared=362 buff/cache=6276 available=12747 | Swap total=7887 used=0 free=7887
2026-12-02T16:53:59+05:30 | (step 2.3 phase 1 read-only) | Mem total=15772 used=3311 free=6876 shared=356 buff/cache=6274 available=12461 | Swap total=7887 used=0 free=7887
2026-12-02T17:43:48+05:30 | (step 2.3 complete) | Mem total=15772 used=3988 free=5842 shared=357 buff/cache=6633 available=11784 | Swap total=7887 used=0 free=7887
2026-12-02T17:43:48+05:30 | (step 2.3 complete) | Mem total=15772 used=8275 free=553 shared=933 buff/cache=8306 available=7496 | Swap total=7887 used=0 free=7887
2026-12-03T18:44:52+05:30 | step 2.3 re-submission full regression | Mem total=15772 used=2756 free=11298 shared=372 buff/cache=2379 available=13016 | Swap total=7887 used=0 free=7887
2026-12-03T18:52:33+05:30 | step 2.3 re-submission committed (a31f73f) | Mem total=15772 used=2614 free=11435 shared=327 buff/cache=2339 available=13158 | Swap total=7887 used=0 free=7887
2026-12-03 20:13:47 | step 2.3 acceptance round: V1-V7 evidence + rulings R-A/R-B/R-C | Mem total=15772 used=6215 free=4676 shared=552 buff/cache=5766 available=9557 | Swap total=7887 used=0 free=7887
2026-12-03 20:23:09 | step 2.3 acceptance round complete (R-A/R-B/R-C committed) | Mem total=15772 used=6208 free=4675 shared=552 buff/cache=5774 available=9563 | Swap total=7887 used=0 free=7887
2026-12-03 21:08:32 | step 2.3 F1-F5 round: F1 synthesis-guard check, F2 committed duplicate-DATAFWD regression, F3/F4 confirmations, F5 ruling | Mem total=15772 used=7713 free=2836 shared=1524 buff/cache=7080 available=8059 | Swap total=7887 used=0 free=7887
2026-12-03 23:43:13 | step 3.1 round: 3.1.1 L1 array (red-first 4/4 FAIL -> 4/4 PASS), 3.1.2 per-VC credit release (red-first T12 FAIL -> 11/11 PASS), 3.1.3 ovf_* == 0 invariant | Mem total=15772 used=7777 free=3135 shared=938 buff/cache=6131 available=7995 | Swap total=7887 used=0 free=7887
2026-12-05 08:52:36 | step 3.2 round: directory array 32 x packed 32-bit word (red-first 4/4 FAIL -> 4/4 PASS), dir_evict rewritten for the array-full trigger (red-first 5/5 FAIL -> 5/5 PASS), l1_array T5 multi-resident (red-first FAIL -> 5/5 PASS) | Mem total=15772 used=2658 free=11503 shared=347 buff/cache=2290 available=13113 | Swap total=7887 used=0 free=7887
2026-12-05 10:30:31 | step 4.1 round: NIC with per-VC credits (red-first 6/6 FAIL vs a stub NIC -> 6/6 PASS, 5/5 mutants caught) + the Q32 head-only LEN check in the mux (red-first T2+T13 FAIL -> 12/12 PASS) | Mem total=15772 used=2880 free=8660 shared=376 buff/cache=4940 available=12892 | Swap total=7887 used=0 free=7887
2026-12-05 13:07:45 | step 4.2 round: 5-port wormhole router - XY routing, VC preservation, 4-cycle hop latency, per-VC credits, the wormhole path reservation (the Q32 class: the header/body distinction is never taken from the HEAD bit), the age escape at 5 rounds and the port-granular switch arbiter (red-first 8/8 FAIL vs a stub router -> 8/8 PASS, 5/5 mutants caught) | Mem total=15772 used=2977 free=7884 shared=368 buff/cache=5611 available=12794 | Swap total=7887 used=0 free=7887
2026-12-05 15:11:24 | step 4.3 round: the structural cpu_tile - the L1 + the intra-tile mux + the local directory + the L2 slice + the memory channel + the NIC + the 5-port router in ONE module, with the MUX-NIC message bridge (the flit stream reassembled into one message, the HEAD bit never read on a body flit) and the one-deep link skid on the router LOCAL output (red-first 4/4 FAIL vs a stub tile -> 4/4 PASS, 5/5 mutants caught) | Mem total=15772 used=4843 free=5302 shared=537 buff/cache=6497 available=10929 | Swap total=7887 used=0 free=7887
2026-12-05 16:39:36 | step 5.1 round: the 2x2 mesh_top - the four corner tie-offs, the four links and the end-to-end coherence over the 2x2 mesh (red-first 5/5 FAIL vs a stub mesh -> 5/5 PASS, 5/5 mutants caught) | Mem total=15772 used=3838 free=6220 shared=494 buff/cache=6541 available=11934 | Swap total=7887 used=0 free=7887
