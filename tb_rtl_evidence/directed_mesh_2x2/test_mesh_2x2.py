"""Step 5.1 — the 2x2 mesh_top: four cpu_tiles, the four links and the four
corner tie-offs (WP §3.5, §3.6).

Five directed tests against rtl/mesh/mesh_top.sv:

  1. T1_local_no_mesh: a line homed at the tile that reads it is served by
     that tile's OWN directory — NOT ONE flit crosses any link (the NIC and
     the router are not even entered: no credit-return pulse anywhere).
  2. T2_one_hop_remote: tile 0 reads a line homed at tile 2. The GETS leaves
     tile 0 on its EAST port, tile 2's directory serves the line from tile 2's
     own memory, and the DATA comes back on the same link.
  3. T3_two_hop_remote: tile 0 reads a line homed at tile 3. The XY route
     takes the X move first (EAST to tile 2) and then the Y move (NORTH to
     tile 3) — two links, two hops, and the DATA comes back the same way.
  4. T4_reverse_diagonal: tile 3 reads a line homed at tile 0. The route is
     the mirror image (WEST to tile 1, then SOUTH to tile 0).
  5. T5_flags_and_credits: after a local miss, a one-hop remote miss and a
     remote miss in the other direction, no overflow / length / VC-mismatch
     flag is raised on ANY tile, every NIC credit is back at 4 and every
     router's per-VC output credit is back at 4 — which also proves that no
     tied-off port ever carried a flit.

THE PATH PROOF: the router's credit-return pulse (`in_credit_ret`) fires on
the cycle after it CAPTURES a flit from an input port. The mesh exposes it
per (tile, port, VC), so the test can name every hop of the route and check
that exactly the expected hops happened.

Sampling convention: the registered outputs are sampled after the rising edge
(the core response, the credit-return pulses) with a 1 ps settle.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer

MASK64 = (1 << 64) - 1
LINE_BITS = 512

# ---- tile_pkg constants (rtl/pkg/tile_pkg.sv) --------------------------------
L1_I, L1_S, L1_E, L1_M, L1_IS_D, L1_IM_D, L1_SM_D, L1_EI_A, L1_MI_A = range(9)
DIR_I, DIR_S, DIR_E, DIR_M = 0, 1, 2, 3
VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3
MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM = 0, 1, 2, 3
MSG_UNBLOCK, MSG_INV, MSG_INVACK, MSG_DATA = 4, 5, 6, 7
MSG_FWD_GETS, MSG_FWD_GETM, MSG_DATAFWD, MSG_PUTACK = 8, 9, 10, 11

# ---- the four tiles (WP §3.6: TILE_ID = 2*X + Y) -----------------------------
# T0 = (X=0,Y=0) SW   T1 = (X=0,Y=1) NW   T2 = (X=1,Y=0) SE   T3 = (X=1,Y=1) NE
T0, T1, T2, T3 = 0, 1, 2, 3

# ---- the router's ports (LOCAL=0, N=1, S=2, E=3, W=4) ------------------------
PORT_LOCAL, PORT_N, PORT_S, PORT_E, PORT_W = 0, 1, 2, 3, 4

# ---- the MESH port order inside a tile (the cpu_tile's own order) -------------
# 0 = N, 1 = S, 2 = E, 3 = W (WP §3.6). The mesh's credit-return pulses are
# indexed by THIS order; the router's port ids are LOCAL, N, S, E, W.
M_N, M_S, M_E, M_W = 0, 1, 2, 3

# ---- the corner tie-offs (WP §3.6) -------------------------------------------
# T0:N,E   T1:S,E   T2:N,W   T3:S,W
ACTIVE_PORTS = {T0: {M_N, M_E},
                T1: {M_S, M_E},
                T2: {M_N, M_W},
                T3: {M_S, M_W}}

# ---- the addresses: the home tile is addr[12:11] (§3.6) ----------------------
L_T0 = 0x0000_0040      # home 0 (tile 0), L1 set 1
L_T0B = 0x0000_0080     # home 0 (tile 0), L1 set 2
L_T1 = 0x0000_0800      # home 1 (tile 1), L1 set 0
L_T2 = 0x0000_1000      # home 2 (tile 2), L1 set 0
L_T3 = 0x0000_1800      # home 3 (tile 3), L1 set 0


def pattern(seed):
    """A distinct 512-bit pattern per line."""
    return sum(((0x0123456789ABCDEF * (seed + i + 1) + 0x1234 * seed) & MASK64)
               << (64 * i) for i in range(8))


PAT_T0 = pattern(1)
PAT_T0B = pattern(2)
PAT_T1 = pattern(3)
PAT_T2 = pattern(4)
PAT_T3 = pattern(5)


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
        return get(int(self.dut.dir_owner.value), tile * 2, 2)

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
    """Record the credit-return pulses (the router captured a flit)."""
    while True:
        await FallingEdge(dut.clk)
        raw = int(dut.mesh_in_credit_ret.value)
        for tile in range(4):
            for port in range(4):
                for vc in range(4):
                    if (raw >> (tile * 16 + port * 4 + vc)) & 1:
                        m.captures.add((tile, port, vc))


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


async def wait_rsp(dut, tile, cycles=4000):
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


def check_tieoffs(m):
    """No tied-off port ever carried a flit (its output credit stays at 4) and
    no tied-off port ever captured one."""
    for tile, active in ACTIVE_PORTS.items():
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


@cocotb.test()
async def test_T1_local_no_mesh(dut):
    """1. A line homed at the reader's own tile never touches the fabric."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    await preload(dut, m, T0, L_T0, PAT_T0)
    await issue(dut, m, T0, L_T0)
    got = await wait_rsp(dut, T0)
    assert got == PAT_T0, \
        f"the core read {got:#x} (want {PAT_T0:#x})"
    await idle(dut, 60)

    # the tile's OWN directory served it
    assert m.dir_valid(T0) == 1, "the local directory did not allocate the line"
    assert m.dir_state(T0) == DIR_E, \
        f"the directory is in state {m.dir_state(T0)} (want E)"
    assert m.dir_owner(T0) == T0, \
        f"the directory's owner is {m.dir_owner(T0)} (want 0)"
    assert m.mesi(T0) == L1_E, \
        f"the L1 holds the line in state {m.mesi(T0)} (want E)"

    # NOT ONE flit entered any router
    assert not m.captures, \
        f"the local miss touched the fabric: {sorted(m.captures)}"
    for tile in range(4):
        for port in range(5):
            for vc in range(4):
                assert m.router_credit(tile, port, vc) == 4
    check_tieoffs(m)


@cocotb.test()
async def test_T2_one_hop_remote(dut):
    """2. Tile 0 reads a line homed at tile 2: one hop on the east link."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    await preload(dut, m, T2, L_T2, PAT_T2)
    await issue(dut, m, T0, L_T2)
    got = await wait_rsp(dut, T0)
    assert got == PAT_T2, \
        f"the core read {got:#x} (want {PAT_T2:#x})"
    await idle(dut, 80)

    # tile 2's directory served it; tile 0's did not
    assert m.dir_valid(T2) == 1, "the home directory did not allocate the line"
    assert m.dir_state(T2) == DIR_E, \
        f"the home directory is in state {m.dir_state(T2)} (want E)"
    assert m.dir_owner(T2) == T0, \
        f"the home directory's owner is {m.dir_owner(T2)} (want 0)"
    assert m.dir_valid(T0) == 0, "the requester's directory served the line"
    assert m.mesi(T0) == L1_E, \
        f"the L1 holds the line in state {m.mesi(T0)} (want E)"

    # the route: T0's NIC -> T0's router -> the east link -> T2's router.
    # The REQUEST goes out on the east link; the DATA comes back on it; and
    # the UNBLOCK that the L1 sends to the home tile goes out on it as well
    # (the UNBLOCK is a VC_RESP control message, like the DATA).
    assert m.hops(VC_REQ) == {(T2, M_W)}, \
        f"the request took {m.hops(VC_REQ)} (want {{(2, 3)}})"
    assert m.hops(VC_RESP) == {(T0, M_E), (T2, M_W)}, \
        f"the reply took {m.hops(VC_RESP)} (want {{(0, 2), (2, 3)}})"
    check_tieoffs(m)


@cocotb.test()
async def test_T3_two_hop_remote(dut):
    """3. Tile 0 reads a line homed at tile 3: EAST first, then NORTH."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    await preload(dut, m, T3, L_T3, PAT_T3)
    await issue(dut, m, T0, L_T3)
    got = await wait_rsp(dut, T0)
    assert got == PAT_T3, \
        f"the core read {got:#x} (want {PAT_T3:#x})"
    await idle(dut, 120)

    assert m.dir_valid(T3) == 1, "the home directory did not allocate the line"
    assert m.dir_owner(T3) == T0, \
        f"the home directory's owner is {m.dir_owner(T3)} (want 0)"
    assert m.dir_valid(T0) == 0, "the requester's directory served the line"
    assert m.dir_valid(T2) == 0, "the transit tile's directory served the line"

    # the XY route of the REQUEST: X first (tile 0 -> tile 2, EAST), then Y
    # (tile 2 -> tile 3, NORTH). The DATA comes back on the mirrored route
    # (tile 3 -> tile 1, WEST, then tile 1 -> tile 0, SOUTH) and the UNBLOCK
    # goes back on the request's own route - both are VC_RESP.
    assert m.hops(VC_REQ) == {(T2, M_W), (T3, M_S)}, \
        f"the request took {m.hops(VC_REQ)} (want {{(2, 3), (3, 1)}})"
    assert m.hops(VC_RESP) == {(T0, M_N), (T1, M_E), (T2, M_W), (T3, M_S)}, \
        f"the reply took {m.hops(VC_RESP)} (want {{(0, 0), (1, 2), (2, 3), (3, 1)}})"
    check_tieoffs(m)


@cocotb.test()
async def test_T4_reverse_diagonal(dut):
    """4. Tile 3 reads a line homed at tile 0: WEST first, then SOUTH."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    await preload(dut, m, T0, L_T0B, PAT_T0B)
    await issue(dut, m, T3, L_T0B)
    got = await wait_rsp(dut, T3)
    assert got == PAT_T0B, \
        f"the core read {got:#x} (want {PAT_T0B:#x})"
    await idle(dut, 120)

    assert m.dir_valid(T0) == 1, "the home directory did not allocate the line"
    assert m.dir_owner(T0) == T3, \
        f"the home directory's owner is {m.dir_owner(T0)} (want 3)"
    assert m.dir_valid(T3) == 0, "the requester's directory served the line"
    assert m.dir_valid(T1) == 0, "the transit tile's directory served the line"

    # the XY route of the REQUEST: X first (tile 3 -> tile 1, WEST), then Y
    # (tile 1 -> tile 0, SOUTH). The DATA comes back on the mirrored route
    # (tile 0 -> tile 2, EAST, then tile 2 -> tile 3, NORTH) and the UNBLOCK
    # goes back on the request's own route - both are VC_RESP.
    assert m.hops(VC_REQ) == {(T1, M_E), (T0, M_N)}, \
        f"the request took {m.hops(VC_REQ)} (want {{(1, 2), (0, 0)}})"
    assert m.hops(VC_RESP) == {(T0, M_N), (T1, M_E), (T2, M_W), (T3, M_S)}, \
        f"the reply took {m.hops(VC_RESP)} (want {{(0, 0), (1, 2), (2, 3), (3, 1)}})"
    check_tieoffs(m)


@cocotb.test()
async def test_T5_flags_and_credits(dut):
    """5. No flag on any tile, and every credit is back at 4."""
    m = Mesh(dut)
    await boot(dut, m)
    cocotb.start_soon(monitor(dut, m))

    # a local miss (tile 1's own directory)
    await preload(dut, m, T1, L_T1, PAT_T1)
    await issue(dut, m, T1, L_T1)
    got = await wait_rsp(dut, T1)
    assert got == PAT_T1, \
        f"the core read {got:#x} (want {PAT_T1:#x})"

    # a one-hop remote miss (tile 0 -> tile 2)
    await preload(dut, m, T2, L_T2, PAT_T2)
    await issue(dut, m, T0, L_T2)
    got = await wait_rsp(dut, T0)
    assert got == PAT_T2, \
        f"the core read {got:#x} (want {PAT_T2:#x})"

    # a remote miss in the other direction (tile 3 -> tile 0)
    await preload(dut, m, T0, L_T0B, PAT_T0B)
    await issue(dut, m, T3, L_T0B)
    got = await wait_rsp(dut, T3)
    assert got == PAT_T0B, \
        f"the core read {got:#x} (want {PAT_T0B:#x})"

    await idle(dut, 200)          # every credit must have come back by now

    for name, value in m.flags().items():
        assert value == 0, f"the {name} flag is {value:#x}"
    for tile in range(4):
        for vc in range(4):
            assert m.nic_credit(tile, vc) == 4, \
                f"tile {tile} VC{vc} has {m.nic_credit(tile, vc)} NIC credits (want 4)"
            for port in range(5):
                assert m.router_credit(tile, port, vc) == 4, \
                    (f"tile {tile} port {port} VC{vc} has "
                     f"{m.router_credit(tile, port, vc)} router credits (want 4)")
    check_tieoffs(m)
