"""
tb_l2_bank.py — Directed unit tests for rtl/l2/l2_bank.sv (8 sets x 4 ways).

Bank contract under test (the contract l2_ctrl is written against):
  * accept on req_valid && req_ready; req_ready does NOT depend on req_valid
  * the response for an accepted request is REGISTERED: it is presented in the
    cycle AFTER the accept edge (and held until the next accept)
  * one request in flight: req_ready is low while a response is outstanding
  * a write (req_we=1) installs the line; req_dirty is authoritative (N3a)
  * victim_* reports the evicted line (victim_valid=1) or "no eviction" (=0)

Tests: B1 cold miss, B2 fill->hit, B3 dirty fill, B4 PLRU eviction,
       B5 dirty write, B6 PLRU victim identity + victim_* outputs,
       B7 tag aliasing / set independence, B8 valid+dirty lifecycle.

Run:  make -C tb/directed
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge

# ── constants must match tile_pkg ─────────────────────────────────────────────
L2_SETS   = 8
L2_WAYS   = 4
LINE_BITS = 512
ADDR_W    = 32
HOME_LO   = 11   # 2x2 config: HOME_HI=12
HOME_HI   = 12
L1_SET_HI = 7
L1_SET_LO = 6
L2_SET_HI = 10
L2_SET_LO = 8
L2_TAG_W  = 21   # {addr[31:13], addr[7:6]}


def mk_addr(tag_upper, l1_set_bits, l2_set, offset=0, home=0):
    """Build a 32-bit address from field values (2x2 config).

    addr[31:13] = tag_upper | addr[12:11] = home | addr[10:8] = l2_set
    addr[7:6]   = l1_set_bits | addr[5:0]   = offset
    """
    return (((tag_upper & 0x7FFFF) << 13) | ((home & 0x3) << HOME_LO) |
            (l2_set << L2_SET_LO) | (l1_set_bits << L1_SET_LO) | offset)


def l2_tag(addr):
    """The L2 stored tag of an address: {addr[31:13], addr[7:6]} (non-contiguous)."""
    return (((addr >> 13) & 0x7FFFF) << 2) | ((addr >> L1_SET_LO) & 0x3)


# ── tree-PLRU reference model (bit2 = root, bit1 = {0,1} child, bit0 = {2,3}) ─
# root: 1 -> the LRU subtree is {2,3}; 0 -> the LRU subtree is {0,1}
# child: 1 -> the higher-numbered way is LRU; 0 -> the lower-numbered way is LRU
def plru_update(cur, way):
    root = (cur >> 2) & 1
    left = (cur >> 1) & 1
    right = cur & 1
    if way == 0:
        root, left = 1, 1
    elif way == 1:
        root, left = 1, 0
    elif way == 2:
        root, right = 0, 1
    else:
        root, right = 0, 0
    return (root << 2) | (left << 1) | right


def plru_victim(cur):
    if (cur >> 2) & 1:
        return 3 if (cur & 1) else 2
    return 1 if ((cur >> 1) & 1) else 0


def model_victims(nfills):
    """Victim way for each fill after the first L2_WAYS fills (install -> MRU)."""
    plru = 0
    used = []          # way indices currently occupied
    out = []
    for _ in range(nfills):
        if len(used) < L2_WAYS:
            w = next(x for x in range(L2_WAYS) if x not in used)
        else:
            w = plru_victim(plru)
            out.append(w)
        if w in used:
            used.remove(w)
        used.append(w)
        plru = plru_update(plru, w)
    return out


async def _reset(dut):
    dut.rst_n.value = 0
    dut.req_valid.value = 0
    dut.req_we.value = 0
    dut.req_dirty.value = 0
    dut.req_addr.value = 0
    dut.req_wdata.value = 0
    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def _xfer(dut, addr, we=0, dirty=0, wdata=0):
    """Drive one request to completion; return the registered response + victim."""
    dut.req_valid.value = 1
    dut.req_addr.value = addr
    dut.req_we.value = we
    dut.req_dirty.value = dirty
    dut.req_wdata.value = wdata
    ready = 0
    for _ in range(64):               # bounded handshake: fail instead of hanging
        await FallingEdge(dut.clk)
        ready = int(dut.req_ready.value)
        if ready:
            break
    assert ready, "bank never asserted req_ready (request not accepted)"
    await RisingEdge(dut.clk)         # the accept edge
    dut.req_valid.value = 0
    dut.req_we.value = 0
    dut.req_dirty.value = 0
    dut.req_wdata.value = 0
    await FallingEdge(dut.clk)         # the response cycle (registered response)
    return {
        "hit":     int(dut.resp_hit.value),
        "rdata":   int(dut.resp_rdata.value),
        "dirty":   int(dut.resp_dirty.value),
        "tag":     int(dut.resp_tag.value),
        "v_valid": int(dut.victim_valid.value),
        "v_data":  int(dut.victim_data.value),
        "v_dirty": int(dut.victim_dirty.value),
        "v_tag":   int(dut.victim_tag.value),
    }


@cocotb.test()
async def test_B1_clean_miss(dut):
    """B1: Fresh bank — a read to any address misses."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    addr = mk_addr(0x1, 0, 0)
    r = await _xfer(dut, addr)
    assert r["hit"] == 0, "Expected miss on cold bank, got hit"
    assert r["rdata"] == 0, "Miss must not return data"
    assert r["dirty"] == 0, "Miss must not report dirty"
    assert r["v_valid"] == 0, "A read must not report a victim"


@cocotb.test()
async def test_B2_fill_then_hit(dut):
    """B2: Fill a line, then read it back — must hit with correct data."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    addr = mk_addr(0x2, 1, 3)
    wdata = (0xDEADBEEF << 480) | 0x12345678
    await _xfer(dut, addr, we=1, dirty=0, wdata=wdata)
    r = await _xfer(dut, addr)
    assert r["hit"] == 1, "Expected hit after fill"
    assert r["rdata"] == wdata, f"Data mismatch: {r['rdata']:#x} != {wdata:#x}"
    assert r["dirty"] == 0, "Expected dirty=0 on clean fill"
    assert r["tag"] == l2_tag(addr), "resp_tag must be the requested L2 tag"


@cocotb.test()
async def test_B3_dirty_fill(dut):
    """B3: Dirty fill — dirty bit must be set on the installed line."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    addr = mk_addr(0x3, 2, 5)
    wdata = (0xCAFEBABE << 480) | 0xABCD
    await _xfer(dut, addr, we=1, dirty=1, wdata=wdata)
    r = await _xfer(dut, addr)
    assert r["hit"] == 1, "Expected hit"
    assert r["dirty"] == 1, "Expected dirty=1 on dirty fill"
    assert r["rdata"] == wdata, "Data mismatch"


@cocotb.test()
async def test_B4_plru_eviction(dut):
    """B4: Fill 4 lines into the same set — the 5th fill must evict one line."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    SET = 2
    addrs = [mk_addr(i + 1, 0, SET) for i in range(4)]
    datas = [(0xAA + i) << 480 for i in range(4)]

    for a, d in zip(addrs, datas):
        await _xfer(dut, a, we=1, wdata=d)

    # All 4 must hit
    for a, d in zip(addrs, datas):
        r = await _xfer(dut, a)
        assert r["hit"] == 1, f"Expected hit for addr {a:#x}"
        assert r["rdata"] == d, f"Data mismatch for addr {a:#x}"

    # 5th fill to same set — should evict the PLRU victim
    addr5 = mk_addr(0x10, 0, SET)
    data5 = 0x55 << 480
    r = await _xfer(dut, addr5, we=1, wdata=data5)
    assert r["v_valid"] == 1, "The 5th fill must evict a valid way"

    # 5th line must hit
    r = await _xfer(dut, addr5)
    assert r["hit"] == 1, "5th line must hit after fill"
    assert r["rdata"] == data5, "5th line data mismatch"

    # Exactly one of the original 4 is now a miss
    misses = 0
    for a in addrs:
        r = await _xfer(dut, a)
        if not r["hit"]:
            misses += 1
    assert misses == 1, f"Expected exactly 1 eviction, got {misses} misses"


@cocotb.test()
async def test_B5_dirty_write(dut):
    """B5: A dirty write updates an installed line and sets dirty (N3a)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    addr = mk_addr(0x21, 3, 1)
    clean = 0x1111 << 480
    dirty = 0x2222 << 480
    await _xfer(dut, addr, we=1, dirty=0, wdata=clean)
    r = await _xfer(dut, addr)
    assert r["hit"] == 1 and r["dirty"] == 0, "Clean fill must read back clean"

    # dirty write-back over the clean line
    r = await _xfer(dut, addr, we=1, dirty=1, wdata=dirty)
    assert r["v_valid"] == 0, "A write over an installed line evicts nothing"
    r = await _xfer(dut, addr)
    assert r["hit"] == 1, "Dirty write must keep the line valid"
    assert r["rdata"] == dirty, f"Dirty write data mismatch: {r['rdata']:#x}"
    assert r["dirty"] == 1, "Dirty write must set dirty=1"


@cocotb.test()
async def test_B6_plru_victim_identity(dut):
    """B6: PLRU victim identity + victim_* outputs (tree-PLRU sequence 0,2,1,3)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    SET = 4
    addrs = [mk_addr(0x30 + i, 0, SET) for i in range(6)]
    datas = [(0xB0 + i) << 480 for i in range(6)]

    for i in range(4):
        r = await _xfer(dut, addrs[i], we=1, wdata=datas[i])
        assert r["v_valid"] == 0, f"Fill {i} must not evict (invalid way used)"

    # 5th fill: the PLRU victim is way 0 (the first installed line)
    r = await _xfer(dut, addrs[4], we=1, wdata=datas[4])
    assert r["v_valid"] == 1, "The 5th fill must report a victim"
    assert r["v_data"] == datas[0], f"Victim data mismatch: {r['v_data']:#x}"
    assert r["v_tag"] == l2_tag(addrs[0]), "Victim tag mismatch"
    assert r["v_dirty"] == 0, "Victim dirty mismatch"

    # 6th fill: the tree-PLRU victim is way 2 (sequence 0, 2, 1, 3)
    r = await _xfer(dut, addrs[5], we=1, wdata=datas[5])
    assert r["v_valid"] == 1, "The 6th fill must report a victim"
    assert r["v_data"] == datas[2], f"Victim data mismatch: {r['v_data']:#x}"
    assert r["v_tag"] == l2_tag(addrs[2]), "Victim tag mismatch"

    # the reference model must agree on the victim sequence
    assert model_victims(6) == [0, 2], f"Model victim sequence: {model_victims(6)}"

    # evicted lines miss, the new lines hit
    for i, a in enumerate(addrs):
        r = await _xfer(dut, a)
        if i in (0, 2):
            assert r["hit"] == 0, f"addr {a:#x} was evicted, must miss"
        else:
            assert r["hit"] == 1, f"addr {a:#x} must still hit"


@cocotb.test()
async def test_B7_tag_aliasing_and_sets(dut):
    """B7: The L2 tag is {addr[31:13], addr[7:6]} — addr[7:6] aliases, home does not."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    SET = 6
    base = mk_addr(0x41, 0, SET)
    data = 0x7777 << 480
    await _xfer(dut, base, we=1, wdata=data)

    # same set, same tag_upper, different addr[7:6] -> different tag -> MISS
    alias = mk_addr(0x41, 1, SET)
    r = await _xfer(dut, alias)
    assert r["hit"] == 0, "addr[7:6] is part of the L2 tag: must miss"

    # same tag, different home (addr[12:11]) -> home is NOT part of the tag -> HIT
    other_home = mk_addr(0x41, 0, SET, home=1)
    r = await _xfer(dut, other_home)
    assert r["hit"] == 1, "addr[12:11] (home) is not part of the L2 tag: must hit"
    assert r["rdata"] == data, "Home-alias hit must return the stored data"

    # same tag in another set -> independent set -> MISS until filled there
    other_set = mk_addr(0x41, 0, (SET + 1) % L2_SETS)
    r = await _xfer(dut, other_set)
    assert r["hit"] == 0, "Sets are independent: must miss"


@cocotb.test()
async def test_B8_valid_dirty_lifecycle(dut):
    """B8: valid+dirty lifecycle — a read never clears dirty; an eviction reports it."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    SET = 7
    addr = mk_addr(0x51, 0, SET)
    data = 0x8888 << 480
    await _xfer(dut, addr, we=1, dirty=1, wdata=data)

    # a read reports dirty=1 and never clears it
    for _ in range(3):
        r = await _xfer(dut, addr)
        assert r["hit"] == 1, "The line must stay valid"
        assert r["dirty"] == 1, "A read must not clear the dirty bit"

    # fill the rest of the set; the dirty line is the PLRU victim and is reported
    for i in range(1, 4):
        await _xfer(dut, mk_addr(0x51 + i, 0, SET), we=1, wdata=(0x900 + i) << 480)
    r = await _xfer(dut, mk_addr(0x55, 0, SET), we=1, wdata=0x999 << 480)
    assert r["v_valid"] == 1, "The 5th fill must evict the dirty line"
    assert r["v_dirty"] == 1, "The evicted line must report dirty=1"
    assert r["v_data"] == data, "The evicted line must report its data"
    assert r["v_tag"] == l2_tag(addr), "The evicted line must report its tag"

    # the evicted line is no longer valid
    r = await _xfer(dut, addr)
    assert r["hit"] == 0, "The evicted line must miss (valid=0)"
