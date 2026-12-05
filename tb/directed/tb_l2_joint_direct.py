"""tb_l2_joint_direct.py — step 1.4: dir_ctrl + l2_ctrl + l2_bank (DIRECT harness).

Three explicit instantiations (u_dir, u_l2, u_l2.u_bank). NO generated wrapper.
The R3 adapter is PYTHON: a list with push/pop (class _Adapter), inspectable and
breakpoint-able in isolation. dir_ctrl has NO ready and pulses bank_req_valid
for one cycle; the adapter latches those requests, hands them to l2_ctrl's REM
FIFO and forwards the matching read response back to dir_ctrl.

Ported from tb_l2_joint.py, same stimuli and assertions: J1 (GETS miss), J2
(GETM), J3 (owner PUTM, Valid stays 1), J4 (read-back of the PUTM payload),
J5 (two consecutive-cycle writes), J6 (six truncated PUTMs), J7 (burst beyond
the queue depth raises overflow + recovers).
Run: make -C tb/directed MODULE=tb_l2_joint_direct
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge

DIR_I, DIR_S, DIR_E, DIR_M, DIR_MEM_WAIT = 0, 1, 2, 3, 4
FLIT_W    = 64
LINE_BITS = 512
MASK64    = (1 << 64) - 1
MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM = 0x0, 0x1, 0x2, 0x3
MSG_UNBLOCK, MSG_DATA, MSG_PUTACK = 0x4, 0x7, 0xB
VC_REQ, VC_RESP = 0, 2
HDR_DEST_LO, HDR_SRC_LO, HDR_MSG_LO, HDR_VC_LO = 56, 48, 44, 42
HDR_HEAD, HDR_TAIL, HDR_WE, HDR_EXCL, HDR_LEN_LO, HDR_ADDR_LO = 41, 40, 39, 38, 32, 0

ADDR_A = 0x0000_0040   # GETS miss line
ADDR_B = 0x0000_1040   # GETM / PUTM / read-back line
ADDR_C = 0x0000_3040   # J5 line (own L2 set: no eviction can hide a lost write)
PAYLOAD = (0xCAFEBABE << 480) | 0x1234_5678_ABCD
PAYLOAD_C = (0xC0FFEE00 << 480) | 0x1234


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
    return [(data >> (i * 64)) & MASK64 for i in range(8)]


async def _reset(dut):
    dut.rst_n.value = 0
    dut.noc_valid.value = 0
    dut.noc_flit.value = 0
    # explicit idle on the R3 paths: l2_rem_req_valid / d_bank_rsp_valid are
    # driven by the Python adapter; leave them 0 until it starts
    dut.l2_rem_req_valid.value = 0
    dut.l2_rem_req_addr.value = 0
    dut.l2_rem_req_we.value = 0
    dut.l2_rem_req_dirty.value = 0
    dut.l2_rem_req_wdata.value = 0
    dut.d_bank_rsp_valid.value = 0
    dut.d_bank_rsp_rdata.value = 0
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


async def _send_packet(dut, msg, src, dst, vc, addr, data=0, we=0):
    await _send_flit(dut, _hdr(msg, src, dst, vc, addr, we=we, length=9))
    for bf in _body_flits(data):
        await _send_flit(dut, bf)


class _TxLog:
    def __init__(self, dut):
        self.dut = dut
        self.flits = []

    async def _collect(self):
        while True:
            await FallingEdge(self.dut.clk)
            if int(self.dut.noc_rsp_valid.value):
                self.flits.append(int(self.dut.noc_rsp_flit.value))

    def start(self):
        cocotb.start_soon(self._collect())

    def messages(self):
        out = []
        i = 0
        while i < len(self.flits):
            f = self.flits[i]
            if ((f >> HDR_HEAD) & 1) == 0:
                i += 1
                continue
            length = (f >> HDR_LEN_LO) & 0x3F
            if length < 1 or i + length > len(self.flits):
                break
            data = 0
            for k, b in enumerate(self.flits[i + 1:i + length]):
                data |= (b & MASK64) << (k * 64)
            out.append({
                "msg":  (f >> HDR_MSG_LO) & 0xF,
                "dst":  (f >> HDR_DEST_LO) & 0xFF,
                "src":  (f >> HDR_SRC_LO) & 0xFF,
                "addr": f & 0xFFFF_FFFF,
                "excl": (f >> HDR_EXCL) & 1,
                "data": data,
            })
            i += length
        return out

    def of_type(self, msg):
        return [m for m in self.messages() if m["msg"] == msg]


async def _wait_state(dut, state, timeout=100):
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        if int(dut.dir_state_o.value) == state:
            return True
    return False


async def _wait_msg(tx, msg, count=1, timeout=100):
    for _ in range(timeout):
        await RisingEdge(tx.dut.clk)
        if len(tx.of_type(msg)) >= count:
            return True
    return False


async def _send_truncated_putm(dut, addr, src=1):
    """PUTM with LEN=1 (expected 9): dir_ctrl publishes it immediately, zero-data."""
    await _send_flit(dut, _hdr(MSG_PUTM, src=src, dst=0, vc=VC_REQ, addr=addr))


async def _read_line(dut, tx, addr, src=1):
    before = len(tx.of_type(MSG_DATA))
    await _send_flit(dut, _hdr(MSG_GETS, src=src, dst=0, vc=VC_REQ, addr=addr))
    for _ in range(200):
        await RisingEdge(dut.clk)
        if len(tx.of_type(MSG_DATA)) > before:
            break
    else:
        raise AssertionError(f"the directory never answered DATA for {addr:#x}")
    data = tx.of_type(MSG_DATA)[-1]["data"]
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=src, dst=0, vc=VC_RESP, addr=addr))
    for _ in range(20):
        await RisingEdge(dut.clk)
    await _send_flit(dut, _hdr(MSG_PUTS, src=src, dst=0, vc=VC_RESP, addr=addr))
    for _ in range(20):
        await RisingEdge(dut.clk)
    return data


async def _gets_to_dir_e(dut, tx, addr, src=1):
    """GETS (bank miss) -> DATA -> UNBLOCK -> DIR_E with `src` as owner."""
    await _send_flit(dut, _hdr(MSG_GETS, src=src, dst=0, vc=VC_REQ, addr=addr))
    ok = await _wait_msg(tx, MSG_DATA, timeout=100)
    assert ok, "the directory did not answer DATA to the GETS"
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=src, dst=0, vc=VC_RESP, addr=addr))
    ok = await _wait_state(dut, DIR_E, timeout=100)
    assert ok, f"the directory did not reach DIR_E (state={int(dut.dir_state_o.value)})"


async def _getm_to_dir_m(dut, tx, addr, src=1):
    """GETM (bank miss) -> DATA -> UNBLOCK -> DIR_M with `src` as owner."""
    await _send_flit(dut, _hdr(MSG_GETM, src=src, dst=0, vc=VC_REQ, addr=addr))
    ok = await _wait_msg(tx, MSG_DATA, timeout=100)
    assert ok, "the directory did not answer DATA to the GETM"
    await _send_flit(dut, _hdr(MSG_UNBLOCK, src=src, dst=0, vc=VC_RESP, addr=addr))
    ok = await _wait_state(dut, DIR_M, timeout=100)
    assert ok, f"the directory did not reach DIR_M (state={int(dut.dir_state_o.value)})"


class _Adapter:
    """The R3 adapter, in Python. A list with push/pop. dir_ctrl has no ready."""

    def __init__(self, dut, depth=8):
        self.dut = dut
        self.depth = depth
        self.q = []
        self.busy = 0
        self.busy_read = 0
        self.overflow = 0   # sticky overflow flag (never dropped silently)
        self.hit = 0        # last bank response hit flag

    def pending(self):
        return len(self.q)

    async def start(self):
        while True:
            await FallingEdge(self.dut.clk)
            self._step()

    def _step(self):
        dut = self.dut
        head = self.q[0] if self.q else None
        req_valid = (len(self.q) != 0) and not self.busy
        # ---- drive the head into l2_ctrl's REM source -----------------------
        if req_valid:
            dut.l2_rem_req_valid.value = 1
            dut.l2_rem_req_addr.value  = head["addr"]
            dut.l2_rem_req_we.value    = head["we"]
            dut.l2_rem_req_dirty.value = head["dirty"]
            dut.l2_rem_req_wdata.value = head["data"]
        else:
            dut.l2_rem_req_valid.value = 0
            dut.l2_rem_req_addr.value  = 0
            dut.l2_rem_req_we.value    = 0
            dut.l2_rem_req_dirty.value = 0
            dut.l2_rem_req_wdata.value = 0

        # ---- observe l2_ctrl's response -------------------------------------
        l2_valid = int(dut.l2_rem_resp_valid.value)
        l2_hit   = int(dut.l2_rem_resp_hit.value)
        l2_data  = int(dut.l2_rem_resp_data.value)
        busy_read = self.busy_read
        if l2_valid:
            self.hit = l2_hit
        if l2_valid and self.busy:
            self.busy = 0

        # only a READ response goes back to dir_ctrl
        if l2_valid and busy_read:
            dut.d_bank_rsp_valid.value = 1
            dut.d_bank_rsp_rdata.value = l2_data
        else:
            dut.d_bank_rsp_valid.value = 0
            dut.d_bank_rsp_rdata.value = 0

        # ---- latch dir_ctrl's one-cycle bank request ------------------------
        if int(dut.d_bank_req_valid.value):
            space = (len(self.q) < self.depth) or req_valid
            if space:
                self.q.append({
                    "addr":  int(dut.d_bank_req_addr.value),
                    "we":    int(dut.d_bank_req_is_write.value),
                    "dirty": int(dut.d_bank_req_dirty.value),
                    "data":  int(dut.d_bank_req_wdata.value),
                })
            else:
                self.overflow = 1

        # ---- pop the head when l2_ctrl accepts ------------------------------
        if req_valid and int(dut.l2_rem_req_ready.value):
            head = self.q.pop(0)
            self.busy = 1
            self.busy_read = 1 - head["we"]


async def _wait_adapter_idle(dut, timeout=100):
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        if adp.pending() == 0 and adp.busy == 0:
            return True
    return False


adp = None


def _adp_overflow(dut):
    return adp.overflow


def _adp_hit_ok(dut):
    return bool(adp.hit)


def _new_adapter(dut):
    global adp
    adp = _Adapter(dut)
    cocotb.start_soon(adp.start())
    return adp


@cocotb.test()
async def test_J1_gets_miss(dut):
    """J1: GETS miss - the directory reads the bank and answers DATA."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    tx = _TxLog(dut)
    tx.start()
    _new_adapter(dut)

    await _gets_to_dir_e(dut, tx, ADDR_A)

    data = tx.of_type(MSG_DATA)
    assert len(data) == 1, f"expected exactly one DATA, got {len(data)}"
    assert data[0]["dst"] == 1, "DATA must go to the requester"
    assert data[0]["addr"] == ADDR_A, "DATA must carry the requested line"
    assert data[0]["data"] == 0, "a cold bank must answer zeros"
    assert int(dut.dir_valid_o.value) == 1, "the line must stay allocated (B10)"
    assert int(dut.dir_owner_o.value) == 1, "the requester must own the line"
    dut._log.info("J1 PASS: GETS miss -> DATA(0) -> UNBLOCK -> DIR_E, Valid=1")


@cocotb.test()
async def test_J2_getm(dut):
    """J2: GETM - the requester ends up owning the line in DIR_M."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    tx = _TxLog(dut)
    tx.start()
    _new_adapter(dut)

    await _getm_to_dir_m(dut, tx, ADDR_B)

    assert int(dut.dir_state_o.value) == DIR_M, "the directory must be in DIR_M"
    assert int(dut.dir_owner_o.value) == 1, "the requester must own the line"
    assert int(dut.dir_valid_o.value) == 1, "the line must stay allocated (B10)"
    data = tx.of_type(MSG_DATA)
    assert len(data) == 1, f"expected exactly one DATA, got {len(data)}"
    assert data[0]["excl"] == 1, "the answer to a GETM must be exclusive"
    assert data[0]["data"] == 0, "a cold bank must answer zeros"
    dut._log.info("J2 PASS: GETM -> DATA(excl) -> UNBLOCK -> DIR_M, Valid=1")


@cocotb.test()
async def test_J3_owner_putm(dut):
    """J3: owner PUTM - dirty write-back into the bank, Valid stays 1 (B10)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    tx = _TxLog(dut)
    tx.start()
    _new_adapter(dut)

    await _getm_to_dir_m(dut, tx, ADDR_B)

    await _send_packet(dut, msg=MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                       addr=ADDR_B, data=PAYLOAD)
    ok = await _wait_state(dut, DIR_I, timeout=100)
    assert ok, f"the directory did not reach DIR_I (state={int(dut.dir_state_o.value)})"
    assert int(dut.dir_valid_o.value) == 1, "Valid must stay 1 after an owner PUTM (B10)"

    ok = await _wait_msg(tx, MSG_PUTACK, timeout=100)
    assert ok, "the owner did not get a PUTACK"
    ack = tx.of_type(MSG_PUTACK)[-1]
    assert ack["dst"] == 1, "the PUTACK must go to the owner"
    assert ack["addr"] == ADDR_B, "the PUTACK must carry the released line"
    dut._log.info("J3 PASS: owner PUTM -> bank write (dirty=1), DIR_I, Valid=1, PUTACK")


@cocotb.test()
async def test_J4_gets_reads_back_the_putm_payload(dut):
    """J4: the line the owner wrote is read back through the bank."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    tx = _TxLog(dut)
    tx.start()
    _new_adapter(dut)

    await _getm_to_dir_m(dut, tx, ADDR_B)
    await _send_packet(dut, msg=MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                       addr=ADDR_B, data=PAYLOAD)
    ok = await _wait_state(dut, DIR_I, timeout=100)
    assert ok, f"the directory did not reach DIR_I (state={int(dut.dir_state_o.value)})"
    ok = await _wait_msg(tx, MSG_PUTACK, timeout=100)
    assert ok, "the owner did not get a PUTACK"

    # the write must have reached the bank before the read is issued
    ok = await _wait_adapter_idle(dut, timeout=100)
    assert ok, "the R3 adapter never went idle"

    # a GETS of the same line must return the payload out of the bank
    await _send_flit(dut, _hdr(MSG_GETS, src=2, dst=0, vc=VC_REQ, addr=ADDR_B))
    ok = await _wait_msg(tx, MSG_DATA, count=2, timeout=100)
    assert ok, "the directory did not answer DATA to the second GETS"
    data = tx.of_type(MSG_DATA)
    assert len(data) == 2, f"expected two DATA messages, got {len(data)}"
    assert data[-1]["dst"] == 2, "DATA must go to the second requester"
    assert data[-1]["data"] == PAYLOAD, \
        f"the bank must return the PUTM payload: {data[-1]['data']:#x} != {PAYLOAD:#x}"
    dut._log.info("J4 PASS: GETS reads the PUTM payload back out of the bank")


@cocotb.test()
async def test_J5_consecutive_bank_requests(dut):
    """J5: two directory bank requests in consecutive cycles - neither is lost."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    tx = _TxLog(dut)
    tx.start()
    _new_adapter(dut)

    await _send_packet(dut, msg=MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                       addr=ADDR_C, data=PAYLOAD_C)
    await _send_truncated_putm(dut, ADDR_C)

    ok = await _wait_adapter_idle(dut, timeout=100)
    assert ok, "the R3 adapter never went idle"

    got = await _read_line(dut, tx, ADDR_C, src=2)
    assert got == 0, (
        f"the second bank write was LOST: the line still holds {got:#x} "
        f"instead of 0 (the R3 adapter dropped the request while its holding "
        f"register was occupied)")
    assert _adp_hit_ok(dut), (
        "the read-back must HIT in the bank: a zero payload of a miss would "
        "look like a successful write")
    assert _adp_overflow(dut) == 0, "the R3 adapter reported an overflow"
    dut._log.info("J5 PASS: both bank writes reached the bank")


@cocotb.test()
async def test_J6_burst_of_bank_writes(dut):
    """J6: a burst of six directory bank writes - none of them is lost."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    tx = _TxLog(dut)
    tx.start()
    _new_adapter(dut)

    n = 6
    lines = [0x0000_2040 + (i << 8) for i in range(n)]
    payloads = [(0xAAAA0000 + i) << 480 for i in range(n)]

    for a, p in zip(lines, payloads):
        await _send_packet(dut, msg=MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                           addr=a, data=p)
        ok = await _wait_adapter_idle(dut, timeout=100)
        assert ok, "the R3 adapter never went idle"

    got0 = await _read_line(dut, tx, lines[0], src=1)
    assert got0 == payloads[0], \
        f"the pre-fill did not reach the bank: {got0:#x} != {payloads[0]:#x}"

    for a in lines:
        await _send_truncated_putm(dut, a)
    ok = await _wait_adapter_idle(dut, timeout=200)
    assert ok, "the R3 adapter never went idle"

    for a in lines:
        got = await _read_line(dut, tx, a, src=1)
        assert got == 0, (
            f"the truncated write to {a:#x} was LOST: the line still holds "
            f"{got:#x} instead of 0 (the R3 adapter dropped the request)")
        assert _adp_hit_ok(dut), (
            f"the read-back of {a:#x} must HIT in the bank: a zero payload of "
            f"a miss would look like a successful write")
    assert _adp_overflow(dut) == 0, "the R3 adapter reported an overflow"
    dut._log.info("J6 PASS: the whole burst reached the bank")


@cocotb.test()
async def test_J7_overflow_is_reported(dut):
    """J7: a burst beyond the adapter's buffer is REPORTED, not dropped silently."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    tx = _TxLog(dut)
    tx.start()
    _new_adapter(dut)

    # One line, 32 truncated PUTMs: the directory issues one bank request per
    # cycle (the line is already tracked, so no slot allocation is needed).
    # Step 3.2 made a NEW line cost one extra cycle (the array slot load), so a
    # burst over 32 DIFFERENT lines no longer outruns the adapter's drain and
    # would no longer measure what J7 measures (the adapter's queue).
    n = 32
    for i in range(n):
        await _send_truncated_putm(dut, ADDR_B)

    ok = await _wait_adapter_idle(dut, timeout=400)
    assert ok, "the R3 adapter never went idle"
    assert _adp_overflow(dut) == 1, (
        "the burst overran the adapter's buffer: the overflow flag must be "
        "raised (the frozen R3 port has no backpressure)")

    addr = 0x0000_6000
    await _send_packet(dut, msg=MSG_PUTM, src=1, dst=0, vc=VC_REQ,
                       addr=addr, data=PAYLOAD_C)
    ok = await _wait_adapter_idle(dut, timeout=100)
    assert ok, "the R3 adapter never went idle"
    got = await _read_line(dut, tx, addr, src=1)
    assert got == PAYLOAD_C, \
        f"the adapter lost a write after the overflow: {got:#x} != {PAYLOAD_C:#x}"
    assert _adp_hit_ok(dut), "the line written after the overflow must HIT"
    dut._log.info("J7 PASS: the overflow is reported and the adapter recovers")
