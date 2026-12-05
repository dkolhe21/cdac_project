"""Step 4.3 — the cpu_tile: one tile that carries the L1, the intra-tile mux,
the local directory, the L2 slice, the memory channel, the NIC and the
5-port router, and that keeps the LOCAL traffic off the NoC while the REMOTE
traffic uses it (WP §3.1, ruling R1, §3.5, §3.6).

Four directed tests against rtl/tile/cpu_tile.sv:

  1. T1_local_hit: a second access to a resident line is served by the L1
     itself — the core response comes back and NOT ONE flit appears on the
     mesh (the local hit must not touch the NIC, the router or the NoC).
  2. T2_local_miss: a cold access to a line whose home tile is THIS tile goes
     to the LOCAL directory (WP R1): the request never reaches the NIC, the
     fill comes from the memory channel, the line lands in the L1 and the
     directory takes the line as the owned entry.
  3. T3_remote_miss: a cold access to a line whose home tile is a DIFFERENT
     tile leaves through the NIC and the router on the EAST mesh port (the XY
     route for tile 0 -> tile 2 is the X move), and the DATA that comes back
     on the same port reaches the L1 and the core.
  4. T4_flags_and_credits: after both kinds of traffic no overflow, length or
     VC-mismatch flag is raised and every NIC VC credit is back at 4.

The testbench owns the memory (the mem_tap is simulation-only) and preloads a
line through a write-only backdoor, so the data that comes back is a known
pattern and not a zero line.

Sampling convention: the registered outputs are sampled after the rising edge
(the core response) or at the falling edge (the mesh links, whose transfer
happens at the next rising edge).
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer
from cocotb.utils import get_sim_time

MASK64 = (1 << 64) - 1
LINE_BITS = 512

# ---- tile_pkg constants (rtl/pkg/tile_pkg.sv) --------------------------------
L1_I, L1_S, L1_E, L1_M, L1_IS_D, L1_IM_D, L1_SM_D, L1_EI_A, L1_MI_A = range(9)
DIR_I, DIR_S, DIR_E, DIR_M = 0, 1, 2, 3
VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3
MSG_GETS, MSG_GETM, MSG_PUTS, MSG_PUTM = 0, 1, 2, 3
MSG_UNBLOCK, MSG_INV, MSG_INVACK, MSG_DATA = 4, 5, 6, 7
MSG_FWD_GETS, MSG_FWD_GETM, MSG_DATAFWD, MSG_PUTACK = 8, 9, 10, 11

HDR_DEST_LO = 56
HDR_SRC_LO = 48
HDR_MSG_LO = 44
HDR_VC_LO = 42
HDR_HEAD = 41
HDR_TAIL = 40
HDR_WE = 39
HDR_EXCL = 38
HDR_LEN_LO = 32

# ---- the mesh ports of the tile: 0 = N, 1 = S, 2 = E, 3 = W -------------------
M_N, M_S, M_E, M_W = 0, 1, 2, 3

# ---- the addresses ----------------------------------------------------------
# The home tile is addr[12:11] (§3.6): 0 = this tile, 2 = the tile across the
# east link. The line base is addr[31:6].
LINE_LOCAL = 0x0000_0040      # home 0 (this tile), L1 set 1
LINE_REMOTE = 0x0000_1000     # home 2 (the east neighbour), L1 set 0
HOME_LOCAL = 0
HOME_REMOTE = 2

PATTERN = sum(((0x0123456789ABCDEF * (i + 1) + 0x1234) & MASK64) << (64 * i)
               for i in range(8))
WDATA = PATTERN ^ 0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF
DATA = PATTERN


def hdr(dest, src=0, msg=MSG_GETS, vc=VC_REQ, length=1, addr=0, we=0, excl=0):
    """A header flit (WP §3.8)."""
    return (((dest & 0xFF) << HDR_DEST_LO)
            | ((src & 0xFF) << HDR_SRC_LO)
            | ((msg & 0xF) << HDR_MSG_LO)
            | ((vc & 0x3) << HDR_VC_LO)
            | (1 << HDR_HEAD)
            | ((1 if length == 1 else 0) << HDR_TAIL)
            | ((we & 1) << HDR_WE)
            | ((excl & 1) << HDR_EXCL)
            | ((length & 0x3F) << HDR_LEN_LO)
            | (addr & 0xFFFFFFFF))


def line_flits(data):
    """The 8 body flits of a cache line: body flit i carries data[64*i +: 64].
    The body of a packet carries no framing bits at all (Q32)."""
    return [(data >> (64 * i)) & MASK64 for i in range(8)]


class Tile:
    """The packed-array port interface of rtl/tile/cpu_tile.sv.

    mesh_in_valid / mesh_in_vc / mesh_in_flit and mesh_out_* are packed
    [4][...], so they are driven and sampled as one integer each: port p
    occupies bits [64*p +: 64] of the flit vector and [2*p +: 2] of the VC.
    """

    def __init__(self, dut):
        self.dut = dut
        self.in_valid = 0
        self.in_vc = 0
        self.in_flit = 0
        self.out_ready = 0xF      # every mesh port accepts
        self.tx = []              # the flits that left the tile (port, vc, flit)
        self.mem_rd_seen = 0

    # ---- driving ----
    def drive(self):
        d = self.dut
        d.mesh_in_valid.value = self.in_valid
        d.mesh_in_vc.value = self.in_vc
        d.mesh_in_flit.value = self.in_flit
        d.mesh_out_ready.value = self.out_ready

    def present(self, port, vc, flit):
        self.in_valid |= 1 << port
        self.in_vc = (self.in_vc & ~(3 << (2 * port))) | ((vc & 3) << (2 * port))
        self.in_flit = (self.in_flit & ~(MASK64 << (64 * port))) \
            | ((flit & MASK64) << (64 * port))
        self.drive()

    def withdraw(self, port):
        self.in_valid &= ~(1 << port)
        self.drive()

    # ---- observing ----
    def out_valid(self, port):
        return (int(self.dut.mesh_out_valid.value) >> port) & 1

    def out_flit(self, port):
        return (int(self.dut.mesh_out_flit.value) >> (64 * port)) & MASK64

    def out_vc(self, port):
        return (int(self.dut.mesh_out_vc.value) >> (2 * port)) & 3

    def nic_credit(self, vc):
        # nic_credit is packed [NUM_VCS][CREDIT_W]: 4 bits per VC
        return (int(self.dut.nic_credit.value) >> (4 * vc)) & 0xF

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


async def boot(dut, t):
    """Reset the tile and start the clock."""
    dut.rst_n.value = 0
    dut.core_req_valid.value = 0
    dut.core_req_is_write.value = 0
    dut.core_req_addr.value = 0
    dut.core_req_wdata.value = 0
    dut.core_evict_valid.value = 0
    dut.tb_mem_we.value = 0
    dut.tb_mem_addr.value = 0
    dut.tb_mem_wdata.value = 0
    t.in_valid = 0
    t.in_vc = 0
    t.in_flit = 0
    t.drive()
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await Timer(1, unit="ns")
    await Timer(22, unit="ns")
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")


async def monitor(dut, t):
    """Record the flits that leave the tile on a mesh port."""
    while True:
        await FallingEdge(dut.clk)
        valid = int(dut.mesh_out_valid.value)
        ready = int(dut.mesh_out_ready.value)
        for p in range(4):
            if ((valid >> p) & 1) and ((ready >> p) & 1):
                t.tx.append((p, t.out_vc(p), t.out_flit(p)))


async def idle(cycles):
    for _ in range(cycles):
        await RisingEdge(cocotb.top.clk)
        await Timer(1, unit="ps")


async def issue(dut, addr, is_write=False, wdata=0):
    """One core request (the L1 accepts it in the cycle it is presented)."""
    dut.core_req_addr.value = addr
    dut.core_req_is_write.value = 1 if is_write else 0
    dut.core_req_wdata.value = wdata
    dut.core_req_valid.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")
    dut.core_req_valid.value = 0


async def wait_rsp(dut, cycles=400):
    """Wait for the core response. Returns the data."""
    for _ in range(cycles):
        if int(dut.core_rsp_valid.value):
            return int(dut.core_rsp_rdata.value)
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
    raise AssertionError("the core never got a response")


async def preload(dut, addr, data):
    """Write one line into the memory through the testbench backdoor."""
    dut.tb_mem_addr.value = addr
    dut.tb_mem_wdata.value = data
    dut.tb_mem_we.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")
    dut.tb_mem_we.value = 0
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")


async def mesh_send(dut, t, port, vc, flit, cycles=200):
    """Present a flit on a mesh port until the tile accepts it."""
    t.present(port, vc, flit)
    for _ in range(cycles):
        await FallingEdge(dut.clk)
        if (int(dut.mesh_in_ready.value) >> port) & 1:
            await RisingEdge(dut.clk)
            await Timer(1, unit="ps")
            t.withdraw(port)
            return True
    t.withdraw(port)
    raise AssertionError(f"the tile never accepted the flit on mesh port {port}")


async def wait_mesh(t, count=1, cycles=400):
    """Wait until the monitor has recorded `count` transmitted flits."""
    for _ in range(cycles):
        if len(t.tx) >= count:
            return t.tx
        await RisingEdge(t.dut.clk)
        await Timer(1, unit="ps")
    raise AssertionError(f"only {len(t.tx)} flits left the tile (want {count})")


async def local_fill(dut, t, addr, data):
    """A local miss: the request goes to the local directory, the fill comes
    from the memory, and the core gets the line."""
    await preload(dut, addr, data)
    await issue(dut, addr)
    got = await wait_rsp(dut)
    assert got == data, \
        f"the core read {got:#x} (want {data:#x})"
    await idle(8)          # let the UNBLOCK reach the directory


@cocotb.test()
async def test_T1_local_hit(dut):
    """1. A local hit is served by the L1: no NoC traffic at all."""
    t = Tile(dut)
    await boot(dut, t)
    cocotb.start_soon(monitor(dut, t))

    # the setup: a cold miss fills the line
    await local_fill(dut, t, LINE_LOCAL, PATTERN)
    assert int(dut.mesi_state.value) == L1_E, \
        f"the L1 holds the line in state {int(dut.mesi_state.value)} (want E)"

    # the hit: the same address again
    n_tx = len(t.tx)
    await issue(dut, LINE_LOCAL)
    got = await wait_rsp(dut, cycles=20)
    assert got == PATTERN, \
        f"the hit returned {got:#x} (want {PATTERN:#x})"
    await idle(8)
    assert len(t.tx) == n_tx, \
        f"the local hit put {len(t.tx) - n_tx} flit(s) on the mesh"


@cocotb.test()
async def test_T2_local_miss(dut):
    """2. A local miss is served by the LOCAL directory (WP R1)."""
    t = Tile(dut)
    await boot(dut, t)
    cocotb.start_soon(monitor(dut, t))

    await preload(dut, LINE_LOCAL, PATTERN)
    await issue(dut, LINE_LOCAL)
    got = await wait_rsp(dut)
    assert got == PATTERN, \
        f"the core read {got:#x} (want {PATTERN:#x})"
    await idle(12)

    # the request never left the tile
    assert len(t.tx) == 0, \
        f"the local miss put {len(t.tx)} flit(s) on the mesh"
    # the local directory served it and owns the line now
    assert int(dut.dir_valid.value) == 1, \
        "the local directory did not allocate the line"
    assert int(dut.dir_state.value) == DIR_E, \
        f"the directory is in state {int(dut.dir_state.value)} (want E)"
    assert int(dut.dir_owner.value) == HOME_LOCAL, \
        f"the directory's owner is {int(dut.dir_owner.value)} (want 0)"
    # the L1 holds the line in the exclusive state: the directory's fill DATA
    # is sent with excl = 1 (dir_ctrl.sv:353), so the L1 installs it as E
    assert int(dut.mesi_state.value) == L1_E, \
        f"the L1 holds the line in state {int(dut.mesi_state.value)} (want E)"
    # the NIC was never involved
    for vc in range(4):
        assert t.nic_credit(vc) == 4, \
            f"VC{vc} has {t.nic_credit(vc)} credits (want 4)"


@cocotb.test()
async def test_T3_remote_miss(dut):
    """3. A remote miss leaves on the EAST port and the DATA comes back."""
    t = Tile(dut)
    await boot(dut, t)
    cocotb.start_soon(monitor(dut, t))

    # a WRITE to a line whose home tile is a DIFFERENT tile: the L1 misses
    # and asks the home directory for the line in exclusive mode
    await issue(dut, LINE_REMOTE, is_write=True, wdata=WDATA)
    tx = await wait_mesh(t, 1)
    port, vc, flit = tx[0]

    # the XY route for tile 0 (X=0,Y=0) -> tile 2 (X=1,Y=0) is the X move:
    # the request leaves on the EAST port
    assert port == M_E, \
        f"the request left on mesh port {port} (want {M_E} = EAST)"
    assert ((flit >> HDR_DEST_LO) & 0xFF) == HOME_REMOTE, \
        "the header's DEST is not the home tile"
    assert ((flit >> HDR_MSG_LO) & 0xF) == MSG_GETM, \
        "the request is not a GETM"
    assert vc == VC_REQ, f"the request left on VC{vc} (want VC0)"
    assert ((flit >> HDR_VC_LO) & 0x3) == VC_REQ, \
        "the header's VC field is not the class VC"
    assert (flit >> HDR_HEAD) & 1, "the request is not a HEAD flit"
    assert ((flit >> HDR_LEN_LO) & 0x3F) == 1, \
        "a GETM is a ONE-flit control message"

    # the local directory did not serve it and the memory was not touched
    assert int(dut.dir_valid.value) == 0, \
        "the local directory allocated the line of a remote miss"
    assert int(dut.mesi_state.value) == L1_IM_D, \
        f"the L1 is in state {int(dut.mesi_state.value)} (want IM_D)"

    # the DATA comes back on the same port
    await mesh_send(dut, t, M_E, VC_RESP,
                    hdr(HOME_LOCAL, src=HOME_REMOTE, msg=MSG_DATA, vc=VC_RESP,
                        length=9, addr=LINE_REMOTE, excl=1))
    for f in line_flits(DATA):
        await mesh_send(dut, t, M_E, VC_RESP, f)

    got = await wait_rsp(dut)
    assert got == WDATA, \
        f"the core read {got:#x} (want the write data {WDATA:#x})"
    await idle(8)
    assert int(dut.mesi_state.value) == L1_M, \
        f"the L1 holds the line in state {int(dut.mesi_state.value)} (want M)"

    # the L1 releases the line to the home directory
    tx = await wait_mesh(t, 2)
    port, vc, flit = tx[1]
    assert port == M_E, \
        f"the UNBLOCK left on mesh port {port} (want {M_E} = EAST)"
    assert ((flit >> HDR_MSG_LO) & 0xF) == MSG_UNBLOCK, \
        "the second flit is not an UNBLOCK"
    assert ((flit >> HDR_DEST_LO) & 0xFF) == HOME_REMOTE, \
        "the UNBLOCK does not go back to the home tile"
    assert vc == VC_RESP, f"the UNBLOCK left on VC{vc} (want VC2)"

    # the home directory forwards the line to this owner: the L1 answers with
    # a DATAFWD, a NINE-flit line packet that the MUX-NIC bridge has to
    # carry through the NIC (the bridge's data order is checked here)
    await mesh_send(dut, t, M_E, VC_FWD,
                    hdr(HOME_LOCAL, src=HOME_REMOTE, msg=MSG_FWD_GETS,
                        vc=VC_FWD, addr=LINE_REMOTE))
    tx = await wait_mesh(t, 11)
    port, vc, flit = tx[2]
    assert port == M_E, \
        f"the DATAFWD left on mesh port {port} (want {M_E} = EAST)"
    assert ((flit >> HDR_MSG_LO) & 0xF) == MSG_DATAFWD, \
        "the third flit is not a DATAFWD"
    assert ((flit >> HDR_DEST_LO) & 0xFF) == HOME_REMOTE, \
        "the DATAFWD does not go to the home tile"
    assert vc == VC_RESP, f"the DATAFWD left on VC{vc} (want VC2)"
    assert ((flit >> HDR_LEN_LO) & 0x3F) == 9, \
        "a DATAFWD is a NINE-flit line packet"
    assert (flit >> HDR_WE) & 1, "the DATAFWD does not carry the dirty bit"
    want = line_flits(WDATA)
    for i, f in enumerate(want):
        port, vc, flit = tx[3 + i]
        assert port == M_E, f"the body flit {i} left on mesh port {port}"
        assert flit == f, \
            f"the body flit {i} is {flit:#x} (want {f:#x}): the bridge " \
            f"reordered the line"
    assert len(t.tx) == 11, \
        f"the tile put {len(t.tx)} flit(s) on the mesh (want 11)"


@cocotb.test()
async def test_T4_flags_and_credits(dut):
    """4. No overflow / length / VC-mismatch flag, and the credits are back."""
    t = Tile(dut)
    await boot(dut, t)
    cocotb.start_soon(monitor(dut, t))

    # a local miss (the directory, the L2 and the memory)
    await local_fill(dut, t, LINE_LOCAL, PATTERN)

    # a remote miss and its reply
    await issue(dut, LINE_REMOTE)
    await wait_mesh(t, 1)
    data = PATTERN
    await mesh_send(dut, t, M_E, VC_RESP,
                    hdr(HOME_LOCAL, src=HOME_REMOTE, msg=MSG_DATA, vc=VC_RESP,
                        length=9, addr=LINE_REMOTE))
    for f in line_flits(data):
        await mesh_send(dut, t, M_E, VC_RESP, f)
    await wait_rsp(dut)
    await idle(40)          # every credit must have come back by now

    for name, value in t.flags().items():
        assert value == 0, f"the {name} flag is {value:#x}"
    for vc in range(4):
        assert t.nic_credit(vc) == 4, \
            f"VC{vc} has {t.nic_credit(vc)} credits (want 4)"
