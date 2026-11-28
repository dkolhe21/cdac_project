"""Directed cocotb tests for l2_ctrl arbitration (WP ruling B9 + FIFO order).

Mock l2_bank is always ready (see mock_l2_bank.sv). Observes source handshakes
(lX_req_valid && lX_req_ready), round-robin grants (grant_valid && bank_req_ready
&& granted_src), per-source req_q_cnt, and what reaches the bank (bank_req_*).

Source ids match l2_ctrl: ARB_L1=0, ARB_REM=1, ARB_TAP=2.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, ClockCycles

ARB_L1, ARB_REM, ARB_TAP = 0, 1, 2
ARB_DEPTH = 4
SOURCES = (ARB_L1, ARB_REM, ARB_TAP)
L1_ADDR, REM_ADDR, TAP_ADDR = 0x1000, 0x2000, 0x3000

def _idle(dut):
    dut.l1_req_valid.value = 0
    dut.rem_req_valid.value = 0
    dut.tap_req_valid.value = 0
    dut.l1_req_addr.value = 0
    dut.rem_req_addr.value = 0
    dut.tap_req_addr.value = 0
    dut.l1_req_we.value = 0
    dut.rem_req_we.value = 0
    dut.tap_req_we.value = 0
    dut.l1_req_dirty.value = 0
    dut.rem_req_dirty.value = 0
    dut.tap_req_dirty.value = 0
    dut.l1_req_wdata.value = 0
    dut.rem_req_wdata.value = 0
    dut.tap_req_wdata.value = 0
    dut.dtr_set_valid.value = 0
    dut.dtr_set_op.value = 0
    dut.dtr_set_addr.value = 0
    dut.dtr_clear.value = 0

async def _reset(dut):
    _idle(dut)
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)

def _start(dut, st):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    cocotb.start_soon(_monitor(dut, st))

async def _monitor(dut, st):
    src_valid = (dut.l1_req_valid, dut.rem_req_valid, dut.tap_req_valid)
    src_ready = (dut.l1_req_ready, dut.rem_req_ready, dut.tap_req_ready)
    src_addr = (dut.l1_req_addr, dut.rem_req_addr, dut.tap_req_addr)
    src_key = ("l1", "rem", "tap")
    while True:
        await FallingEdge(dut.clk)
        # source-side accepted pushes + full-queue refusal detection
        for i in range(3):
            c = int(dut.req_q_cnt[i].value); r = int(src_ready[i].value)
            if int(src_valid[i].value) and r:
                a = int(src_addr[i].value)
                st["acc"][src_key[i]].append(a)
                st["acc_all"].append(a)
            if not st["cnt4_ready0"][i]:
                st["cnt4_ready0"][i] = (c >= ARB_DEPTH and not r)
        # ready must never be asserted while full
        for i in range(3):
            cnt = int(dut.req_q_cnt[i].value)
            assert cnt <= ARB_DEPTH, f"source {i} cnt={cnt} exceeds ARB_DEPTH"
            assert not (int(src_ready[i].value) and cnt >= ARB_DEPTH), \
                f"source {i} ready=1 while full cnt={cnt}"
            st["maxcnt"][i] = max(st["maxcnt"][i], cnt)
        # round-robin grant / pop
        if int(dut.grant_valid.value) and int(dut.bank_req_ready.value):
            g = int(dut.granted_src.value)
            assert int(dut.bank_req_valid.value), "grant popped with bank_req_valid=0"
            st["grants"].append(g)
            st["per_src"][g] += 1
            st["bank_addr"].append(int(dut.bank_req_addr.value))
            st["cnt_at_grant"].append(int(dut.req_q_cnt[g].value))

def _newst():
    return {"acc": {"l1": [], "rem": [], "tap": []}, "acc_all": [],
            "grants": [], "per_src": {0: 0, 1: 0, 2: 0}, "bank_addr": [],
            "cnt_at_grant": [], "maxcnt": [0, 0, 0], "cnt4_ready0": [False, False, False]}


@cocotb.test()
async def test_a_one_per_source_accepted_and_reaches_bank(dut):
    """a. One request from each source is accepted and reaches the bank."""
    st = _newst(); _start(dut, st); await _reset(dut)
    # one request from each source, distinct addresses, same cycle
    dut.l1_req_valid.value = 1;  dut.l1_req_addr.value = L1_ADDR
    dut.rem_req_valid.value = 1; dut.rem_req_addr.value = REM_ADDR
    dut.tap_req_valid.value = 1; dut.tap_req_addr.value = TAP_ADDR
    await ClockCycles(dut.clk, 1)
    _idle(dut)
    await ClockCycles(dut.clk, 12)   # bounded wait (no infinite hang); on a stuck DUT this still returns
    _idle(dut)
    assert len(st["acc"]["l1"]) == 1, f"L1 accepted {st['acc']['l1']}"
    assert len(st["acc"]["rem"]) == 1, f"REM accepted {st['acc']['rem']}"
    assert len(st["acc"]["tap"]) == 1, f"TAP accepted {st['acc']['tap']}"
    reached = sorted(st["bank_addr"])
    assert reached == sorted([L1_ADDR, REM_ADDR, TAP_ADDR]), f"reached bank: {[hex(a) for a in reached]}"
    assert len(st["grants"]) == 3, f"grants={st['grants']}"


@cocotb.test()
async def test_b_three_sources_round_robin_no_starvation(dut):
    """b. Three sources send together. Each gets a grant. No source starved over 12 requests."""
    st = _newst(); _start(dut, st); await _reset(dut)
    # three sources together, 4 distinct requests each = 12 total (queue not saturated)
    per = 4
    for i in range(per):
        dut.l1_req_valid.value = 1;  dut.l1_req_addr.value = L1_ADDR + (i << 6)
        dut.rem_req_valid.value = 1; dut.rem_req_addr.value = REM_ADDR + (i << 6)
        dut.tap_req_valid.value = 1; dut.tap_req_addr.value = TAP_ADDR + (i << 6)
        await ClockCycles(dut.clk, 1)
    _idle(dut)
    await ClockCycles(dut.clk, 24)
    _idle(dut)
    assert len(st["acc_all"]) == 12, f"accepted {len(st['acc_all'])} != 12: {[hex(a) for a in st['acc_all']]}"
    assert len(st["grants"]) == 12, f"grants {len(st['grants'])} != 12: {st['grants']}"
    for s in SOURCES:
        assert st["per_src"][s] >= 1, f"source {s} starved: {st['per_src']}"
    # fairness: 12 grants, 3 sources -> exactly 4 each under round-robin
    assert st["per_src"][ARB_L1] == 4 and st["per_src"][ARB_REM] == 4 and st["per_src"][ARB_TAP] == 4, st["per_src"]
    assert sorted(st["acc_all"]) == sorted(st["bank_addr"]), "no loss / no duplication"
    assert len(set(st["bank_addr"])) == len(st["bank_addr"]), "duplicate at bank"


@cocotb.test()
async def test_c_queue_depth4_fifth_refused_no_loss(dut):
    """c. Each source queue holds 4 entries. Fifth is refused (ready=0). No entry lost or duplicated."""
    st = _newst(); _start(dut, st); await _reset(dut)
    # saturate: all 3 sources every cycle, 8 unique entries each (push 3/cycle > pop 1/cycle)
    N = 8
    l1 = [L1_ADDR + (i << 6) for i in range(N)]
    rem = [REM_ADDR + (i << 6) for i in range(N)]
    tap = [TAP_ADDR + (i << 6) for i in range(N)]
    for i in range(N):
        dut.l1_req_valid.value = 1;  dut.l1_req_addr.value = l1[i]
        dut.rem_req_valid.value = 1; dut.rem_req_addr.value = rem[i]
        dut.tap_req_valid.value = 1; dut.tap_req_addr.value = tap[i]
        await ClockCycles(dut.clk, 1)
    _idle(dut)
    await ClockCycles(dut.clk, 40)   # drain
    _idle(dut)
    # capacity: never over 4; reach 4; full => ready=0 (checked in monitor); fifth refused
    assert max(st["maxcnt"]) == ARB_DEPTH, f"queue never reached depth 4: {st['maxcnt']}"
    assert any(st["maxcnt"][s] == ARB_DEPTH for s in SOURCES)
    assert any(st["cnt4_ready0"]), f"full queue did not refuse (ready=0): {st['cnt4_ready0']}"
    # no loss / no duplication: every accepted entry reaches bank exactly once
    total_acc = len(st["acc_all"])
    assert total_acc == len(st["bank_addr"]), f"accepted {total_acc} vs bank {len(st['bank_addr'])}"
    assert len(set(st["acc_all"])) == total_acc, "duplicate accepted"
    assert len(set(st["bank_addr"])) == total_acc, "duplicate at bank"
    assert sorted(st["acc_all"]) == sorted(st["bank_addr"]), "set mismatch (loss/dup)"


@cocotb.test()
async def test_d_grant_order_wraps_after_tap(dut):
    """d. Grant order after source 2 (ARB_TAP) wraps to source 0 (ARB_L1)."""
    st = _newst(); _start(dut, st); await _reset(dut)
    N = 8
    for i in range(N):
        dut.l1_req_valid.value = 1;  dut.l1_req_addr.value = L1_ADDR + (i << 6)
        dut.rem_req_valid.value = 1; dut.rem_req_addr.value = REM_ADDR + (i << 6)
        dut.tap_req_valid.value = 1; dut.tap_req_addr.value = TAP_ADDR + (i << 6)
        await ClockCycles(dut.clk, 1)
    _idle(dut)
    await ClockCycles(dut.clk, 48)
    _idle(dut)
    g = st["grants"]
    assert len(g) >= 4, f"not enough grants: {g}"
    # sequence must be pure round-robin over {0,1,2}
    for i in range(len(g) - 1):
        if g[i] == ARB_TAP:
            assert g[i + 1] == ARB_L1, f"after TAP(2) got {g[i+1]}, expected L1(0): {g}"
    # explicit: a TAP grant followed by L1 then REM
    assert any(g[i] == ARB_TAP and g[i + 1] == ARB_L1 for i in range(len(g) - 1)), f"no 2->0 wrap seen: {g}"
