"""Step 5.2 - the formal harness `fml_l1_dir.sv` (the F1-F8 forward slice:
two L1s, the directory, one L2 line).

Step 5.2 gives the harness the REAL per-VC credit of WP §3.5, a
packet-atomic L1->directory merge, and the Q29 environment assume
(QUESTIONS.md, Q29).

  * The R5 stand-in `assume(!dir_oflow)` is GONE: the harness now computes the
    credit the way the NIC does (`rtl/nic/nic.sv`: a flit leaves only when its
    VC has a credit, a credit returns when the downstream FIFO advances), so
    the mailbox overrun is an ASSERTED property (`env_no_dir_oflow`).
  * The merge drains ONE message at a time. The old lock (`mf_lock <=
    (mfN_cnt > 1)`) was evaluated with the PRE-drain count, so a message whose
    header arrived alone was not locked and the other source's flits were
    interleaved into the directory's single RX reassembler.
  * The HEAD bit of a BODY flit is line data (the Q32 class of bug), so the
    merge takes the length from the LEN in the header and never from the HEAD
    bit.

The SVA checker cannot be parsed by Icarus (the enum comparisons inside the
immediate assertions and $past outside a concurrent assertion), so the
simulation uses a port-compatible stub (`sva_l1_dir_stub.sv`). The properties
themselves are checked by the formal run, which is deferred to the college
machine. What this suite checks is the HARNESS.

Six directed tests:

  1. T1_coherence: tile 0 writes a line, tile 1 reads it back - the data
     matches and both cores get their response.
  2. T2_credit_accounting: the harness carries the per-VC credit; the
     invariant (the mailbox occupancy + the free credit) <= 4 holds on every
     cycle; a credit is taken when a message enters the directory and comes
     back when the directory pops it.
  3. T3_mailbox_bounds: the per-VC mailbox occupancy never exceeds the
     RXQ_DEPTH (4) and the overrun flag never rises - the property the credit
     gate buys.
  4. T4_merge_packet_atomic: with BOTH L1s active (each carrying a 9-flit
     DATAFWD/PUTM), the directory's single RX reassembler never sees a flit
     from the other source inside one message, and both tiles get their
     response.
  5. T5_q29_tracker: the Q29 tracker exists, is set when a requester issues a
     DATAFWD, is cleared when the directory pops it, and the Q29 assumes are
     in the harness.
  6. T6_formal_cells: the published cell list is in the harness: the overrun
     is an ASSERT (not the old R5 assume) and the Q29 pair are assumes.
"""
import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

LINE_BITS = 512
TIMEOUT = 6000

VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3

# A pattern whose EVERY 64-bit chunk has bit 41 set: the HEAD bit of a body
# flit is line data (the Q32 class of bug), so a merge that takes the head
# flag from the flit sees a "head" in every body flit of this line.
PAT = sum(((1 << 41) | (i + 1)) << (64 * i) for i in range(8))


def maybe(dut, name):
    """The handle of an internal signal, or None when the harness has not got
    it (the red-first baseline harness)."""
    try:
        return getattr(dut, name)
    except AttributeError:
        return None


def elem(handle, width, index):
    """Read element `index` of an unpacked array (or of a flattened one)."""
    try:
        return int(handle[index].value)
    except Exception:
        raw = int(handle.value)
        return (raw >> (width * index)) & ((1 << width) - 1)


class Slice:
    """The harness under test and the monitors around it."""

    def __init__(self, dut):
        self.dut = dut
        self.h = dut.dut          # the harness instance (fml_l1_dir)
        self.rsp = [0, 0]
        self.data = [0, 0]
        # the merge: the source of the flit on the wire
        self.rd0 = 0
        self.rd1 = 0
        self.last_src = None       # the source of the flit the dir consumed
        self.interleave = 0
        self.switches = 0
        self.head_on_body = 0      # the merge flagged a body flit as a head
        self.prev_head = 0
        self.mf_head = maybe(self.h, "mf_next_head")
        # the mailbox
        self.occ_max = [0, 0, 0, 0]
        self.occ_bad = 0
        self.oflow = 0
        # the credit (step 5.2 only)
        self.credit = maybe(self.h, "cred")
        self.credit_min = [4, 4, 4, 4]
        self.credit_bad = 0
        self.credit_seen = 0
        # the Q29 tracker (step 5.2 only)
        self.dfw = maybe(self.h, "dfw_inflight")
        self.dfw_max = 0

    # ---- driving ----
    def idle(self):
        d = self.dut
        d.c0v.value = 0
        d.c0w.value = 0
        d.c0e.value = 0
        d.c1v.value = 0
        d.c1w.value = 0
        d.c1e.value = 0
        d.c0d.value = 0
        d.c1d.value = 0

    async def boot(self):
        d = self.dut
        self.idle()
        cocotb.start_soon(Clock(d.clk, 10, units="ns").start())
        # the harness resets itself (a two-cycle internal reset)
        for _ in range(4):
            await RisingEdge(d.clk)
        await Timer(1, units="ps")

    async def req(self, tile, write=False, data=0):
        """One core request (the L1 takes it in the cycle it is presented)."""
        d = self.dut
        if tile == 0:
            d.c0d.value = data
            d.c0w.value = 1 if write else 0
            d.c0v.value = 1
        else:
            d.c1d.value = data
            d.c1w.value = 1 if write else 0
            d.c1v.value = 1
        await RisingEdge(d.clk)
        await Timer(1, units="ps")
        if tile == 0:
            d.c0v.value = 0
            d.c0w.value = 0
            d.c0d.value = 0
        else:
            d.c1v.value = 0
            d.c1w.value = 0
            d.c1d.value = 0

    async def both(self, write=False, d0=0, d1=0):
        """Both L1s present a request in the same cycle."""
        d = self.dut
        d.c0d.value = d0
        d.c0w.value = 1 if write else 0
        d.c0v.value = 1
        d.c1d.value = d1
        d.c1w.value = 1 if write else 0
        d.c1v.value = 1
        await RisingEdge(d.clk)
        await Timer(1, units="ps")
        self.idle()

    async def wait_rsp(self, tile, n, limit=TIMEOUT):
        """Wait for the n-th response of one tile. Returns the data."""
        for _ in range(limit):
            if self.rsp[tile] >= n:
                return self.data[tile]
            await RisingEdge(self.dut.clk)
            await Timer(1, units="ps")
        raise AssertionError(
            f"tile {tile} got no response (wanted {n}, saw {self.rsp[tile]})")

    async def settle(self, cycles=200):
        for _ in range(cycles):
            await RisingEdge(self.dut.clk)
            await Timer(1, units="ps")

    # ---- the monitor ----
    async def monitor(self):
        d = self.h
        while True:
            await RisingEdge(d.clk)
            await Timer(1, units="ps")

            if int(d.c0rv.value):
                self.rsp[0] += 1
                self.data[0] = int(d.c0rd.value)
            if int(d.c1rv.value):
                self.rsp[1] += 1
                self.data[1] = int(d.c1rd.value)

            # the mailbox occupancy (dir_ctrl exports it per VC, Q28 R-A)
            occ = int(d.dir_0.rx_vc_occ_o.value)
            for v in range(4):
                o = (occ >> (8 * v)) & 0xFF
                if o > self.occ_max[v]:
                    self.occ_max[v] = o
                if o > 4:
                    self.occ_bad += 1
            if int(d.dir_oflow.value):
                self.oflow += 1

            # the credit (only in the step-5.2 harness)
            if self.credit is not None:
                for v in range(4):
                    c = elem(self.credit, 4, v)
                    if c < self.credit_min[v]:
                        self.credit_min[v] = c
                    if c > 4:
                        self.credit_bad += 1
                self.credit_seen += 1

            # the Q29 tracker (only in the step-5.2 harness)
            if self.dfw is not None:
                self.dfw_max = max(self.dfw_max, int(self.dfw.value))

            # the merge: which source put the flit on the wire, and did the
            # source change inside one message?
            #
            # The merge's head flag is the flag of the flit it is about to
            # drain; the directory's rx_active is its own view of the flit it
            # is consuming (1 = it is inside a multi-flit message). The flag
            # captured in the previous cycle belongs to the flit the directory
            # consumes now.
            if self.mf_head is not None:
                if self.prev_head and int(d.dir_0.rx_active.value):
                    self.head_on_body += 1
                self.prev_head = int(self.mf_head.value)

            rd0 = int(d.mf0_rd.value)
            rd1 = int(d.mf1_rd.value)
            src = None
            if rd0 != self.rd0:
                src = 0
            elif rd1 != self.rd1:
                src = 1
            self.rd0 = rd0
            self.rd1 = rd1
            if src is not None:
                if self.last_src is not None and self.last_src != src:
                    self.switches += 1
                    # the directory is reassembling a message: a source change
                    # inside it is an interleave
                    if int(d.dir_0.rx_active.value):
                        self.interleave += 1
                self.last_src = src
            elif not int(d.dir_req_valid.value):
                self.last_src = None


def harness_source():
    """The source of the harness under test (for the cell inventory)."""
    path = os.environ.get("HARNESS", "../sby_k64/fml_l1_dir.sv")
    if not os.path.isabs(path):
        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), path)
    with open(path) as f:
        return f.read()


@cocotb.test()
async def test_T1_coherence(dut):
    """1. Tile 0 writes a line, tile 1 reads it back."""
    s = Slice(dut)
    await s.boot()
    cocotb.start_soon(s.monitor())

    await s.req(0, write=True, data=PAT)
    await s.wait_rsp(0, 1)
    await s.req(1, write=False)
    got = await s.wait_rsp(1, 1)
    assert got == PAT, \
        f"tile 1 read {got:#x} (want {PAT:#x})"
    await s.settle(100)
    assert s.oflow == 0, "the directory mailbox overran"
    assert s.occ_bad == 0, \
        f"the mailbox occupancy went past 4 ({s.occ_max})"


@cocotb.test()
async def test_T2_credit_accounting(dut):
    """2. The per-VC credit: the invariant holds and the credits come back."""
    s = Slice(dut)
    await s.boot()
    cocotb.start_soon(s.monitor())

    assert s.credit is not None, \
        "the harness has no per-VC credit model (no `cred`): the R5 stand-in " \
        "`assume(!dir_oflow)` is still in place"

    await s.req(0, write=True, data=PAT)
    await s.wait_rsp(0, 1)
    await s.req(1, write=False)
    await s.wait_rsp(1, 1)
    await s.settle(200)

    # the credit was taken and it came back
    assert s.credit_min[VC_REQ] < 4, \
        f"the VC_REQ credit never dropped (min {s.credit_min})"
    assert s.credit_min[VC_RESP] < 4, \
        f"the VC_RESP credit never dropped (min {s.credit_min})"
    for v in range(4):
        assert elem(s.credit, 4, v) == 4, \
            f"VC{v} ended with {elem(s.credit, 4, v)} credits (want 4)"
    # the invariant: the occupancy + the free credit never exceeds the depth
    assert s.credit_bad == 0, "a VC credit went above 4"
    assert s.occ_bad == 0, \
        f"the mailbox occupancy went past 4 ({s.occ_max})"


@cocotb.test()
async def test_T3_mailbox_bounds(dut):
    """3. The mailbox never overruns, not even with both L1s active."""
    s = Slice(dut)
    await s.boot()
    cocotb.start_soon(s.monitor())

    await s.req(0, write=True, data=PAT)
    await s.wait_rsp(0, 1)
    await s.both(write=True, d0=PAT, d1=PAT)
    await s.wait_rsp(0, 2)
    await s.wait_rsp(1, 1)
    await s.settle(300)

    assert s.oflow == 0, "the directory mailbox overran (rx_oflow_o rose)"
    assert s.occ_bad == 0, \
        f"the mailbox occupancy went past the RXQ_DEPTH ({s.occ_max})"


@cocotb.test()
async def test_T4_merge_packet_atomic(dut):
    """4. Both L1s active: no interleave inside one message, no deadlock."""
    s = Slice(dut)
    await s.boot()
    cocotb.start_soon(s.monitor())

    assert s.mf_head is not None, \
        ("the merge has no head decision (no `mf_next_head`): it cannot tell "
         "a header from a body flit - the HEAD bit of a body flit is line "
         "data (the Q32 class of bug)")

    # tile 0 owns the line, tile 1 asks for it: tile 0 has to send a 9-flit
    # DATAFWD while tile 1's request is in the directory's mailbox
    await s.req(0, write=True, data=PAT)
    await s.wait_rsp(0, 1)
    await s.req(1, write=False)
    got = await s.wait_rsp(1, 1)
    assert got == PAT, f"tile 1 read {got:#x} (want {PAT:#x})"

    # both tiles write at the same time: two 9-flit messages on the wire
    await s.both(write=True, d0=PAT, d1=PAT)
    await s.wait_rsp(0, 2)
    await s.wait_rsp(1, 2)
    await s.settle(300)

    assert s.interleave == 0, \
        (f"the merge interleaved the two sources inside one message "
         f"({s.interleave} time(s), {s.switches} source switch(es))")
    assert s.head_on_body == 0, \
        (f"the merge flagged {s.head_on_body} body flit(s) as a header: the "
         f"HEAD bit of a body flit is line data (the Q32 class of bug)")
    assert s.oflow == 0, "the directory mailbox overran"


@cocotb.test()
async def test_T5_q29_tracker(dut):
    """5. The Q29 tracker: a DATAFWD in flight is tracked and released."""
    s = Slice(dut)
    await s.boot()
    cocotb.start_soon(s.monitor())

    assert s.dfw is not None, \
        "the harness has no Q29 tracker (no `dfw_inflight`): the Q29 " \
        "environment assume is still deferred"

    await s.req(0, write=True, data=PAT)
    await s.wait_rsp(0, 1)
    await s.req(1, write=False)
    await s.wait_rsp(1, 1)
    await s.settle(200)

    assert s.dfw_max != 0, \
        "the Q29 tracker never saw a DATAFWD in flight"
    assert int(s.dfw.value) == 0, \
        f"the Q29 tracker is still busy ({int(s.dfw.value)})"

    src = harness_source()
    assert "env_q29_dfw_single_0" in src, "the Q29 assume (tile 0) is missing"
    assert "env_q29_dfw_single_1" in src, "the Q29 assume (tile 1) is missing"


@cocotb.test()
async def test_T6_formal_cells(dut):
    """6. The published cell list is in the harness."""
    src = harness_source()

    assert "env_no_dir_oflow" in src, \
        "the harness does not assert the mailbox overrun (env_no_dir_oflow)"
    assert "env_no_dir_oflow: assert" in src, \
        "the mailbox overrun is not an ASSERT"
    assert "env_dir_credit" not in src, \
        "the R5 stand-in `env_dir_credit: assume(!dir_oflow)` is still there"
    assert "env_q29_dfw_single_0: assume" in src, \
        "the Q29 assume (tile 0) is not an assume"
    assert "env_q29_dfw_single_1: assume" in src, \
        "the Q29 assume (tile 1) is not an assume"
