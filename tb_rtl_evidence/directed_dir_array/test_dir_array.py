"""
Directed cocotb tests for STEP 3.2 (the 32-entry directory array in dir_ctrl).

T1 packed_round_trip   3 readers on one line -> the packed 32-bit word
                       (WP §3.2: Valid | Sharers | Owner | State)
T2 thirty_two_entries  32 lines -> 32 independent valid entries with their tags
T3 lru_eviction        the 33rd fill evicts the LRU entry (not the MRU one)
T4 state_walk          I -> E -> S -> M -> I on ONE entry

The test acts as the L1s: it injects the requests and answers what the
directory sends back (DATA -> UNBLOCK, FWD_GETS/FWD_GETM -> DATAFWD,
INV -> INVACK). The array itself is read through the white-box probe
(dir_probe_idx / dir_probe_word / dir_probe_tag).

Run:  cd tb_rtl_evidence/directed_dir_array && make
Red-first baseline (a dir_ctrl WITHOUT the probe ports): make PROBE=0
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

# ---- tile_pkg encodings (must stay in sync with tile_pkg.sv, N=2) ----------
DIR_I, DIR_S, DIR_E, DIR_M = 0, 1, 2, 3

FLIT_W    = 64
ADDR_W    = 32
LINE_BITS = 512

TILE_COUNT = 4          # N=2 -> 2x2 tiles
TILE_ID_W  = 2
OWNER_LO   = 3                      # Owner  [4:3]
SHARER_LO  = 3 + TILE_ID_W          # Sharers[8:5]
VALID_BIT  = 3 + TILE_ID_W + TILE_COUNT   # Valid [9]

MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM = 0x0, 0x1, 0x2, 0x3
MSG_UNBLOCK, MSG_INV, MSG_INVACK = 0x4, 0x5, 0x6
MSG_DATA, MSG_FWD_GETS, MSG_FWD_GETM, MSG_DATAFWD, MSG_PUTACK = 0x7, 0x8, 0x9, 0xA, 0xB

VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3

HDR_DEST_LO, HDR_SRC_LO, HDR_MSG_LO, HDR_VC_LO = 56, 48, 44, 42
HDR_HEAD, HDR_TAIL, HDR_WE, HDR_EXCL, HDR_LEN_LO, HDR_ADDR_LO = 41, 40, 39, 38, 32, 0

FWD_DATA = 0x0123_4567_89AB_CDEF


def _hdr(msg, src=0, dst=0, vc=VC_REQ, addr=0, we=0, excl=0, length=1):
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


class _Lock:
    """A minimal cocotb mutex: only one writer drives the NoC input port."""

    def __init__(self):
        self.busy = False

    async def acquire(self, dut):
        while self.busy:
            await RisingEdge(dut.clk)
        self.busy = True

    def release(self):
        self.busy = False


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


async def _send_packet(dut, msg, src, addr, data, we=0, dst=0, vc=VC_REQ):
    hdr = _hdr(msg, src=src, dst=dst, vc=vc, addr=addr, we=we, length=9)
    dut.noc_valid.value = 1
    dut.noc_flit.value = hdr
    await RisingEdge(dut.clk)
    for bf in _body_flits(data):
        dut.noc_flit.value = bf
        await RisingEdge(dut.clk)
    dut.noc_valid.value = 0
    dut.noc_flit.value = 0


async def _responder(dut, lock):
    """Answer what the directory sends: DATA->UNBLOCK, FWD->DATAFWD, INV->INVACK.

    A header is detected by its HDR_HEAD bit (not by a rising edge of
    noc_rsp_valid): the directory may send two 1-flit messages in consecutive
    cycles (e.g. two INVs of a GETM sweep) and every header must be answered.
    """
    while True:
        await RisingEdge(dut.clk)
        if not int(dut.noc_rsp_valid.value):
            continue
        f = int(dut.noc_rsp_flit.value)
        if not (f >> HDR_HEAD) & 1:
            continue                       # a body flit of a multi-flit packet
        msg = (f >> HDR_MSG_LO) & 0xF
        dst = (f >> HDR_DEST_LO) & 0xFF
        addr = f & 0xFFFF_FFFF
        await lock.acquire(dut)
        try:
            if msg == MSG_FWD_GETS or msg == MSG_FWD_GETM:
                # the owner forwards the line: a 9-flit DATAFWD
                await _send_packet(dut, MSG_DATAFWD, src=dst, addr=addr,
                                   data=FWD_DATA, we=0, dst=0, vc=VC_RESP)
            elif msg == MSG_INV:
                # the sharer acknowledges the invalidation
                await _send_flit(dut, _hdr(MSG_INVACK, src=dst, dst=0,
                                           vc=VC_RESP, addr=addr))
            elif msg == MSG_DATA:
                # the requester accepts the data
                await _send_flit(dut, _hdr(MSG_UNBLOCK, src=dst, dst=0,
                                           vc=VC_RESP, addr=addr))
        finally:
            lock.release()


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


async def _find_tag(dut, addr):
    for i, (_w, t) in enumerate(await _scan(dut)):
        if t == addr:
            return i
    return None


def _field(word, lo, width):
    return (word >> lo) & ((1 << width) - 1)


async def _gets(dut, lock, addr, src):
    """A GETS that the responder completes (DATA -> UNBLOCK)."""
    await lock.acquire(dut)
    try:
        await _send_flit(dut, _hdr(MSG_GETS, src=src, dst=0, vc=VC_REQ, addr=addr))
    finally:
        lock.release()


async def _getm(dut, lock, addr, src):
    """A GETM that the responder completes (DATA -> UNBLOCK)."""
    await lock.acquire(dut)
    try:
        await _send_flit(dut, _hdr(MSG_GETM, src=src, dst=0, vc=VC_REQ, addr=addr))
    finally:
        lock.release()


async def _wait_state(dut, target, timeout=400):
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        if int(dut.dir_state_o.value) == target:
            return True
    return False


async def _wait_tag(dut, addr, timeout=400):
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        idx = await _find_tag(dut, addr)
        if idx is not None:
            return idx
    return None


@cocotb.test()
async def test_T1_packed_round_trip(dut):
    """T1: three readers on one line -> the packed word (V | Sharers | Owner | State)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    lock = _Lock()
    cocotb.start_soon(_responder(dut, lock))

    addr = 0x0000_0040
    for src in (0, 1, 3):
        await _gets(dut, lock, addr, src)
        # let the transaction settle before the next reader
        for _ in range(12):
            await RisingEdge(dut.clk)

    idx = await _wait_tag(dut, addr)
    assert idx is not None, f"T1: no directory entry holds line {addr:#x}"
    word, tag = await _probe(dut, idx)
    assert tag == addr, f"T1: the entry tag {tag:#x} != {addr:#x}"

    expect_sharers = (1 << 0) | (1 << 1) | (1 << 3)
    expect = ((1 << VALID_BIT) | (expect_sharers << SHARER_LO) |
              (0 << OWNER_LO) | DIR_S)
    assert word == expect, (
        f"T1: the packed word {word:#010x} != {expect:#010x} "
        f"(valid={_field(word, VALID_BIT, 1)} sharers={_field(word, SHARER_LO, TILE_COUNT):b} "
        f"owner={_field(word, OWNER_LO, TILE_ID_W)} state={_field(word, 0, 3)})")
    assert _field(word, VALID_BIT, 1) == 1, "T1: the Valid bit must be 1"
    assert _field(word, SHARER_LO, TILE_COUNT) == expect_sharers, "T1: the sharers mismatch"
    assert _field(word, OWNER_LO, TILE_ID_W) == 0, "T1: the owner must be 0 in DIR_S"
    assert _field(word, 0, 3) == DIR_S, "T1: the state must be DIR_S"
    dut._log.info(f"T1 PASS: packed word {word:#010x} in entry {idx}")


@cocotb.test()
async def test_T2_thirty_two_entries(dut):
    """T2: 32 different lines -> 32 independent valid entries."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    lock = _Lock()
    cocotb.start_soon(_responder(dut, lock))

    addrs = [0x40 + i * 0x40 for i in range(32)]
    for a in addrs:
        await _gets(dut, lock, a, 1)
        for _ in range(8):
            await RisingEdge(dut.clk)

    for _ in range(50):
        await RisingEdge(dut.clk)

    entries = await _scan(dut)
    valid = [(i, w, t) for i, (w, t) in enumerate(entries) if _field(w, VALID_BIT, 1)]
    assert len(valid) == 32, f"T2: {len(valid)} valid entries, expected 32"
    for i, w, t in valid:
        assert t in addrs, f"T2: entry {i} holds the unexpected tag {t:#x}"
        assert _field(w, SHARER_LO, TILE_COUNT) == (1 << 1), \
            f"T2: entry {i} has the sharers {_field(w, SHARER_LO, TILE_COUNT):b}"
        assert _field(w, 0, 3) == DIR_E, f"T2: entry {i} is not in DIR_E"
    # the allocation order: the k-th filled line lands in the k-th free slot
    order_ok = all(entries[i][1] == addrs[i] for i in range(32))
    assert order_ok, ("T2: the allocation order differs from the fill order: " +
                      str([(i, hex(t)) for i, (_w, t) in enumerate(entries)]))
    dut._log.info("T2 PASS: 32 independent entries with their tags")


@cocotb.test()
async def test_T3_lru_eviction(dut):
    """T3: the 33rd fill evicts the LRU entry (the oldest untouched one)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    lock = _Lock()
    cocotb.start_soon(_responder(dut, lock))

    addrs = [0x40 + i * 0x40 for i in range(32)]
    for a in addrs:
        await _gets(dut, lock, a, 1)
        for _ in range(8):
            await RisingEdge(dut.clk)
    for _ in range(50):
        await RisingEdge(dut.clk)

    entries = await _scan(dut)
    assert all(_field(w, VALID_BIT, 1) for (w, _t) in entries), \
        "T3: the 32 entries must all be valid before the eviction"
    assert entries[0][1] == addrs[0], f"T3: entry 0 holds {entries[0][1]:#x}"
    assert entries[1][1] == addrs[1], f"T3: entry 1 holds {entries[1][1]:#x}"

    # a read of the line in entry 0 makes it the most recently used
    # (from another tile: the owner never misses in its own L1)
    await _gets(dut, lock, addrs[0], 2)
    for _ in range(40):
        await RisingEdge(dut.clk)

    # the 33rd line must evict the LRU entry (entry 1), not entry 0
    new_addr = 0x40 + 32 * 0x40
    await _gets(dut, lock, new_addr, 1)
    for _ in range(60):
        await RisingEdge(dut.clk)

    entries = await _scan(dut)
    assert entries[0][1] == addrs[0], \
        f"T3: entry 0 (the MRU) was evicted: it holds {entries[0][1]:#x}"
    assert entries[1][1] == new_addr, \
        f"T3: entry 1 (the LRU) was not the victim: it holds {entries[1][1]:#x}"
    assert entries[2][1] == addrs[2], f"T3: entry 2 was disturbed: {entries[2][1]:#x}"
    dut._log.info("T3 PASS: the LRU entry was evicted, the MRU entry survived")


@cocotb.test()
async def test_T4_state_walk(dut):
    """T4: I -> E -> S -> M -> I on ONE entry (the reachable order)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    lock = _Lock()
    cocotb.start_soon(_responder(dut, lock))

    addr = 0x0000_0080

    # I: the line is not tracked yet
    assert await _find_tag(dut, addr) is None, "T4: the line must not be tracked yet"

    # E: the first reader of an untracked line gets it exclusively
    await _gets(dut, lock, addr, 0)
    idx = await _wait_tag(dut, addr)
    assert idx is not None, "T4: the fill did not allocate an entry"
    assert await _wait_state(dut, DIR_E), "T4: the first GETS did not reach DIR_E"
    word, _tag = await _probe(dut, idx)
    assert _field(word, 0, 3) == DIR_E, f"T4: the state after the first GETS is {_field(word, 0, 3)}"
    assert _field(word, VALID_BIT, 1) == 1, "T4: the entry must be valid"

    # S: a second reader downgrades the owner to shared
    await _gets(dut, lock, addr, 1)
    assert await _wait_state(dut, DIR_S), "T4: the second GETS did not reach DIR_S"
    word, _tag = await _probe(dut, idx)
    assert _field(word, 0, 3) == DIR_S, f"T4: the state after the second GETS is {_field(word, 0, 3)}"
    assert _field(word, SHARER_LO, TILE_COUNT) == 0b0011, \
        f"T4: the sharers after the second GETS are {_field(word, SHARER_LO, TILE_COUNT):b}"

    # M: a third tile takes the line exclusively (the sharers are invalidated)
    await _getm(dut, lock, addr, 2)
    assert await _wait_state(dut, DIR_M), "T4: the GETM did not reach DIR_M"
    word, _tag = await _probe(dut, idx)
    assert _field(word, 0, 3) == DIR_M, f"T4: the state after the GETM is {_field(word, 0, 3)}"
    assert _field(word, OWNER_LO, TILE_ID_W) == 2, \
        f"T4: the owner after the GETM is {_field(word, OWNER_LO, TILE_ID_W)}"
    assert _field(word, SHARER_LO, TILE_COUNT) == (1 << 2), \
        f"T4: the sharers after the GETM are {_field(word, SHARER_LO, TILE_COUNT):b}"

    # I: the owner releases with a PUTM (B10: Valid stays 1)
    await lock.acquire(dut)
    try:
        await _send_packet(dut, MSG_PUTM, src=2, addr=addr, data=FWD_DATA, we=1, dst=0)
    finally:
        lock.release()
    assert await _wait_state(dut, DIR_I), "T4: the PUTM did not reach DIR_I"
    word, _tag = await _probe(dut, idx)
    assert _field(word, 0, 3) == DIR_I, f"T4: the state after the PUTM is {_field(word, 0, 3)}"
    assert _field(word, VALID_BIT, 1) == 1, "T4: B10 - the Valid bit must stay 1"
    dut._log.info("T4 PASS: the I -> E -> S -> M -> I walk")
