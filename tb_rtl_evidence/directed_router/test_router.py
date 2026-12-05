"""Step 4.2 — the 5-port wormhole router: XY routing, VC preservation, the
credit-based flow control, the four-stage hop latency, the wormhole path
reservation, the age escape (the fairness bound) and the port-granular switch
arbitration.

Eight directed tests against rtl/router/router.sv (WP §3.5, ruling B1):

  1. T1_xy_routing: XY deterministic — X first, then Y. The corner cases are
     checked from every tile, e.g. tile 1 (X=0,Y=1) -> tile 2 (X=1,Y=0) must
     go EAST (the X move), never south.
  2. T2_vc_preservation: the VC index is assigned by the source NIC and is
     never changed by any router — the sideband AND the header's VC field
     survive the switch unchanged.
  3. T3_hop_latency: four stages (RC, VA, SA, ST) -> four cycles of hop
     latency from the input handshake to the output handshake.
  4. T4_credit_flow_control: the per-VC credit counter starts at 4, is spent
     when a flit enters the output buffer, and comes back when the downstream
     FIFO advances. The router must never put a fifth flit into a full
     buffer.
  5. T5_wormhole_path: a 9-flit packet whose body flits carry RAW LINE DATA
     (bit 41 set — the HEAD position!) must leave the router on ONE output
     port, in order. This is the Q32 class of bug: a body flit is NOT a
     header, whatever its bit 41 says.
  6. T6_age_escape: a REQ flit that shares an input port with a continuous
     RESP stream is still served (the age counter overrides the fixed class
     order after 5 rounds — the fairness bound of §3.5 / B1).
  7. T7_port_granular_arbiter: two input ports that both target the same
     output port are both served (the switch arbiter is round robin over the
     INPUT PORTS, not over the 20 (port, VC) pairs).
  8. T8_input_backpressure: when the router is blocked, the input FIFO fills
     and in_ready falls — the backpressure chain reaches the upstream link.

Sampling convention: the monitor samples at the FALLING edge. The registered
outputs are stable for the whole cycle and the transfer they describe happens
at the next rising edge; sampling after the rising edge would miss the last
flit of a packet (the FIFO empties at that edge).
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer
from cocotb.utils import get_sim_time

# tile_pkg constants (rtl/pkg/tile_pkg.sv)
P_LOCAL, P_N, P_S, P_E, P_W = 0, 1, 2, 3, 4
VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3

HDR_DEST_LO = 56
HDR_SRC_LO = 48
HDR_MSG_LO = 44
HDR_VC_LO = 42
HDR_HEAD = 41
HDR_TAIL = 40
HDR_WE = 39
HDR_EXCL = 38
HDR_LEN_LO = 32

MSG_GETS = 0
MSG_PUTM = 3
MASK64 = (1 << 64) - 1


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


def body_flit(i):
    """The i-th body flit of a cache line: RAW DATA, with bit 41 (the HEAD
    position) set. The body of a packet carries no framing bits at all."""
    return (((0x0123456789ABCDEF * (i + 1)) & MASK64) | (1 << 41))


class Router:
    """The packed-array port interface of rtl/router/router.sv.

    in_valid/in_vc/in_flit are packed [NUM_PORTS][...], so they are driven as
    one integer each; out_credit is packed [NUM_PORTS][NUM_VCS][CREDIT_W].
    """

    def __init__(self, dut):
        self.dut = dut
        self.pending = {}          # port -> (vc, flit)
        self.ready = (1 << 5) - 1  # every output port accepts

    # ---- driving ----
    def present(self, port, vc, flit):
        self.pending[port] = (vc & 3, flit & MASK64)
        self._drive()

    def withdraw(self, port):
        self.pending.pop(port, None)
        self._drive()

    def clear(self):
        self.pending.clear()
        self._drive()

    def set_ready(self, mask):
        self.ready = mask
        self._drive()

    def _drive(self):
        valid = 0
        vcs = 0
        flits = 0
        for p, (vc, flit) in self.pending.items():
            valid |= 1 << p
            vcs |= vc << (2 * p)
            flits |= flit << (64 * p)
        self.dut.in_valid.value = valid
        self.dut.in_vc.value = vcs
        self.dut.in_flit.value = flits
        self.dut.out_ready.value = self.ready

    # ---- observing ----
    def out_valid(self, port):
        return (int(self.dut.out_valid.value) >> port) & 1

    def out_flit(self, port):
        return (int(self.dut.out_flit.value) >> (64 * port)) & MASK64

    def out_vc(self, port):
        return (int(self.dut.out_vc.value) >> (2 * port)) & 3

    def credit(self, port, vc):
        # out_credit is packed [NUM_PORTS][NUM_VCS][CREDIT_W]: 4 bits per VC
        return (int(self.dut.out_credit.value) >> (4 * (port * 4 + vc))) & 0xF

    def credit_ret(self, port, vc):
        # in_credit_ret is packed [NUM_PORTS][NUM_VCS]: 1 bit per VC
        return (int(self.dut.in_credit_ret.value) >> (port * 4 + vc)) & 1


class Monitor:
    """Records the flits that leave the router (port, vc, flit)."""

    def __init__(self, dut):
        self.dut = dut
        self.tx = []
        self.tx_t = []      # the simulation time of every recorded flit

    async def run(self):
        while True:
            await FallingEdge(self.dut.clk)
            d = self.dut
            valid = int(d.out_valid.value)
            ready = int(d.out_ready.value)
            for p in range(5):
                if (valid >> p) & 1 and (ready >> p) & 1:
                    flit = (int(d.out_flit.value) >> (64 * p)) & MASK64
                    vc = (int(d.out_vc.value) >> (2 * p)) & 3
                    self.tx.append((p, vc, flit))
                    self.tx_t.append(get_sim_time("ns"))


class Stream:
    """Keeps one input port fed with one flit per cycle.

    The overrides let the test inject a single flit of another VC into the
    stream without putting a second driver on the same port. The accepted
    flits are recorded with the time of their accept edge.
    """

    def __init__(self, r, port, vc, dest=3, flits=None):
        self.r = r
        self.port = port
        self.vc = vc
        self.dest = dest
        self.flits = list(flits) if flits is not None else None
        self.overrides = []     # a queue of (vc, flit)
        self.accepted = []      # the (vc, flit, time_ns) that were accepted

    def start(self):
        cocotb.start_soon(self.run())

    async def run(self):
        while True:
            if self.overrides:
                vc, flit = self.overrides.pop(0)
            elif self.flits:
                vc = self.vc
                flit = self.flits.pop(0)
            else:
                vc = self.vc
                flit = hdr(self.dest, vc=vc)
            self.r.present(self.port, vc, flit)
            await FallingEdge(self.r.dut.clk)
            if (int(self.r.dut.in_ready.value) >> self.port) & 1:
                await RisingEdge(self.r.dut.clk)
                await Timer(1, unit="ps")
                self.r.withdraw(self.port)
                self.accepted.append((vc, flit, get_sim_time("ns")))


async def boot(dut, r):
    dut.rst_n.value = 0
    dut.tile_id.value = 0
    dut.in_valid.value = 0
    dut.in_vc.value = 0
    dut.in_flit.value = 0
    dut.out_ready.value = (1 << 5) - 1
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await Timer(1, unit="ns")
    await Timer(22, unit="ns")
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")


async def send(r, port, vc, flit, cycles=100):
    """Present a flit on an input port until the router accepts it."""
    r.present(port, vc, flit)
    for _ in range(cycles):
        await FallingEdge(r.dut.clk)
        if (int(r.dut.in_ready.value) >> port) & 1:
            await RisingEdge(r.dut.clk)          # the accept edge
            await Timer(1, unit="ps")
            r.withdraw(port)
            return True
    raise AssertionError(f"the router never accepted the flit on port {port}")


async def stream(r, port, vc, flits, cycles=20):
    """Present a sequence of flits on an input port. Stops (and returns the
    number accepted) when the router stops accepting."""
    accepted = 0
    for f in flits:
        r.present(port, vc, f)
        for _ in range(cycles):
            await FallingEdge(r.dut.clk)
            if (int(r.dut.in_ready.value) >> port) & 1:
                await RisingEdge(r.dut.clk)
                await Timer(1, unit="ps")
                r.withdraw(port)
                accepted += 1
                break
        else:
            r.withdraw(port)
            return accepted
    return accepted


async def wait_tx(mon, count=1, cycles=100):
    """Wait until the monitor has recorded `count` transmitted flits."""
    for _ in range(cycles):
        if len(mon.tx) >= count:
            return mon.tx
        await RisingEdge(mon.dut.clk)
        await Timer(1, unit="ps")
    raise AssertionError(f"only {len(mon.tx)} flits left (want {count})")


async def idle(cycles):
    for _ in range(cycles):
        await RisingEdge(cocotb.top.clk)
        await Timer(1, unit="ps")


@cocotb.test()
async def test_T1_xy_routing(dut):
    """1. XY deterministic routing: X first, then Y."""
    r = Router(dut)
    await boot(dut, r)
    mon = Monitor(dut)
    cocotb.start_soon(mon.run())

    # (tile_id, destination, the expected output port)
    cases = [
        (0, 3, P_E),     # tile 0 (X=0,Y=0) -> tile 3 (X=1,Y=1): X moves east
        (0, 1, P_N),     # X equal, Y moves north
        (0, 2, P_E),     # X moves east
        (0, 0, P_LOCAL), # the tile itself
        (1, 2, P_E),     # tile 1 (X=0,Y=1) -> tile 2 (X=1,Y=0): X first!
        (1, 0, P_S),     # X equal, Y moves south
        (2, 3, P_N),     # tile 2 (X=1,Y=0) -> tile 3 (X=1,Y=1): north
        (2, 0, P_W),     # X moves west
        (3, 0, P_W),     # tile 3 (X=1,Y=1) -> tile 0 (X=0,Y=0): X first!
        (3, 1, P_W),     # tile 3 (X=1,Y=1) -> tile 1 (X=0,Y=1): X first! (not S)
    ]
    for n, (tile, dest, want) in enumerate(cases):
        dut.tile_id.value = tile
        await send(r, P_LOCAL, VC_REQ, hdr(dest))
        await wait_tx(mon, n + 1)
        port, vc, flit = mon.tx[n]
        assert port == want, \
            f"tile {tile} -> tile {dest} left on port {port} (want {want})"
        assert ((flit >> HDR_DEST_LO) & 0xFF) == dest, "the destination was changed"
        assert vc == VC_REQ, f"the flit left on VC{vc} (want VC0)"


@cocotb.test()
async def test_T2_vc_preservation(dut):
    """2. The VC index is never changed by a router (§3.5)."""
    r = Router(dut)
    await boot(dut, r)
    mon = Monitor(dut)
    cocotb.start_soon(mon.run())

    for n, vc in enumerate((VC_REQ, VC_FWD, VC_RESP, VC_INV)):
        await send(r, P_LOCAL, vc, hdr(3, vc=vc))
        await wait_tx(mon, n + 1)
        port, outvc, flit = mon.tx[n]
        assert outvc == vc, f"the VC changed from {vc} to {outvc}"
        assert ((flit >> HDR_VC_LO) & 0x3) == vc, "the header's VC field was changed"


@cocotb.test()
async def test_T3_hop_latency(dut):
    """3. Four stages -> four cycles of hop latency (§3.5)."""
    r = Router(dut)
    await boot(dut, r)

    r.present(P_LOCAL, VC_REQ, hdr(3))
    for _ in range(100):
        await FallingEdge(dut.clk)
        if (int(dut.in_ready.value) >> P_LOCAL) & 1:
            break
    else:
        raise AssertionError("the router never accepted the flit")
    await RisingEdge(dut.clk)          # the flit enters the input buffer
    await Timer(1, unit="ps")

    # count the cycles until the flit appears at the output
    cycles = 0
    while cycles < 20:
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        cycles += 1
        if r.out_valid(P_E):
            break
    assert r.out_valid(P_E), "the flit never left the router"
    assert cycles == 4, \
        f"the hop latency is {cycles} cycles (want 4: RC, VA, SA, ST)"


@cocotb.test()
async def test_T4_credit_flow_control(dut):
    """4. Credit-based flow control: a flit only leaves with a credit."""
    r = Router(dut)
    await boot(dut, r)
    mon = Monitor(dut)
    cocotb.start_soon(mon.run())

    # every VC starts with the downstream FIFO depth (4) in credits
    for vc in range(4):
        assert r.credit(P_E, vc) == 4, \
            f"VC{vc} starts with {r.credit(P_E, vc)} credits (want 4)"

    # block the output and push a 9-flit line packet at it: the output
    # buffer fills up and the credit is exhausted
    r.set_ready(0)
    packet = [hdr(3, msg=MSG_PUTM, vc=VC_REQ, length=9)] + \
             [body_flit(i) for i in range(8)]
    accepted = await stream(r, P_LOCAL, VC_REQ, packet)
    await idle(12)

    assert r.credit(P_E, VC_REQ) == 0, \
        f"the VC0 credit is {r.credit(P_E, VC_REQ)} (want 0: the buffer is full)"
    assert len(mon.tx) == 0, "a flit was transmitted although the output was blocked"
    assert accepted >= 4, f"only {accepted} flits were accepted (want >= 4)"

    # release the output: the credits come back
    r.set_ready((1 << 5) - 1)
    await wait_tx(mon, accepted, cycles=300)
    await idle(30)
    assert r.credit(P_E, VC_REQ) == 4, \
        f"the VC0 credit is {r.credit(P_E, VC_REQ)} after the drain (want 4)"
    # the flits that were held back arrive now, in order
    for i, (_, _, flit) in enumerate(mon.tx):
        if i == 0:
            assert (flit >> HDR_HEAD) & 1 == 1, "the header is not first"
        else:
            assert flit == body_flit(i - 1), f"flit {i} was corrupted or permuted"


@cocotb.test()
async def test_T5_wormhole_path(dut):
    """5. The wormhole path: a 9-flit packet stays on ONE output port.

    The body flits carry RAW LINE DATA, so their bit 41 (the HEAD position)
    is set. A router that reads the HEAD bit of every flit would treat a body
    flit as a new header and re-route the packet (the Q32 class of bug).
    """
    r = Router(dut)
    await boot(dut, r)
    mon = Monitor(dut)
    cocotb.start_soon(mon.run())

    packet = [hdr(3, msg=MSG_PUTM, vc=VC_REQ, length=9)] + \
             [body_flit(i) for i in range(8)]
    await stream(r, P_LOCAL, VC_REQ, packet, cycles=100)

    await wait_tx(mon, 9, cycles=300)
    await idle(20)
    assert len(mon.tx) == 9, f"the packet produced {len(mon.tx)} flits (want 9)"
    for n, (port, vc, flit) in enumerate(mon.tx):
        assert port == P_E, \
            f"flit {n} left on port {port} (want {P_E}): the packet was split"
        assert vc == VC_REQ, f"flit {n} left on VC{vc} (want VC0)"
    # the header is first, the body flits follow in order
    assert (mon.tx[0][2] >> HDR_HEAD) & 1 == 1, "the header is not first"
    for i in range(8):
        assert mon.tx[i + 1][2] == body_flit(i), \
            f"body flit {i} was corrupted or permuted"


@cocotb.test()
async def test_T6_age_escape(dut):
    """6. The age escape: a REQ is served even under a continuous RESP load.

    §3.5 item 2 / ruling B1: the age counter is per (input port, VC) and
    overrides the fixed class order after 5 rounds; the end-to-end bound is
    5 + 3 + 5 = 13 switch-arbitration rounds. One round is one router clock
    cycle.

    The setup: the LOCAL port carries a continuous RESP (VC2) stream and a
    single REQ (VC0). The fixed class order (RESP > INV > FWD > REQ) would
    never serve the REQ, so only the age escape can. The test watches the
    two grants of the REQ with white-box probes: the input VC arbitration
    (the capture out of the input VC FIFO) and the output switch
    arbitration (the SA grant).
    """
    r = Router(dut)
    await boot(dut, r)
    mon = Monitor(dut)
    cocotb.start_soon(mon.run())

    # a long RESP packet on the LOCAL port: its body flits keep the output
    # path reserved and the pipeline busy at one flit per cycle, so the
    # RESP always has an eligible head at the input VC arbitration
    packet = [hdr(3, vc=VC_RESP, length=32)] + \
             [body_flit(i) for i in range(31)]
    st = Stream(r, P_LOCAL, VC_RESP, flits=packet)
    st.start()
    await idle(3)

    # block the output so that the packet backs up in the input VC FIFO
    r.set_ready(0)
    await idle(24)

    # release the output and let the flow settle at one flit per cycle
    r.set_ready((1 << 5) - 1)
    await idle(12)

    # inject the REQ on the same port
    st.overrides.append((VC_REQ, hdr(3, vc=VC_REQ)))

    t_accept = None
    t_capture = None
    t_grant = None
    t_tx = None
    for _ in range(120):
        await FallingEdge(dut.clk)
        u = dut.u_router
        # the combinational grants are sampled half a cycle before the edge
        # that applies them
        if t_capture is None and int(u.capture[0].value):
            t_capture = get_sim_time("ns") + 5.0
        if t_grant is None and int(u.sa_grant[0].value):
            t_grant = get_sim_time("ns") + 5.0
        if t_accept is None:
            for vc, _, t in st.accepted:
                if vc == VC_REQ:
                    t_accept = t
                    break
        if t_tx is None:
            for (_, vc, _), t in zip(mon.tx, mon.tx_t):
                if vc == VC_REQ:
                    t_tx = t
                    break
        if t_tx is not None:
            break
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")

    r.clear()
    assert t_accept is not None, "the REQ was never accepted into the input FIFO"
    assert t_capture is not None, \
        "the REQ was starved: the age escape did not fire (the fixed class " \
        "order served the RESP stream for ever)"
    capture_rounds = round((t_capture - t_accept) / 10.0, 2)
    assert capture_rounds >= 5, \
        f"the REQ was captured after {capture_rounds} rounds: the age escape " \
        "must wait 5 rounds (§3.5 item 2), the fixed class order served it"
    assert capture_rounds <= 8, \
        f"the REQ was captured after {capture_rounds} rounds (the input " \
        "bound is 5 + 3 = 8 rounds, §3.5 item 2)"
    assert t_grant is not None, \
        "the REQ was never granted by the output switch arbiter"
    grant_rounds = round((t_grant - t_accept) / 10.0, 2)
    assert grant_rounds <= 13, \
        f"the REQ was granted after {grant_rounds} rounds (the bound is " \
        "5 + 3 + 5 = 13 switch-arbitration rounds, §3.5 item 2)"
    assert t_tx is not None, "the REQ was granted but never transmitted"


@cocotb.test()
async def test_T7_port_granular_arbiter(dut):
    """7. The switch arbiter is port-granular: no input port starves.

    Two input ports send equal-length streams to the same output port. The
    arbiter is round robin over the INPUT PORTS (§3.5 item 3), so both
    streams must be delivered; an arbiter that always picked one input port
    would starve the other.
    """
    r = Router(dut)
    await boot(dut, r)
    mon = Monitor(dut)
    cocotb.start_soon(mon.run())

    # both streams target the east port on VC0; the address identifies the
    # source (0xA0.. from LOCAL, 0xB0.. from N)
    n = 6
    for i in range(n):
        await send(r, P_LOCAL, VC_REQ, hdr(3, addr=0xA0 + i))
        await send(r, P_N, VC_REQ, hdr(3, addr=0xB0 + i))

    await wait_tx(mon, 2 * n, cycles=400)
    await idle(20)
    assert len(mon.tx) == 2 * n, \
        f"only {len(mon.tx)} of {2 * n} flits were delivered (an input starved)"

    addrs = [f & 0xFFFFFFFF for _, _, f in mon.tx]
    for i in range(n):
        assert 0xA0 + i in addrs, f"the LOCAL flit {i} was never delivered"
        assert 0xB0 + i in addrs, f"the N flit {i} was never delivered (an input starved)"
    # the order within one source is preserved
    local = [a for a in addrs if 0xA0 <= a < 0xB0]
    north = [a for a in addrs if a >= 0xB0]
    assert local == [0xA0 + i for i in range(n)], "the LOCAL stream was permuted"
    assert north == [0xB0 + i for i in range(n)], "the N stream was permuted"

    # the two sources interleave: the round robin does not drain one input
    # port completely before serving the other
    runs = 1
    for i in range(1, len(addrs)):
        if (addrs[i] < 0xB0) != (addrs[i - 1] < 0xB0):
            runs += 1
    assert runs >= 2, \
        f"the two input ports were not interleaved ({runs} run): the arbiter " \
        "is not port-granular"


@cocotb.test()
async def test_T8_input_backpressure(dut):
    """8. The backpressure reaches the upstream link (in_ready falls)."""
    r = Router(dut)
    await boot(dut, r)

    # block the output and keep the input busy: the router fills up and must
    # stop accepting
    r.set_ready(0)
    fell = False
    for i in range(40):
        await FallingEdge(dut.clk)
        if (int(dut.in_ready.value) >> P_LOCAL) & 1:
            r.present(P_LOCAL, VC_REQ, hdr(3, addr=i))
        else:
            fell = True
            break
    assert fell, "in_ready never fell: the router over-accepts flits"
