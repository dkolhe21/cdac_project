"""
Directed cocotb tests for the DIR_EVICT path after STEP 3.2 (the 32-entry
directory array).

Step 3.2 changed the eviction trigger: the directory no longer displaces its
single resident entry on every different-address request. It now evicts only
when the array is FULL (32 entries) and an untracked line is requested; the
victim is the LRU entry (the oldest age).

T1 evict_none          the 33rd fill evicts the clean LRU entry -> EVICT_NONE
T2 evict_write_back    the 33rd fill evicts the dirty LRU entry -> EVICT_WRITE_BACK
T3 evict_recall_owner  the 33rd fill evicts the DIR_E LRU entry -> EVICT_RECALL_OWNER
T4 evict_no_false      a GETS for a TRACKED line must not enter DIR_EVICT
T5 b10_guard           DIR_E owner PUTM keeps Valid=1 and never evicts

The TB drives only the frozen NoC flit port. Internal DIR_EVICT signals
(evict_sub, line_dirty) are observed hierarchically and the array itself is
read through the white-box probe (step 3.2).

Run:  cd tb_rtl_evidence/directed_dir_evict && make
Red-first baseline (a dir_ctrl WITHOUT the probe ports): make PROBE=0
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

# ---- tile_pkg encodings (must stay in sync with tile_pkg.sv) -----------
DIR_I, DIR_S, DIR_E, DIR_M = 0, 1, 2, 3
DIR_MEM_WAIT, DIR_FWD_WAIT, DIR_INV_WAIT, DIR_EVICT = 4, 5, 6, 7

EVICT_NONE, EVICT_INV_SHARERS, EVICT_RECALL_OWNER, EVICT_WRITE_BACK = 0, 1, 2, 3

FLIT_W    = 64
ADDR_W    = 32
LINE_BITS = 512

TILE_COUNT = 4          # N=2 -> 2x2 tiles
TILE_ID_W  = 2
VALID_BIT  = 3 + TILE_ID_W + TILE_COUNT   # Valid [9] in the packed word

MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM = 0x0, 0x1, 0x2, 0x3
MSG_UNBLOCK, MSG_INV, MSG_INVACK = 0x4, 0x5, 0x6
MSG_DATA, MSG_FWD_GETS, MSG_FWD_GETM, MSG_DATAFWD, MSG_PUTACK = 0x7, 0x8, 0x9, 0xA, 0xB

VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3

HDR_DEST_LO, HDR_SRC_LO, HDR_MSG_LO, HDR_VC_LO = 56, 48, 44, 42
HDR_HEAD, HDR_TAIL, HDR_WE, HDR_EXCL, HDR_LEN_LO, HDR_ADDR_LO = 41, 40, 39, 38, 32, 0

ADDR_A = 0x0000_0040
ADDR_B = 0x0000_1040
FILL_STEP = 0x40
PAYLOAD_A = (0xDEAD_BEEF << 480) | 0x0123_4567_89AB
PAYLOAD_B = (0xFEED_FACE << 480) | 0x7654_3210_FEDC


def _hdr(msg, src, dst, vc, addr, we=0, excl=0, length=1):
    h  = (dst & 0xFF) << HDR_DEST_LO
    h |= (src & 0xFF) << HDR_SRC_LO
    h |= (msg & 0xF)  << HDR_MSG_LO
    h |= (vc  & 0x3)  << HDR_VC_LO
    h |= 1            << HDR_HEAD
    h |= (1 if length == 1 else 0) << HDR_TAIL
    h |= (we & 1)     << HDR_WE
    h |= (excl & 1)   << HDR_EXCL
    h |= (length & 0x3F) << HDR_LEN_LO
    h |= (addr & 0xFFFF_FFFF) << HDR_ADDR_LO
    return h


def _body_flits(data):
    return [(data >> (i * 64)) & 0xFFFF_FFFF_FFFF_FFFF for i in range(8)]


def _sig(dut, path):
    """Read a signal hierarchically; return None if it does not exist yet.

    The dir_ctrl sits in a generate block (g_dir with the step-3.2 probe,
    g_dir_noprobe without it), so both paths are tried.
    """
    for prefix in ("g_dir.u_dir.", "g_dir_noprobe.u_dir."):
        obj = dut
        ok = True
        for part in (prefix + path).split("."):
            try:
                obj = getattr(obj, part)
            except AttributeError:
                ok = False
                break
        if ok:
            try:
                return int(obj.value)
            except Exception:
                return None
    return None


async def _reset(dut):
    dut.rst_n.value = 0
    dut.noc_valid.value = 0
    dut.noc_flit.value = 0
    dut.probe_idx.value = 0
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    for _ in range(2):
        await RisingEdge(dut.clk)


async def _send_flit(dut, flit):
    dut.noc_valid.value = 1
    dut.noc_flit.value = flit
    await RisingEdge(dut.clk)
    dut.noc_valid.value = 0
    dut.noc_flit.value = 0


async def _send_packet(dut, msg, src, dst, vc, addr, data, we=0):
    hdr = _hdr(msg, src, dst, vc, addr, we=we, length=9)
    dut.noc_valid.value = 1
    dut.noc_flit.value = hdr
    await RisingEdge(dut.clk)
    for bf in _body_flits(data):
        dut.noc_flit.value = bf
        await RisingEdge(dut.clk)
    dut.noc_valid.value = 0
    dut.noc_flit.value = 0


class _Mon:
    """Samples state, valid, evict_sub, bank requests and TX packet headers."""

    def __init__(self, dut):
        self.dut = dut
        self.trace = []      # (state, valid, evict_sub, line_dirty)
        self.banks = []      # (addr, is_write, dirty)
        self.hdrs = []       # {"msg","src","dst","addr"}

    async def start(self):
        while True:
            await RisingEdge(self.dut.clk)
            self._sample()

    def _sample(self):
        dut = self.dut
        self.trace.append((
            int(dut.dir_state_o.value),
            int(dut.dir_valid_o.value),
            _sig(dut, "evict_sub"),
            _sig(dut, "line_dirty"),
        ))
        if int(dut.bank_req_valid_o.value):
            self.banks.append((
                int(dut.bank_req_addr_o.value),
                int(dut.bank_req_is_write_o.value),
                int(dut.bank_req_dirty_o.value),
            ))
        # every header flit is recorded (the directory may send two 1-flit
        # messages in consecutive cycles, e.g. two INVs of a GETM sweep)
        if int(dut.noc_rsp_valid.value):
            f = int(dut.noc_rsp_flit.value)
            if (f >> HDR_HEAD) & 1:
                self.hdrs.append({
                    "msg":  (f >> HDR_MSG_LO) & 0xF,
                    "src":  (f >> HDR_SRC_LO) & 0xFF,
                    "dst":  (f >> HDR_DEST_LO) & 0xFF,
                    "addr": f & 0xFFFF_FFFF,
                })


async def _wait_state(dut, target, timeout=200):
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        if int(dut.dir_state_o.value) == target:
            return True
    return False


async def _wait_pred(dut, pred, timeout=300):
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        if pred():
            return True
    return False


def _wait_hdr(mon, msg, addr=None, start=0):
    for h in mon.hdrs[start:]:
        if h["msg"] == msg and (addr is None or h["addr"] == addr):
            return h
    return None


def _saw_state(mon, st):
    return any(t[0] == st for t in mon.trace)


def _evict_subs(mon):
    return [t[2] for t in mon.trace if t[0] == DIR_EVICT]


def _valid_cleared_at_evict(mon):
    for i in range(1, len(mon.trace)):
        if mon.trace[i - 1][0] == DIR_EVICT and mon.trace[i][1] == 0:
            return True
    return False


async def _probe(dut, idx):
    dut.probe_idx.value = idx & 0x1F
    await Timer(1, units="ns")
    return int(dut.probe_word.value), int(dut.probe_tag.value)


async def _scan(dut):
    """Read the whole array: a list of (word, tag) for the 32 entries."""
    out = []
    for i in range(32):
        out.append(await _probe(dut, i))
    return out


def _valid(word):
    return (word >> VALID_BIT) & 1


async def _gets_to_e(dut, mon, addr, src=1, no_evict=False):
    start = len(mon.hdrs)
    await _send_flit(dut, _hdr(MSG_GETS, src=src, dst=0, vc=VC_REQ, addr=addr))
    ok = False
    for _ in range(400):
        await RisingEdge(dut.clk)
        if _wait_hdr(mon, MSG_DATA, addr, start) is not None:
            ok = True
            break
        if no_evict and _saw_state(mon, DIR_EVICT):
            raise AssertionError(
                "the directory entered DIR_EVICT before the array was full "
                "(the pre-3.2 directory has no array: it displaces its single "
                "resident entry on every different-address request)")
    assert ok, f"setup: no DATA for GETS {addr:#x}"
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=src, dst=0, vc=VC_RESP, addr=addr))
    ok = await _wait_state(dut, DIR_E, 200)
    assert ok, f"setup: did not reach DIR_E (state={int(dut.dir_state_o.value)})"


async def _fill_slots(dut, mon, first, count, src=1):
    """Fill `count` array slots with fresh lines (slot first, first+1, ...)."""
    for i in range(first, first + count):
        await _gets_to_e(dut, mon, ADDR_A + i * FILL_STEP, src=src, no_evict=True)
        assert not _saw_state(mon, DIR_EVICT), \
            f"the directory evicted before the array was full (after slot {i})"


async def _read_fill_b_and_unblock(dut, mon, src=2):
    """Wait for the DATA of the new line, then UNBLOCK it and check DIR_E."""
    start = len(mon.hdrs)
    ok = await _wait_pred(
        dut, lambda: _wait_hdr(mon, MSG_DATA, ADDR_B, start) is not None, 600)
    assert ok, "no DATA for the new line after the eviction"
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=src, dst=0, vc=VC_RESP, addr=ADDR_B))
    ok = await _wait_state(dut, DIR_E, 200)
    assert ok, f"did not reach DIR_E after the fill (state={int(dut.dir_state_o.value)})"


@cocotb.test()
async def test_T1_evict_none(dut):
    """T1: the 33rd fill evicts the clean LRU entry (EVICT_NONE)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    # entry 0: a clean resident line (the owner releases it with a PUTS)
    await _gets_to_e(dut, mon, ADDR_A, src=1)
    await _send_flit(dut, _hdr(MSG_PUTS, src=1, dst=0, vc=VC_REQ, addr=ADDR_A))
    ok = await _wait_state(dut, DIR_I, 200)
    assert ok, "setup: did not reach DIR_I after the clean release"
    assert int(dut.dir_valid_o.value) == 1, "B10: Valid must stay 1 on a clean release"

    # the other 31 slots
    await _fill_slots(dut, mon, 1, 31, src=1)

    # the array is full but nothing may be evicted yet
    assert not _saw_state(mon, DIR_EVICT), \
        "T1: the directory evicted before the array was full"
    entries = await _scan(dut)
    assert all(_valid(w) for (w, _t) in entries), "T1: all 32 entries must be valid"
    assert entries[0][1] == ADDR_A, f"T1: entry 0 holds {entries[0][1]:#x}"

    # the 33rd line evicts the LRU entry (entry 0)
    mark = len(mon.trace)
    await _send_flit(dut, _hdr(MSG_GETS, src=2, dst=0, vc=VC_REQ, addr=ADDR_B))
    ok = await _wait_pred(dut, lambda: _saw_state(mon, DIR_EVICT), 400)
    assert ok, "T1: the 33rd fill never entered DIR_EVICT"
    subs = [t[2] for t in mon.trace[mark:] if t[0] == DIR_EVICT]
    assert subs and subs[0] == EVICT_NONE, \
        f"T1: expected EVICT_NONE, saw evict_sub={subs}"

    await _read_fill_b_and_unblock(dut, mon, src=2)
    entries = await _scan(dut)
    assert entries[0][1] == ADDR_B, \
        f"T1: the victim slot was not reused: it holds {entries[0][1]:#x}"
    assert entries[1][1] == ADDR_A + FILL_STEP, \
        f"T1: entry 1 was disturbed: it holds {entries[1][1]:#x}"
    assert int(dut.dir_dline_o.value) == ADDR_B, "T1: the directory must track line B"
    assert _valid_cleared_at_evict(mon), \
        "T1: Valid must clear on the DIR_EVICT -> DIR_MEM_WAIT exit"
    dut._log.info("T1 PASS: array-full eviction EVICT_NONE, the LRU slot reused")


@cocotb.test()
async def test_T2_evict_write_back(dut):
    """T2: the 33rd fill evicts the dirty LRU entry (EVICT_WRITE_BACK)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    # entry 0: a dirty resident line (the owner writes it back with a PUTM)
    await _gets_to_e(dut, mon, ADDR_A, src=1)
    await _send_packet(dut, MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                       addr=ADDR_A, data=PAYLOAD_A)
    ok = await _wait_state(dut, DIR_I, 300)
    assert ok, "setup: did not reach DIR_I after the owner PUTM"
    assert int(dut.dir_valid_o.value) == 1, "B10: Valid must stay 1 on an owner PUTM"
    assert int(dut.bank_dirty_o.value) == 1, "setup: the bank line must be dirty"

    # the other 31 slots
    await _fill_slots(dut, mon, 1, 31, src=1)
    assert not _saw_state(mon, DIR_EVICT), \
        "T2: the directory evicted before the array was full"

    # the 33rd line must choose WRITE_BACK and read the victim first
    mark = len(mon.trace)
    bmark = len(mon.banks)
    await _send_flit(dut, _hdr(MSG_GETS, src=2, dst=0, vc=VC_REQ, addr=ADDR_B))
    ok = await _wait_pred(dut, lambda: _saw_state(mon, DIR_EVICT), 400)
    assert ok, "T2: the 33rd fill never entered DIR_EVICT"
    subs = [t[2] for t in mon.trace[mark:] if t[0] == DIR_EVICT]
    assert subs and subs[0] == EVICT_WRITE_BACK, \
        f"T2: expected EVICT_WRITE_BACK, saw evict_sub={subs}"

    # the victim read (A) must precede the fill read (B)
    await _read_fill_b_and_unblock(dut, mon, src=2)
    reqs = mon.banks[bmark:]
    addrs = [(a, w) for (a, w, d) in reqs]
    try:
        ia = addrs.index((ADDR_A, 0))
        ib = addrs.index((ADDR_B, 0))
    except ValueError:
        raise AssertionError(f"T2: missing victim/fill bank reads, saw {addrs}")
    assert ia < ib, f"T2: the fill read of B was issued before the victim read of A: {addrs}"

    assert int(dut.dir_dline_o.value) == ADDR_B, "T2: the directory must track line B"
    assert _valid_cleared_at_evict(mon), \
        "T2: Valid must clear on the DIR_EVICT -> DIR_MEM_WAIT exit"
    dut._log.info("T2 PASS: array-full eviction EVICT_WRITE_BACK, victim read before fill")


@cocotb.test()
async def test_T3_evict_recall_owner(dut):
    """T3: the 33rd fill recalls the DIR_E owner of the LRU entry."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    # entry 0: a DIR_E line owned by tile 1 (never released)
    await _gets_to_e(dut, mon, ADDR_A, src=1)

    # the other 31 slots
    await _fill_slots(dut, mon, 1, 31, src=1)
    assert not _saw_state(mon, DIR_EVICT), \
        "T3: the directory evicted before the array was full"

    # the 33rd line must recall the owner (INV) before filling
    mark = len(mon.trace)
    await _send_flit(dut, _hdr(MSG_GETS, src=2, dst=0, vc=VC_REQ, addr=ADDR_B))

    inv_seen = False
    evict_seen = False
    for _ in range(600):
        await RisingEdge(dut.clk)
        if not inv_seen and _wait_hdr(mon, MSG_INV, ADDR_A) is not None:
            inv_seen = True
            await _send_packet(dut, MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                               addr=ADDR_A, data=PAYLOAD_A)
        if _saw_state(mon, DIR_EVICT):
            evict_seen = True
        if inv_seen and evict_seen:
            break
    assert inv_seen, "T3: the directory never sent INV to the owner"
    assert evict_seen, "T3: the 33rd fill never entered DIR_EVICT"
    subs = [t[2] for t in mon.trace[mark:] if t[0] == DIR_EVICT]
    assert subs and subs[0] == EVICT_RECALL_OWNER, \
        f"T3: expected EVICT_RECALL_OWNER, saw evict_sub={subs}"

    await _read_fill_b_and_unblock(dut, mon, src=2)
    assert int(dut.dir_dline_o.value) == ADDR_B, "T3: the directory must track line B"
    entries = await _scan(dut)
    assert entries[0][1] == ADDR_B, \
        f"T3: the victim slot was not reused: it holds {entries[0][1]:#x}"
    assert _valid_cleared_at_evict(mon), \
        "T3: Valid must clear on the DIR_EVICT -> DIR_MEM_WAIT exit"
    dut._log.info("T3 PASS: array-full eviction EVICT_RECALL_OWNER, owner INV/PUTM then fill")


@cocotb.test()
async def test_T4_evict_no_false_trigger(dut):
    """T4: a GETS for a TRACKED line must not enter DIR_EVICT."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    # a full array of 32 tracked lines
    await _fill_slots(dut, mon, 0, 32, src=1)
    before = await _scan(dut)
    assert all(_valid(w) for (w, _t) in before), "T4: all 32 entries must be valid"

    # a GETS for a tracked line (entry 5) is served from the array
    tracked = ADDR_A + 5 * FILL_STEP
    start = len(mon.hdrs)
    await _send_flit(dut, _hdr(MSG_GETS, src=2, dst=0, vc=VC_REQ, addr=tracked))
    ok = await _wait_pred(
        dut, lambda: _wait_hdr(mon, MSG_FWD_GETS, tracked, start) is not None, 400)
    assert ok, "T4: no FWD_GETS for the tracked line"
    # the owner forwards the line
    await _send_packet(dut, MSG_DATAFWD, src=1, dst=0, vc=VC_RESP,
                       addr=tracked, data=PAYLOAD_A)
    ok = await _wait_pred(
        dut, lambda: _wait_hdr(mon, MSG_DATA, tracked, start) is not None, 400)
    assert ok, "T4: no DATA for the tracked line"
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=2, dst=0, vc=VC_RESP, addr=tracked))
    ok = await _wait_state(dut, DIR_S, 200)
    assert ok, f"T4: did not reach DIR_S (state={int(dut.dir_state_o.value)})"

    assert not _saw_state(mon, DIR_EVICT), \
        "T4: a GETS for a tracked line must not enter DIR_EVICT"
    after = await _scan(dut)
    assert [t for (_w, t) in after] == [t for (_w, t) in before], \
        "T4: a tracked-line GETS must not change the array"
    dut._log.info("T4 PASS: a tracked-line GETS never evicts")


@cocotb.test()
async def test_T5_b10_guard(dut):
    """T5: an owner PUTM keeps Valid=1 and never evicts."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    # a full array of 32 tracked lines
    await _fill_slots(dut, mon, 0, 32, src=1)
    active = ADDR_A + 31 * FILL_STEP

    # the owner of the active entry writes the line back
    await _send_packet(dut, MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                       addr=active, data=PAYLOAD_A)
    ok = await _wait_state(dut, DIR_I, 300)
    assert ok, "T5: did not reach DIR_I after the owner PUTM"
    for _ in range(20):
        await RisingEdge(dut.clk)
    assert int(dut.dir_valid_o.value) == 1, \
        "T5/B10: an owner PUTM must not clear Valid"
    assert not _saw_state(mon, DIR_EVICT), \
        "T5/B10: an owner PUTM must not enter DIR_EVICT"

    word, tag = await _probe(dut, 31)
    assert tag == active, f"T5: the active entry moved to {tag:#x}"
    assert _valid(word) == 1, "T5/B10: the packed word must keep Valid=1"
    dut._log.info("T5 PASS: B10 Valid=1 on owner PUTM, no eviction")
