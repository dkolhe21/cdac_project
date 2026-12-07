"""Phase F2 — the 4x4 mesh: sixteen tiles, the tie-off table, the six-hop
route, the cross-mesh coherence and the DMA over the 4x4.

Five directed tests against rtl/mesh/mesh_top.sv (WP §3.6, §3.11):

  1. T1_tile_ids: every tile's TILE_ID is N·X + Y. The TILE_ID is the flit's
     SRC field, so the check is the home directory's OWNER field after a
     remote GETS: the owner is the requester's TILE_ID. All fifteen CPU tiles
     are checked (the DMA tile's own id is checked in T3).
  2. T2_corner_tieoffs: the tied-off ports of every tile carry no flit and
     their router credits stay at 4, while the corners' ACTIVE ports carry
     the traffic (the request leaves a corner on one port and the reply comes
     back on the other).
  3. T3_six_hops: the DMA tile (the last slot, 15) and tile 0 are six hops
     apart (3 west + 3 south): the DMA's request crosses six links and the
     reply crosses six links. The hop set is named exactly.
  4. T4_cross_mesh_coherence: four NON-ADJACENT tiles (T0, T5, T10, T15) take
     part in one line's coherence: the DMA's read is a GETS (WP §3.11), so the
     two sharers keep their copies and the DMA's copy joins them (tracked by
     the DMA's sharer bit); the writer on the far corner then invalidates
     EVERY sharer over the mesh - including the DMA tile six hops away - and
     takes the line Modified.
  5. T5_dma_write: a DMA_WRITE over the 4x4: the DMA's inline data reaches the
     home tile's bank and a CPU read on another tile returns it.

THE PATH PROOF: the router's credit-return pulse (`in_credit_ret`) fires on
the cycle after it CAPTURES a flit from an input port. The mesh exposes it per
(tile, port, VC), so the test can name every hop of the route and check that
exactly the expected hops happened. A hop is therefore named by its RECEIVER.

Sampling convention: the registered outputs are sampled after the rising edge
(the core response, the credit-return pulses) with a 1 ps settle.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer

MASK64 = (1 << 64) - 1
LINE_BITS = 512

# ---- tile_pkg constants (rtl/pkg/tile_pkg.sv) --------------------------------
L1_I, L1_S, L1_E, L1_M = 0, 1, 2, 3
DIR_I, DIR_S, DIR_E, DIR_M = 0, 1, 2, 3
VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3

# ---- the mesh (WP §3.6: TILE_ID = N·X + Y) -----------------------------------
N = 4
TILE_COUNT = N * N
# The DMA occupies the LAST mesh slot (WP §3.11: "the DMA tile is the 16th
# tile of a 4x4 mesh", 15 CPU tiles + 1 DMA tile).
DMA_TILE = TILE_COUNT - 1
CPU_TILES = list(range(DMA_TILE))

# the MESH port order inside a tile: 0 = N, 1 = S, 2 = E, 3 = W (WP §3.6).
# The mesh's credit-return pulses are indexed by THIS order; the router's port
# ids are LOCAL, N, S, E, W.
M_N, M_S, M_E, M_W = 0, 1, 2, 3
PORT_LOCAL, PORT_N, PORT_S, PORT_E, PORT_W = 0, 1, 2, 3, 4

# the four corners of the 4x4 (WP §3.6 extended to 4x4)
CORNERS = (0, 3, 12, 15)


def xy(tile):
    """The tile's coordinates: X = tile // N (west->east), Y = tile % N."""
    return tile // N, tile % N


def active_ports(tile):
    """The ports the tile has a neighbour on (WP §3.6 extended to 4x4)."""
    x, y = xy(tile)
    ports = set()
    if y + 1 < N:
        ports.add(M_N)
    if y - 1 >= 0:
        ports.add(M_S)
    if x + 1 < N:
        ports.add(M_E)
    if x - 1 >= 0:
        ports.add(M_W)
    return ports


def peer_of(tile, port):
    """The neighbour of the tile on the mesh port (-1 = tied off)."""
    x, y = xy(tile)
    if port == M_N and y + 1 < N:
        return N * x + y + 1
    if port == M_S and y > 0:
        return N * x + y - 1
    if port == M_E and x + 1 < N:
        return N * (x + 1) + y
    if port == M_W and x > 0:
        return N * (x - 1) + y
    return -1


def line(home, idx=0):
    """A line address homed at `home` (the home field is addr[14:11])."""
    return ((home & 0xF) << 11) | ((idx & 0x1F) << 6)


def pattern(seed):
    """A distinct 512-bit pattern per line."""
    return sum(((0x0123456789ABCDEF * (seed + i + 1) + 0x1234 * seed) & MASK64)
               << (64 * i) for i in range(8))


# the DMA's register map (rtl/dma/dma_tile.sv)
DMA_CH0_SRC = 0x00
DMA_CH0_DST = 0x04
DMA_CH0_LEN = 0x08
DMA_CH0_CTRL = 0x0C
DMA_CH0_STATUS = 0x10
DMA_CH0_COUNT = 0x14


# ---- the packed-array helpers ------------------------------------------------
def put(cur, tile, width, value):
    """Write `value` (width bits) into slot `tile` of a packed array."""
    mask = (1 << width) - 1
    return (cur & ~(mask << (tile * width))) | ((value & mask) << (tile * width))


def get(cur, off, width):
    """Read `width` bits at the bit offset `off` of a packed array."""
    return (cur >> off) & ((1 << width) - 1)


class Mesh:
    """The packed-array port interface of rtl/mesh/mesh_top.sv."""

    def __init__(self, dut):
        self.dut = dut
        self.captures = set()      # the (tile, port, vc) credit-return pulses
        self.dma_sharer = False    # the DMA's sharer bit was set at some point
        self.dma_owner = False     # a directory named the DMA tile as the owner

    # ---- driving ----
    def drive(self, req_valid=0, req_write=0, req_addr=None, req_wdata=None,
              evict=0, mem_we=0, mem_addr=None, mem_wdata=None):
        d = self.dut
        d.core_req_valid.value = req_valid
        d.core_req_is_write.value = req_write
        d.core_req_addr.value = req_addr if req_addr is not None else 0
        d.core_req_wdata.value = req_wdata if req_wdata is not None else 0
        d.core_evict_valid.value = evict
        d.tb_mem_we.value = mem_we
        d.tb_mem_addr.value = mem_addr if mem_addr is not None else 0
        d.tb_mem_wdata.value = mem_wdata if mem_wdata is not None else 0

    # ---- observing ----
    def mesi(self, tile):
        return get(int(self.dut.mesi_state.value), tile * 4, 4)

    def dir_state(self, tile):
        return get(int(self.dut.dir_state.value), tile * 3, 3)

    def dir_owner(self, tile):
        return get(int(self.dut.dir_owner.value), tile * 4, 4)

    def dir_sharers(self, tile):
        return get(int(self.dut.dir_sharers.value), tile * TILE_COUNT, TILE_COUNT)

    def dir_valid(self, tile):
        return (int(self.dut.dir_valid.value) >> tile) & 1

    def nic_credit(self, tile, vc):
        # nic_credit is [TILE_COUNT][NUM_VCS][CREDIT_W]
        return get(int(self.dut.nic_credit.value), tile * 16 + vc * 4, 4)

    def router_credit(self, tile, port, vc):
        # router_credit is [TILE_COUNT][NUM_PORTS][NUM_VCS][CREDIT_W]
        return get(int(self.dut.router_credit.value), tile * 80 + port * 16 + vc * 4, 4)

    def flags(self):
        d = self.dut
        return {
            "ovf_l1": int(d.ovf_l1.value),
            "ovf_dir": int(d.ovf_dir.value),
            "ovf_nic": int(d.ovf_nic.value),
            "len_mismatch": int(d.len_mismatch.value),
            "rx_oflow": int(d.rx_oflow.value),
            "nic_len_mismatch": int(d.nic_len_mismatch.value),
            "nic_vc_mismatch": int(d.nic_vc_mismatch.value),
        }

    def hops(self, vc):
        """The (tile, mesh port) pairs that captured a flit of this VC."""
        return {(tile, port) for (tile, port, v) in self.captures if v == vc}

    def peek(self, tile, addr):
        """One line of a tile's memory (the testbench's backdoor)."""
        d = self.dut
        d.tb_peek_tile.value = 1 << tile
        d.tb_peek_addr.value = addr
        return int(d.tb_peek_data.value)


# the bits of the DMA's sharer bit in every tile's directory entry
DMA_SHARER_BITS = sum(1 << (t * TILE_COUNT + DMA_TILE) for t in range(TILE_COUNT))


async def boot(dut, m):
    """Reset the mesh and start the clock."""
    dut.rst_n.value = 0
    m.drive()
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await Timer(1, units="ns")
    await Timer(22, units="ns")
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")


async def monitor(dut, m):
    """Record the credit-return pulses and the DMA's sharer bit."""
    while True:
        await FallingEdge(dut.clk)
        raw = int(dut.mesh_in_credit_ret.value)
        for tile in range(TILE_COUNT):
            for port in range(4):
                for vc in range(4):
                    if (raw >> (tile * 16 + port * 4 + vc)) & 1:
                        m.captures.add((tile, port, vc))
        if int(dut.dir_sharers.value) & DMA_SHARER_BITS:
            m.dma_sharer = True
        # the DMA's TILE_ID: some directory named it as the OWNER of a line
        owners = int(dut.dir_owner.value)
        for tile in range(TILE_COUNT):
            if get(owners, tile * 4, 4) == DMA_TILE:
                m.dma_owner = True


async def idle(dut, cycles):
    for _ in range(cycles):
        await RisingEdge(dut.clk)
        await Timer(1, units="ps")


async def issue(dut, m, tile, addr, is_write=False, wdata=0):
    """One core request (the L1 accepts it in the cycle it is presented)."""
    cur_addr = int(dut.core_req_addr.value)
    cur_wdata = int(dut.core_req_wdata.value)
    m.drive(req_valid=1 << tile,
            req_write=(1 << tile) if is_write else 0,
            req_addr=put(cur_addr, tile, 32, addr),
            req_wdata=put(cur_wdata, tile, LINE_BITS, wdata))
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")
    m.drive(req_addr=cur_addr, req_wdata=cur_wdata)


async def wait_rsp(dut, tile, cycles=2000):
    """Wait for the core response of one tile. Returns the data."""
    for _ in range(cycles):
        if (int(dut.core_rsp_valid.value) >> tile) & 1:
            return get(int(dut.core_rsp_rdata.value), tile * LINE_BITS, LINE_BITS)
        await RisingEdge(dut.clk)
        await Timer(1, units="ps")
    raise AssertionError(f"tile {tile} never got a response")


async def preload(dut, m, tile, addr, data):
    """Write one line into a tile's memory through the testbench backdoor."""
    cur_addr = int(dut.tb_mem_addr.value)
    cur_wdata = int(dut.tb_mem_wdata.value)
    m.drive(mem_we=1 << tile,
            mem_addr=put(cur_addr, tile, 32, addr),
            mem_wdata=put(cur_wdata, tile, LINE_BITS, data))
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")
    m.drive(mem_addr=cur_addr, mem_wdata=cur_wdata)
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")


async def dma_write(dut, m, addr, data):
    """One register write on the DMA tile's register port (the core port of
    the DMA's mesh slot — the DMA has no core)."""
    cur_addr = int(dut.core_req_addr.value)
    cur_wdata = int(dut.core_req_wdata.value)
    m.drive(req_valid=1 << DMA_TILE,
            req_write=1 << DMA_TILE,
            req_addr=put(cur_addr, DMA_TILE, 32, addr),
            req_wdata=put(cur_wdata, DMA_TILE, LINE_BITS, data & 0xFFFFFFFF))
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")
    m.drive(req_addr=cur_addr, req_wdata=cur_wdata)


async def dma_read(dut, m, addr):
    """One register read on the DMA tile's register port."""
    cur_addr = int(dut.core_req_addr.value)
    m.drive(req_valid=1 << DMA_TILE,
            req_write=0,
            req_addr=put(cur_addr, DMA_TILE, 32, addr))
    await RisingEdge(dut.clk)
    await Timer(1, units="ps")
    data = get(int(dut.core_rsp_rdata.value), DMA_TILE * LINE_BITS, 32)
    m.drive(req_addr=cur_addr)
    return data


async def dma_transfer(dut, m, src, dst):
    """Start one DMA transfer (channel 0: read `src`, write `dst`) and wait
    for it to finish."""
    await dma_write(dut, m, DMA_CH0_SRC, src)
    await dma_write(dut, m, DMA_CH0_DST, dst)
    await dma_write(dut, m, DMA_CH0_LEN, 64)
    await dma_write(dut, m, DMA_CH0_CTRL, 1)
    for _ in range(4000):
        status = await dma_read(dut, m, DMA_CH0_STATUS)
        if status & 0x2:                       # done
            if status & 0x4:                   # error
                raise AssertionError(f"the DMA reported an error (status {status:#x})")
            return
        await RisingEdge(dut.clk)
    raise AssertionError("the DMA transfer never finished")


def check_tieoffs(m):
    """No tied-off port ever carried a flit (its output credit stays at 4) and
    no tied-off port ever captured one."""
    for tile in range(TILE_COUNT):
        active = active_ports(tile)
        for port in range(4):
            if port in active:
                continue
            for vc in range(4):
                # the router's port ids are LOCAL, N, S, E, W: the mesh port p
                # is the router's port p+1
                assert m.router_credit(tile, port + 1, vc) == 4, \
                    (f"tile {tile} mesh port {port} VC{vc} has "
                     f"{m.router_credit(tile, port + 1, vc)} credits (want 4): "
                     f"the tied-off port carried a flit")
            assert (tile, port) not in {(t, p) for (t, p, _) in m.captures}, \
                f"tile {tile} mesh port {port} captured a flit: it is tied off"


def check_quiet(m):
    """No flag on any tile, and every credit is back at 4."""
    for name, value in m.flags().items():
        assert value == 0, f"the {name} flag is {value:#x}"
    for tile in range(TILE_COUNT):
        for vc in range(4):
            assert m.nic_credit(tile, vc) == 4, \
                f"tile {tile} VC{vc} has {m.nic_credit(tile, vc)} NIC credits (want 4)"
            for port in range(5):
                assert m.router_credit(tile, port, vc) == 4, \
                    (f"tile {tile} port {port} VC{vc} has "
                     f"{m.router_credit(tile, port, vc)} router credits (want 4)")


@cocotb.test()
async def test_T1_tile_ids(dut):
    """1. Every tile's TILE_ID is N·X + Y (WP §3.6)."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    # the mesh has sixteen slots
    assert len(dut.core_req_valid.value) == TILE_COUNT, \
        f"the mesh has {len(dut.core_req_valid.value)} tiles (want {TILE_COUNT})"

    for t in CPU_TILES:
        h = (t + 1) % DMA_TILE          # a different home tile
        addr = line(h, 0)
        pat = pattern(t + 1)
        await preload(dut, m, h, addr, pat)
        await issue(dut, m, t, addr)
        got = await wait_rsp(dut, t)
        assert got == pat, \
            f"tile {t} read {got:#x} (want {pat:#x})"
        await idle(dut, 40)
        # the home directory's owner IS the requester's TILE_ID (the flit's SRC)
        assert m.dir_owner(h) == t, \
            (f"the home directory of tile {t}'s line names owner {m.dir_owner(h)} "
             f"(want {t}): the TILE_ID is not N·X + Y")
    check_tieoffs(m)


@cocotb.test()
async def test_T2_corner_tieoffs(dut):
    """2. The tied-off ports carry nothing; the corners' active ports carry
    the traffic."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    # T0 (0,0) reads a line homed at T11 (2,3): the request leaves on the
    # EAST link and the reply comes back on the NORTH link.
    # T3 (0,3) reads a line homed at T12 (3,0): the request leaves on the
    # EAST link and the reply comes back on the SOUTH link.
    # T12 (3,0) reads a line homed at T3 (0,3): the request leaves on the
    # WEST link and the reply comes back on the NORTH link.
    traffic = [(0, 11), (3, 12), (12, 3)]
    for i, (src, home) in enumerate(traffic):
        addr = line(home, 0)
        pat = pattern(20 + i)
        await preload(dut, m, home, addr, pat)
        await issue(dut, m, src, addr)
        got = await wait_rsp(dut, src)
        assert got == pat, \
            f"tile {src} read {got:#x} (want {pat:#x})"
        await idle(dut, 80)

    # the corners' active links carried the traffic. The credit-return pulse
    # is registered on the tile that CAPTURED the flit, so a link shows up at
    # one of its two ends: at the peer (the flit left the corner) or at the
    # corner itself (the flit came back).
    seen = {(t, p) for (t, p, _) in m.captures}
    for corner, port in ((0, M_E), (0, M_N), (3, M_E), (3, M_S),
                         (12, M_W), (12, M_N)):
        peer = peer_of(corner, port)
        facing = {M_N: M_S, M_S: M_N, M_E: M_W, M_W: M_E}[port]
        assert (peer, facing) in seen or (corner, port) in seen, \
            (f"the link between tile {corner} (port {port}) and tile {peer} "
             f"carried no flit: the corner's active port is not connected")

    check_tieoffs(m)
    check_quiet(m)


@cocotb.test()
async def test_T3_six_hops(dut):
    """3. The DMA tile (15) and tile 0 are six hops apart."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    src = line(0, 0)          # homed at tile 0
    dst = line(0, 1)          # homed at tile 0
    pat = pattern(40)
    await preload(dut, m, 0, src, pat)

    await dma_transfer(dut, m, src, dst)
    await idle(dut, 200)

    # the request: the XY route takes the X move FIRST (3 west along Y=3) and
    # then the Y move (3 south along X=0): 15 -> 11 -> 7 -> 3 -> 2 -> 1 -> 0.
    # A hop is named by its RECEIVER (the credit-return pulse is registered on
    # the tile that captured the flit).
    want_req = {(11, M_E), (7, M_E), (3, M_E), (2, M_N), (1, M_N), (0, M_N)}
    # the reply: the mirrored XY route (3 east along Y=0, then 3 north along
    # X=3): 0 -> 4 -> 8 -> 12 -> 13 -> 14 -> 15
    want_data = {(4, M_W), (8, M_W), (12, M_W),
                 (13, M_S), (14, M_S), (15, M_S)}
    assert m.hops(VC_REQ) == want_req, \
        f"the request took {sorted(m.hops(VC_REQ))} (want {sorted(want_req)})"
    # the response VC carries the DATA and the DMA_ACK (home -> DMA) AND the
    # DMA's UNBLOCK (DMA -> home, the same route as the request)
    assert m.hops(VC_RESP) == want_req | want_data, \
        (f"the reply took {sorted(m.hops(VC_RESP))} "
         f"(want {sorted(want_req | want_data)})")

    # the DMA's TILE_ID is 15: a directory named it as the owner of the line
    # it read (a GETS of a line with no other holder makes the DMA the owner)
    assert m.dma_owner, \
        (f"no directory named the DMA tile ({DMA_TILE}) as the owner: "
         f"the DMA tile's TILE_ID is wrong")

    check_tieoffs(m)
    check_quiet(m)


@cocotb.test()
async def test_T4_cross_mesh_coherence(dut):
    """4. Four non-adjacent tiles (T0, T5, T10, T15) share one line."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    addr = line(0, 1)          # homed at tile 0
    pat = pattern(50)
    await preload(dut, m, 0, addr, pat)

    # T5 reads it (Shared), then T10 reads it (Shared): two sharers
    await issue(dut, m, 5, addr)
    got = await wait_rsp(dut, 5)
    assert got == pat, f"tile 5 read {got:#x} (want {pat:#x})"
    await issue(dut, m, 10, addr)
    got = await wait_rsp(dut, 10)
    assert got == pat, f"tile 10 read {got:#x} (want {pat:#x})"
    await idle(dut, 80)
    assert m.mesi(5) == L1_S and m.mesi(10) == L1_S, \
        (f"the two readers are in states {m.mesi(5)}/{m.mesi(10)} (want S/S)")

    # the DMA (tile 15) reads it: a DMA read is a GETS (WP §3.11), so the two
    # sharers keep their copies and the DMA's clean copy JOINS them - the
    # directory tracks the DMA's copy by its sharer bit
    dst = line(0, 2)
    await dma_transfer(dut, m, addr, dst)
    await idle(dut, 200)
    assert m.mesi(5) == L1_S and m.mesi(10) == L1_S, \
        (f"a GETS invalidated the sharers: {m.mesi(5)}/{m.mesi(10)} (want S/S)")
    assert m.dma_sharer, \
        "the DMA's copy was never tracked by the directory's sharer bit"

    # tile 0 writes it: the directory invalidates EVERY sharer over the mesh
    # (T5, T10 and the DMA tile at T15 - the DMA's L1-lite answers with an
    # INVACK that travels the six hops back) and tile 0 takes the line Modified
    await issue(dut, m, 0, addr, is_write=True, wdata=pattern(51))
    await wait_rsp(dut, 0)
    await idle(dut, 200)
    assert m.mesi(5) == L1_I and m.mesi(10) == L1_I, \
        (f"the sharers were not invalidated: {m.mesi(5)}/{m.mesi(10)} (want I/I)")
    assert m.mesi(0) == L1_M, \
        f"the writer holds the line in state {m.mesi(0)} (want M)"
    assert m.dir_owner(0) == 0, \
        f"the home directory names owner {m.dir_owner(0)} (want 0)"
    # the owner is the only sharer left
    assert m.dir_sharers(0) == (1 << 0), \
        f"the home directory tracks the sharers {m.dir_sharers(0):#x} (want 0x1)"

    check_tieoffs(m)
    check_quiet(m)


@cocotb.test()
async def test_T5_dma_write(dut):
    """5. A DMA_WRITE over the 4x4: the data reaches the home tile's bank."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    src = line(0, 3)
    dst = line(0, 4)
    pat = pattern(60)
    await preload(dut, m, 0, src, pat)

    await dma_transfer(dut, m, src, dst)
    await idle(dut, 200)

    # the written line is back to DIR_I (the DMA keeps no copy of a line it
    # wrote) while the DMA's copy of the line it READ is still tracked by its
    # sharer bit (WP §3.11)
    assert m.dir_state(0) == DIR_I, \
        (f"the written line is in directory state {m.dir_state(0)} "
         f"(want DIR_I)")
    assert m.dma_sharer, \
        "the DMA's copy of the line it read was not tracked by a sharer bit"

    count = await dma_read(dut, m, DMA_CH0_COUNT)
    assert count == 1, f"the DMA counted {count} transfers (want 1)"

    # a CPU tile on the far side of the mesh reads the written line
    await issue(dut, m, 10, dst)
    got = await wait_rsp(dut, 10)
    assert got == pat, \
        f"tile 10 read {got:#x} (want the DMA's {pat:#x})"

    await idle(dut, 200)
    check_tieoffs(m)
    check_quiet(m)
