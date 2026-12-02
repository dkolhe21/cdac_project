"""
Directed cocotb tests for STEP 2.1 (DIR_EVICT scaffold, dir_ctrl.sv internals).

T1 evict_none          clean resident line -> different-address GETS -> EVICT_NONE
T2 evict_write_back    dirty resident line -> different-address GETS -> EVICT_WRITE_BACK
T3 evict_recall_owner  DIR_M owner -> different-address GETS -> EVICT_RECALL_OWNER
T4 evict_no_false      same-address GETS must NOT enter DIR_EVICT
T5 b10_guard           DIR_E owner PUTM keeps Valid=1 and never evicts

The TB drives only the frozen NoC flit port. Internal DIR_EVICT signals
(evict_sub, line_dirty) are observed hierarchically so no dir_ctrl port changes
are needed. On the unmodified RTL those signals do not exist yet; the safe
getter returns None, which makes T1-T3 fail (the red baseline).

Run:  cd tb_rtl_evidence/directed_dir_evict && make
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

# ---- tile_pkg encodings (must stay in sync with tile_pkg.sv) -----------
DIR_I, DIR_S, DIR_E, DIR_M = 0, 1, 2, 3
DIR_MEM_WAIT, DIR_FWD_WAIT, DIR_INV_WAIT, DIR_EVICT = 4, 5, 6, 7

EVICT_NONE, EVICT_INV_SHARERS, EVICT_RECALL_OWNER, EVICT_WRITE_BACK = 0, 1, 2, 3

FLIT_W    = 64
ADDR_W    = 32
LINE_BITS = 512

MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM = 0x0, 0x1, 0x2, 0x3
MSG_UNBLOCK, MSG_INV, MSG_INVACK = 0x4, 0x5, 0x6
MSG_DATA, MSG_FWD_GETS, MSG_FWD_GETM, MSG_DATAFWD, MSG_PUTACK = 0x7, 0x8, 0x9, 0xA, 0xB

VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3

HDR_DEST_LO, HDR_SRC_LO, HDR_MSG_LO, HDR_VC_LO = 56, 48, 44, 42
HDR_HEAD, HDR_TAIL, HDR_WE, HDR_EXCL, HDR_LEN_LO, HDR_ADDR_LO = 41, 40, 39, 38, 32, 0

ADDR_A = 0x0000_0040
ADDR_B = 0x0000_1040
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
    """Read a signal hierarchically; return None if it does not exist yet."""
    obj = dut
    for part in path.split("."):
        try:
            obj = getattr(obj, part)
        except AttributeError:
            return None
    try:
        return int(obj.value)
    except Exception:
        return None


async def _reset(dut):
    dut.rst_n.value = 0
    dut.noc_valid.value = 0
    dut.noc_flit.value = 0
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
        self.prev_rsp = 0

    async def start(self):
        while True:
            await RisingEdge(self.dut.clk)
            self._sample()

    def _sample(self):
        dut = self.dut
        self.trace.append((
            int(dut.dir_state_o.value),
            int(dut.dir_valid_o.value),
            _sig(dut, "u_dir.evict_sub"),
            _sig(dut, "u_dir.line_dirty"),
        ))
        if int(dut.bank_req_valid_o.value):
            self.banks.append((
                int(dut.bank_req_addr_o.value),
                int(dut.bank_req_is_write_o.value),
                int(dut.bank_req_dirty_o.value),
            ))
        rsp = int(dut.noc_rsp_valid.value)
        if rsp and not self.prev_rsp:
            f = int(dut.noc_rsp_flit.value)
            if (f >> HDR_HEAD) & 1:
                self.hdrs.append({
                    "msg":  (f >> HDR_MSG_LO) & 0xF,
                    "src":  (f >> HDR_SRC_LO) & 0xFF,
                    "dst":  (f >> HDR_DEST_LO) & 0xFF,
                    "addr": f & 0xFFFF_FFFF,
                })
        self.prev_rsp = rsp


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


async def _gets_to_e(dut, mon, addr, src=1):
    start = len(mon.hdrs)
    await _send_flit(dut, _hdr(MSG_GETS, src=src, dst=0, vc=VC_REQ, addr=addr))
    ok = await _wait_pred(dut, lambda: _wait_hdr(mon, MSG_DATA, addr, start) is not None, 200)
    assert ok, f"setup: no DATA for GETS {addr:#x}"
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=src, dst=0, vc=VC_RESP, addr=addr))
    ok = await _wait_state(dut, DIR_E, 200)
    assert ok, f"setup: did not reach DIR_E (state={int(dut.dir_state_o.value)})"


async def _getm_to_m(dut, mon, addr, src=1):
    start = len(mon.hdrs)
    await _send_flit(dut, _hdr(MSG_GETM, src=src, dst=0, vc=VC_REQ, addr=addr))
    ok = await _wait_pred(dut, lambda: _wait_hdr(mon, MSG_DATA, addr, start) is not None, 200)
    assert ok, f"setup: no DATA for GETM {addr:#x}"
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=src, dst=0, vc=VC_RESP, addr=addr))
    ok = await _wait_state(dut, DIR_M, 200)
    assert ok, f"setup: did not reach DIR_M (state={int(dut.dir_state_o.value)})"


async def _read_fill_b_and_unblock(dut, mon, src=2):
    """Wait for the DATA of the new line, then UNBLOCK it and check DIR_E."""
    start = len(mon.hdrs)
    ok = await _wait_pred(
        dut, lambda: _wait_hdr(mon, MSG_DATA, ADDR_B, start) is not None, 400)
    assert ok, "no DATA for the new line after the eviction"
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=src, dst=0, vc=VC_RESP, addr=ADDR_B))
    ok = await _wait_state(dut, DIR_E, 200)
    assert ok, f"did not reach DIR_E after the fill (state={int(dut.dir_state_o.value)})"


@cocotb.test()
async def test_T1_evict_none(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    # resident clean line A, state DIR_I, Valid=1
    await _gets_to_e(dut, mon, ADDR_A, src=1)
    await _send_flit(dut, _hdr(MSG_PUTS, src=1, dst=0, vc=VC_REQ, addr=ADDR_A))
    ok = await _wait_state(dut, DIR_I, 200)
    assert ok, "setup: did not reach DIR_I after the clean release"
    assert int(dut.dir_valid_o.value) == 1, "B10: Valid must stay 1 on a clean release"

    # different-address GETS must evict the resident clean line
    mark = len(mon.trace)
    await _send_flit(dut, _hdr(MSG_GETS, src=2, dst=0, vc=VC_REQ, addr=ADDR_B))
    ok = await _wait_pred(dut, lambda: _saw_state(mon, DIR_EVICT), 300)
    assert ok, "T1: GETS of a different address never entered DIR_EVICT"
    subs = [t[2] for t in mon.trace[mark:] if t[0] == DIR_EVICT]
    assert subs and subs[0] == EVICT_NONE, \
        f"T1: expected EVICT_NONE, saw evict_sub={subs}"
    assert _sig(dut, "u_dir.line_dirty") in (0, None), \
        "T1: the clean resident line must not be marked dirty"

    await _read_fill_b_and_unblock(dut, mon)
    assert int(dut.dir_owner_o.value) == 2, "T1: the new line must be owned by tile 2"
    assert int(dut.dir_dline_o.value) == ADDR_B, "T1: the directory must track line B"
    assert _valid_cleared_at_evict(mon), \
        "T1: Valid must clear on the DIR_EVICT -> DIR_MEM_WAIT exit"
    dut._log.info("T1 PASS: clean eviction EVICT_NONE, Valid cleared at EVICT, fill B")


@cocotb.test()
async def test_T2_evict_write_back(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    # dirty resident line A in DIR_I (owner PUTM writes the bank, keeps Valid)
    await _getm_to_m(dut, mon, ADDR_A, src=1)
    await _send_packet(dut, MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                       addr=ADDR_A, data=PAYLOAD_A)
    ok = await _wait_state(dut, DIR_I, 300)
    assert ok, "setup: did not reach DIR_I after the owner PUTM"
    assert int(dut.dir_valid_o.value) == 1, "B10: Valid must stay 1 on an owner PUTM"
    assert int(dut.bank_dirty_o.value) == 1, "setup: the bank line must be dirty"

    # different-address GETS must choose WRITE_BACK and read the victim first
    mark = len(mon.trace)
    bmark = len(mon.banks)
    await _send_flit(dut, _hdr(MSG_GETS, src=2, dst=0, vc=VC_REQ, addr=ADDR_B))
    ok = await _wait_pred(dut, lambda: _saw_state(mon, DIR_EVICT), 300)
    assert ok, "T2: GETS of a different address never entered DIR_EVICT"
    subs = [t[2] for t in mon.trace[mark:] if t[0] == DIR_EVICT]
    assert subs and subs[0] == EVICT_WRITE_BACK, \
        f"T2: expected EVICT_WRITE_BACK, saw evict_sub={subs}"

    # the victim read (A) must precede the fill read (B)
    await _read_fill_b_and_unblock(dut, mon)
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
    dut._log.info("T2 PASS: dirty eviction EVICT_WRITE_BACK, victim read before fill")


@cocotb.test()
async def test_T3_evict_recall_owner(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    # DIR_M owner 1
    await _getm_to_m(dut, mon, ADDR_A, src=1)

    # different-address GETS must recall the owner (INV) before filling
    mark = len(mon.trace)
    await _send_flit(dut, _hdr(MSG_GETS, src=2, dst=0, vc=VC_REQ, addr=ADDR_B))

    inv_seen = False
    evict_seen = False
    for _ in range(400):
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
    assert evict_seen, "T3: GETS of a different address never entered DIR_EVICT"
    subs = [t[2] for t in mon.trace[mark:] if t[0] == DIR_EVICT]
    assert subs and subs[0] == EVICT_RECALL_OWNER, \
        f"T3: expected EVICT_RECALL_OWNER, saw evict_sub={subs}"

    await _read_fill_b_and_unblock(dut, mon)
    assert int(dut.dir_dline_o.value) == ADDR_B, "T3: the directory must track line B"
    assert _valid_cleared_at_evict(mon), \
        "T3: Valid must clear on the DIR_EVICT -> DIR_MEM_WAIT exit"
    dut._log.info("T3 PASS: EVICT_RECALL_OWNER, owner INV/PUTM then fill B")


@cocotb.test()
async def test_T4_evict_no_false_trigger(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    await _gets_to_e(dut, mon, ADDR_A, src=1)
    await _send_flit(dut, _hdr(MSG_PUTS, src=1, dst=0, vc=VC_REQ, addr=ADDR_A))
    ok = await _wait_state(dut, DIR_I, 200)
    assert ok, "setup: did not reach DIR_I"

    # same-address GETS: a refill, never an eviction
    await _send_flit(dut, _hdr(MSG_GETS, src=2, dst=0, vc=VC_REQ, addr=ADDR_A))
    start = len(mon.hdrs)
    ok = await _wait_pred(
        dut, lambda: _wait_hdr(mon, MSG_DATA, ADDR_A, start) is not None, 300)
    assert ok, "T4: no DATA for the same-address refill"
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=2, dst=0, vc=VC_RESP, addr=ADDR_A))
    ok = await _wait_state(dut, DIR_E, 200)
    assert ok, "T4: did not reach DIR_E after the refill"
    assert not _saw_state(mon, DIR_EVICT), \
        "T4: a same-address GETS must not enter DIR_EVICT"
    dut._log.info("T4 PASS: same-address refill never evicts")


@cocotb.test()
async def test_T5_b10_guard(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    mon = _Mon(dut)
    cocotb.start_soon(mon.start())

    await _gets_to_e(dut, mon, ADDR_A, src=1)
    await _send_packet(dut, MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                       addr=ADDR_A, data=PAYLOAD_A)
    ok = await _wait_state(dut, DIR_I, 300)
    assert ok, "T5: did not reach DIR_I after the owner PUTM"
    for _ in range(20):
        await RisingEdge(dut.clk)
    assert int(dut.dir_valid_o.value) == 1, \
        "T5/B10: an owner PUTM must not clear Valid"
    assert not _saw_state(mon, DIR_EVICT), \
        "T5/B10: an owner PUTM must not enter DIR_EVICT"
    dut._log.info("T5 PASS: B10 Valid=1 on owner PUTM, no eviction")
