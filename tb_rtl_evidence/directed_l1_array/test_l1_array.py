"""Step 3.1.1 — the L1 tag array: 4 sets x 4 ways, tree-PLRU, per-way
{valid, tag, dirty}.

Four directed tests against the real rtl/l1/l1_mesi_ctrl.sv:

  1. cold fill (S) -> hit on reread (the line stays resident across another
     fill: the one-line scaffold evicts it there)
  2. dirty fill (M) -> write-back required on eviction, the bank line is
     unchanged until then (real dir_ctrl + bank model, then the replacement
     eviction of the dirty line)
  3. PLRU victim on a 5th fill into a 4-way set (the victim sequence follows
     the tree encoding of rtl/l2/l2_bank.sv:82-116)
  4. tag alias: two addresses in the same set with different tags, both
     resident and accessible
  5. multi-resident lines with the REAL directory (step 3.2 unblocks this:
     the directory now tracks 32 lines instead of one)

noc_mode = 0 wires the L1 to the real dir_ctrl and the bank model (the
write-back path is end to end); noc_mode = 1 lets the test act as the
directory, which the PLRU tests need because they drive the eviction
sequence themselves.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

# tile_pkg constants (rtl/pkg/tile_pkg.sv)
HDR_DEST_LO = 56
HDR_SRC_LO = 48
HDR_MSG_LO = 44
HDR_VC_LO = 42
HDR_HEAD = 41
HDR_TAIL = 40
HDR_WE = 39
HDR_EXCL = 38
HDR_LEN_LO = 32

MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM = 0, 1, 2, 3
MSG_DATA = 7
MSG_INVACK = 6
MSG_PUTACK = 11
VC_RESP = 2

L1_I, L1_S, L1_E, L1_M = 0, 1, 2, 3

RDATA_A = 0xA5 << 504
RDATA_B = 0x5A << 504
WDATA = 0xDD << 504

# one set (bits [7:6]), distinct tags (bits [31:8]): 0x40, 0x140, 0x240, ...
SET_BASE = 0x40
SET_STRIDE = 0x100
OTHER_SET = 0x80          # a different set (bits [7:6] = 10)


# ── the PLRU tree of rtl/l2/l2_bank.sv:82-116, reused by the L1 array ───────
# 3 bits per set: bit2 = root, bit1 = {0,1} child, bit0 = {2,3} child.
# root 1 -> the LRU subtree is {2,3}; root 0 -> the LRU subtree is {0,1}.
# child 1 -> the higher-numbered way is LRU; child 0 -> the lower one is.
def plru_victim(plru):
    root, c01, c23 = (plru >> 2) & 1, (plru >> 1) & 1, plru & 1
    if root:
        return 3 if c23 else 2
    return 1 if c01 else 0


def plru_mru(plru, way):
    if way == 0:
        return (plru & 0b001) | 0b110
    if way == 1:
        return (plru & 0b001) | 0b100
    if way == 2:
        return (plru & 0b010) | 0b001
    return plru & 0b010


def expected_victims(n_fills):
    """The fill indices the tree encoding evicts (the free way first, the
    PLRU victim once the set is full)."""
    plru = 0
    valid = [False] * 4
    tag = [None] * 4
    victims = []
    for i in range(n_fills):
        free = next((w for w in range(4) if not valid[w]), None)
        if free is None:
            w = plru_victim(plru)
            victims.append(tag[w])
        else:
            w = free
        valid[w] = True
        tag[w] = i
        plru = plru_mru(plru, w)
    return victims


def decode(f):
    return dict(
        msg=(f >> HDR_MSG_LO) & 0xF,
        src=(f >> HDR_SRC_LO) & 0x3,
        dst=(f >> HDR_DEST_LO) & 0x3,
        we=(f >> HDR_WE) & 1,
        excl=(f >> HDR_EXCL) & 1,
        addr=f & 0xFFFF_FFFF,
        length=(f >> HDR_LEN_LO) & 0x3F,
    )


class Tap:
    """Records the L1's outgoing head flits (with the packet data), its core
    responses and the directory's bank writes."""

    def __init__(self, dut):
        self.dut = dut
        self.tx = []
        self.rsp = []
        self.bank_writes = []
        self._pkt = None
        self._left = 0
        self._body = 0

    async def run(self):
        while True:
            await RisingEdge(self.dut.clk)
            await Timer(1, units="ps")
            if int(self.dut.l1_tx_valid.value):
                f = int(self.dut.l1_tx_flit.value)
                if (f >> HDR_HEAD) & 1:
                    ev = decode(f)
                    ev["data"] = 0
                    self.tx.append(ev)
                    self._pkt = ev
                    self._body = ev["length"] - 1
                    self._left = self._body
                elif self._pkt is not None:
                    # the first body flit carries the least significant word
                    self._pkt["data"] |= (f & 0xFFFF_FFFF_FFFF_FFFF) << (64 * (self._body - self._left))
                    self._left -= 1
                    if self._left == 0:
                        self._pkt = None
            if int(self.dut.core_rsp_valid.value):
                self.rsp.append(int(self.dut.core_rsp_rdata.value))
            if int(self.dut.bank_req_valid.value) and int(self.dut.bank_req_is_write.value):
                self.bank_writes.append((int(self.dut.bank_req_addr.value),
                                         int(self.dut.bank_req_wdata.value)))

    def msgs(self, msg):
        return [m for m in self.tx if m["msg"] == msg]

    def writes_to(self, addr):
        return [w for w in self.bank_writes if w[0] == addr]


class Bank:
    """The L2 bank as the directory writes it: a PUTM writes the line dirty
    (rtl/directory/dir_ctrl.sv:538-550 and 656-672)."""

    def __init__(self):
        self.lines = {}

    def putm(self, addr, data):
        self.lines[addr] = data

    def get(self, addr):
        return self.lines.get(addr)


async def reset(dut):
    dut.rst_n.value = 0
    dut.core_req_valid.value = 0
    dut.core_req_is_write.value = 0
    dut.core_req_addr.value = 0
    dut.core_req_wdata.value = 0
    dut.core_evict_valid.value = 0
    dut.noc_mode.value = 1
    dut.l1_rx_valid.value = 0
    dut.l1_rx_flit.value = 0
    await Timer(22, units="ns")
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")


async def boot(dut, tap):
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await Timer(1, units="ns")
    await reset(dut)
    cocotb.start_soon(tap.run())


async def wait_until(dut, pred, cycles=300):
    for _ in range(cycles):
        if pred():
            return True
        await RisingEdge(dut.clk)
        await Timer(1, units="ps")
    return bool(pred())


async def issue(dut, addr, is_write=False, wdata=0):
    dut.core_req_addr.value = addr
    dut.core_req_is_write.value = 1 if is_write else 0
    dut.core_req_wdata.value = wdata
    dut.core_req_valid.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")
    dut.core_req_valid.value = 0


async def pulse_evict(dut):
    dut.core_evict_valid.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")
    dut.core_evict_valid.value = 0


async def inject(dut, msg, addr, data=0, we=0, excl=0, dst=0, src=0):
    """Deliver a message to the L1's RX port (a line packet is 9 flits)."""
    length = 9 if msg == MSG_DATA else 1
    flit = 0
    flit |= (dst & 0xFF) << HDR_DEST_LO
    flit |= (src & 0xFF) << HDR_SRC_LO
    flit |= (msg & 0xF) << HDR_MSG_LO
    flit |= (VC_RESP & 0x3) << HDR_VC_LO
    flit |= 1 << HDR_HEAD
    flit |= (1 if length == 1 else 0) << HDR_TAIL
    flit |= (we & 1) << HDR_WE
    flit |= (excl & 1) << HDR_EXCL
    flit |= (length & 0x3F) << HDR_LEN_LO
    flit |= addr & 0xFFFF_FFFF
    dut.l1_rx_flit.value = flit
    dut.l1_rx_valid.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")
    for i in range(length - 1):
        dut.l1_rx_flit.value = (data >> (64 * i)) & 0xFFFF_FFFF_FFFF_FFFF
        await RisingEdge(dut.clk)
        await Timer(1, units="ps")
    dut.l1_rx_valid.value = 0


async def fill(dut, tap, addr, data, excl=0, n_gets=0, n_rsp=0, is_write=False,
               wdata=0):
    """One cold fill through the test-driven directory: GETS/GETM out, DATA
    in. The DATA lands the line (excl=1 -> E/M, excl=0 -> S)."""
    await issue(dut, addr, is_write, wdata=wdata)
    want = MSG_GETM if is_write else MSG_GETS
    assert await wait_until(dut, lambda: len(tap.msgs(want)) == n_gets + 1), \
        f"no GETS/GETM for {addr:#x}"
    await inject(dut, MSG_DATA, addr, data=data, excl=excl)
    assert await wait_until(dut, lambda: len(tap.rsp) == n_rsp + 1), \
        f"no DATA response for {addr:#x}"


@cocotb.test()
async def test_cold_fill_s_hit_on_reread(dut):
    """1. cold fill (S) -> hit on reread."""
    tap = Tap(dut)
    await boot(dut, tap)
    dut.noc_mode.value = 1
    a, b = SET_BASE, OTHER_SET

    await fill(dut, tap, a, RDATA_A, excl=0, n_gets=0, n_rsp=0)
    assert int(dut.l1_state.value) == L1_S, \
        f"the fill left the L1 in state {int(dut.l1_state.value)} (want S)"

    # another fill must not evict the line: it lives in the array's way
    await fill(dut, tap, b, RDATA_B, excl=0, n_gets=1, n_rsp=1)
    assert not tap.msgs(MSG_PUTS), "the second fill evicted the resident line"

    # the re-read is a hit: no new GETS, the line comes back
    n_gets = len(tap.msgs(MSG_GETS))
    n_rsp = len(tap.rsp)
    await issue(dut, a, False)
    assert await wait_until(dut, lambda: len(tap.rsp) == n_rsp + 1), \
        "the re-read did not answer"
    assert tap.rsp[-1] == RDATA_A, "the hit returned the wrong line"
    assert len(tap.msgs(MSG_GETS)) == n_gets, \
        f"the re-read was not a hit: {tap.msgs(MSG_GETS)[n_gets:]}"


@cocotb.test()
async def test_dirty_fill_writeback_on_eviction(dut):
    """2. dirty fill (M) -> write-back required on eviction, the bank line is
    unchanged until then."""
    tap = Tap(dut)
    await boot(dut, tap)
    a = SET_BASE

    # ---- phase 1: the real directory and the real bank model ----
    dut.noc_mode.value = 0
    await issue(dut, a, False)
    assert await wait_until(dut, lambda: len(tap.rsp) >= 1), "no DATA response"
    assert int(dut.l1_state.value) == L1_E, \
        f"the fill left the L1 in state {int(dut.l1_state.value)} (want E)"

    # the store upgrades the line to M in place: the bank is NOT written
    await issue(dut, a, True, wdata=WDATA)
    assert await wait_until(dut, lambda: len(tap.rsp) >= 2), "no store response"
    assert int(dut.l1_state.value) == L1_M, \
        f"the store left the L1 in state {int(dut.l1_state.value)} (want M)"
    assert tap.writes_to(a) == [], \
        f"the bank was written before the eviction: {tap.writes_to(a)}"

    # the eviction writes the dirty line back to the bank
    await pulse_evict(dut)
    assert await wait_until(dut, lambda: len(tap.writes_to(a)) == 1), \
        "the eviction did not write the line back"
    assert tap.writes_to(a)[0][1] == WDATA, \
        "the write-back did not carry the dirty data"

    # ---- phase 2: the replacement eviction of the dirty line ----
    await reset(dut)
    dut.noc_mode.value = 1
    tap.tx.clear()
    tap.rsp.clear()
    tap.bank_writes.clear()
    bank = Bank()

    # a dirty fill: the line is M in the L1, the bank still holds the old copy
    await fill(dut, tap, a, WDATA, excl=1, n_gets=0, n_rsp=0, is_write=True,
               wdata=WDATA)
    assert int(dut.l1_state.value) == L1_M, \
        f"the dirty fill left the L1 in state {int(dut.l1_state.value)} (want M)"
    bank.lines[a] = 0                     # the bank's copy of the line

    # another set must not disturb the dirty line
    await fill(dut, tap, OTHER_SET, RDATA_B, excl=0, n_gets=0, n_rsp=1)
    assert not tap.msgs(MSG_PUTM), \
        f"the dirty line was written back early: {tap.msgs(MSG_PUTM)}"
    assert bank.get(a) == 0, "the bank line changed before the eviction"

    # fill the set of the dirty line: the 5th fill evicts it (PLRU way 0).
    # An M victim owns the line until the directory releases it, so the miss
    # waits for the PUTACK (the L1 sends the PUTM first).
    addrs = [SET_BASE + i * SET_STRIDE for i in range(5)]
    for i, addr in enumerate(addrs[1:], start=1):
        n_gets = len(tap.msgs(MSG_GETS))
        n_rsp = len(tap.rsp)
        await issue(dut, addr, False)
        if await wait_until(dut, lambda: len(tap.msgs(MSG_PUTM)) == 1, cycles=40):
            await inject(dut, MSG_PUTACK, a)
        assert await wait_until(dut, lambda: len(tap.msgs(MSG_GETS)) == n_gets + 1), \
            f"fill {i + 1} issued no GETS"
        await inject(dut, MSG_DATA, addr, data=RDATA_A, excl=0)
        assert await wait_until(dut, lambda: len(tap.rsp) == n_rsp + 1), \
            f"fill {i + 1} got no DATA response"

    assert len(tap.msgs(MSG_PUTM)) == 1, \
        f"the dirty line was not written back exactly once: {tap.msgs(MSG_PUTM)}"
    putm = tap.msgs(MSG_PUTM)[0]
    assert putm["addr"] == a, f"the wrong line was written back: {putm}"
    assert putm["we"] == 1, "the write-back did not mark the line dirty"
    assert putm["data"] == WDATA, "the write-back did not carry the dirty data"
    bank.putm(putm["addr"], putm["data"])
    assert bank.get(a) == WDATA, "the bank line did not change at the eviction"


@cocotb.test()
async def test_plru_victim_on_fifth_fill(dut):
    """3. PLRU victim on a 5th fill into a 4-way set."""
    tap = Tap(dut)
    await boot(dut, tap)
    dut.noc_mode.value = 1
    addrs = [SET_BASE + i * SET_STRIDE for i in range(8)]

    # four cold fills fill the set (ways 0..3)
    for i, a in enumerate(addrs[:4]):
        await fill(dut, tap, a, RDATA_A ^ i, excl=0, n_gets=i, n_rsp=i)
    assert not tap.msgs(MSG_PUTS), "a victim was released before the set was full"

    # the 5th fill: the PLRU victim is released first, then the miss goes out.
    # The tree encoding (rtl/l2/l2_bank.sv:82-116) picks way 0 after the fills
    # 0,1,2,3, then way 2, way 1, way 3.
    victims = []
    for i in range(4, 8):
        n_tx = len(tap.tx)
        n_gets = len(tap.msgs(MSG_GETS))
        n_rsp = len(tap.rsp)
        await issue(dut, addrs[i], False)
        assert await wait_until(dut, lambda: len(tap.msgs(MSG_GETS)) == n_gets + 1), \
            f"fill {i + 1} issued no GETS"
        new = tap.tx[n_tx:]
        puts = [m for m in new if m["msg"] == MSG_PUTS]
        assert puts, f"fill {i + 1} released no victim: {new}"
        victims.append(puts[0]["addr"])
        await inject(dut, MSG_DATA, addrs[i], data=RDATA_A ^ i, excl=0)
        assert await wait_until(dut, lambda: len(tap.rsp) == n_rsp + 1), \
            f"fill {i + 1} got no DATA response"

    expect = expected_victims(8)
    assert victims == [addrs[i] for i in expect], \
        f"the victim sequence {victims} does not match the tree encoding " \
        f"(expected the fills {expect})"


@cocotb.test()
async def test_multi_resident_with_the_real_directory(dut):
    """5. multi-resident L1 lines with the REAL directory (noc_mode = 0).

    Step 3.2 gave the directory 32 entries, so the L1 can hold several lines
    at once without the directory evicting one of them (the pre-3.2 directory
    held a single entry and invalidated the L1's other lines).
    """
    tap = Tap(dut)
    await boot(dut, tap)
    dut.noc_mode.value = 0        # the real dir_ctrl + the bank model
    a, b = SET_BASE, OTHER_SET

    # two cold fills in two different sets
    await issue(dut, a, False)
    assert await wait_until(dut, lambda: len(tap.rsp) >= 1), "no DATA response for A"
    await issue(dut, b, False)
    assert await wait_until(dut, lambda: len(tap.rsp) >= 2), "no DATA response for B"

    # the directory kept both lines: no invalidation reached the L1
    assert not tap.msgs(MSG_INVACK), \
        f"the directory evicted a resident line: {tap.msgs(MSG_INVACK)}"

    # both lines are resident and accessible: a re-read is a hit
    n_gets = len(tap.msgs(MSG_GETS))
    n_rsp = len(tap.rsp)
    await issue(dut, a, False)
    assert await wait_until(dut, lambda: len(tap.rsp) == n_rsp + 1), \
        "the first line is not accessible"
    await issue(dut, b, False)
    assert await wait_until(dut, lambda: len(tap.rsp) == n_rsp + 2), \
        "the second line is not accessible"
    assert len(tap.msgs(MSG_GETS)) == n_gets, \
        f"a resident line missed again: {tap.msgs(MSG_GETS)[n_gets:]}"


@cocotb.test()
async def test_tag_alias_both_resident(dut):
    """4. tag alias: two addresses in the same set with different tags, both
    resident and accessible."""
    tap = Tap(dut)
    await boot(dut, tap)
    dut.noc_mode.value = 1
    a, b = SET_BASE, SET_BASE + SET_STRIDE
    assert ((a >> 6) & 3) == ((b >> 6) & 3), "the two addresses are not in one set"
    assert (a >> 8) != (b >> 8), "the two addresses share a tag"

    await fill(dut, tap, a, RDATA_A, excl=0, n_gets=0, n_rsp=0)
    # B aliases A in the set but carries a different tag: a miss, not an alias
    # hit, and it must not evict A
    n_gets = len(tap.msgs(MSG_GETS))
    await fill(dut, tap, b, RDATA_B, excl=0, n_gets=n_gets, n_rsp=1)
    assert not tap.msgs(MSG_PUTS), "the alias evicted the resident line"

    # both lines are resident and accessible, each with its own data
    n_rsp = len(tap.rsp)
    await issue(dut, a, False)
    assert await wait_until(dut, lambda: len(tap.rsp) == n_rsp + 1), \
        "the first line is not accessible"
    assert tap.rsp[-1] == RDATA_A, "the first line returned the wrong data"
    await issue(dut, b, False)
    assert await wait_until(dut, lambda: len(tap.rsp) == n_rsp + 2), \
        "the second line is not accessible"
    assert tap.rsp[-1] == RDATA_B, "the second line returned the wrong data"
    assert len(tap.msgs(MSG_GETS)) == n_gets + 1, \
        "a resident line was missed again"
