"""Step 4.1 — the RTL NIC: packetisation, VC assignment, credits, reassembly.

Six directed tests against the real rtl/nic/nic.sv:

  1. packetisation: a control GETS is ONE flit (HEAD=TAIL=1, LEN=1); a
     cache-line PUTM is NINE flits (header + 8 pure-payload body flits, the
     first body flit carrying data[63:0] ... the eighth data[511:448])
  2. VC by class: GETS -> VC0 (REQ), FWD_GETS -> VC1 (FWD), DATA -> VC2
     (RESP), INV -> VC3 (INV). The VC index is the class, not the priority
     order (WP §3.5)
  3. credit decrement: a 9-flit PUTM drains credit_o[VC0] from 4 to 0 and the
     TX then stalls
  4. credit stall: with credit_o[VC0] == 0 nothing is transmitted; one
     credit-return pulse releases exactly ONE flit
  5. a body flit whose payload bits (incl. bit 41, the HEAD position) are set
     does not confuse the reassembler: a valid 9-flit DATA is delivered and
     len_mismatch_o stays 0 (the Q32 re-check at the NIC boundary)
  6. a real length mismatch (MSG=DATA with LEN=5) sets the sticky
     len_mismatch_o and the packet is NOT delivered

Sampling convention: the monitor samples at the FALLING edge. The registered
outputs are stable for the whole cycle and the transfer they describe happens
at the next rising edge; sampling after the rising edge would miss the last
flit of a packet (the FIFO empties at that edge).
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer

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
MSG_UNBLOCK, MSG_INV, MSG_INVACK, MSG_DATA = 4, 5, 6, 7
MSG_FWD_GETS, MSG_FWD_GETM, MSG_DATAFWD, MSG_PUTACK = 8, 9, 10, 11

VC_REQ, VC_FWD, VC_RESP, VC_INV = 0, 1, 2, 3

MASK64 = (1 << 64) - 1
TILE_ID = 1          # the NIC under test identifies as tile 1


# the frozen tile_pkg helpers, mirrored here so the test states its own
# expectation instead of trusting the DUT
def msg_to_vc(m):
    if m in (0, 1, 2, 3, 12):
        return VC_REQ
    if m in (8, 9):
        return VC_FWD
    if m in (4, 6, 7, 10, 11, 13):
        return VC_RESP
    if m == 5:
        return VC_INV
    return VC_REQ


def msg_to_len(m):
    return 9 if m in (3, 7, 10, 12) else 1


def credits(dut):
    """The four per-VC credit counters (credit_o is packed: VC0 = low nibble)."""
    v = int(dut.credit_o.value)
    return [(v >> (4 * i)) & 0xF for i in range(4)]


def line_data(bit41=False):
    """A 512-bit line whose eight 64-bit words are all DIFFERENT, so a
    permuted body-flit order cannot pass unnoticed. With bit41 the payload
    also sets bit 41 of every word — the bit position of the HEAD field."""
    data = 0
    for i in range(8):
        word = ((0x0123456789ABCDEF * (i + 1)) & MASK64)
        if bit41:
            word |= 1 << 41
        data |= word << (64 * i)
    return data


class Tap:
    """Records the transmitted flits and the delivered messages."""

    def __init__(self, dut):
        self.dut = dut
        self.tx = []      # (vc, flit)
        self.msg = []     # delivered messages

    async def run(self):
        while True:
            await FallingEdge(self.dut.clk)
            d = self.dut
            if int(d.tx_valid.value) and int(d.tx_ready.value):
                self.tx.append((int(d.tx_vc.value), int(d.tx_flit.value)))
            if int(d.msg_valid.value):
                self.msg.append(dict(
                    msg=int(d.msg_msg.value),
                    src=int(d.msg_src.value),
                    addr=int(d.msg_addr.value),
                    data=int(d.msg_data.value),
                    we=int(d.msg_we.value),
                    excl=int(d.msg_excl.value)))


async def boot(dut, tap):
    dut.rst_n.value = 0
    dut.tile_id.value = TILE_ID
    dut.in_valid.value = 0
    dut.in_msg.value = 0
    dut.in_dst.value = 0
    dut.in_addr.value = 0
    dut.in_data.value = 0
    dut.in_we.value = 0
    dut.in_excl.value = 0
    dut.tx_ready.value = 1
    dut.credit_ret.value = 0
    dut.rx_valid.value = 0
    dut.rx_flit.value = 0
    dut.rx_vc.value = 0
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await Timer(1, unit="ns")
    await Timer(22, unit="ns")
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")
    cocotb.start_soon(tap.run())


async def wait_until(dut, pred, cycles=200):
    for _ in range(cycles):
        if pred():
            return True
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
    return bool(pred())


async def send_msg(dut, msg, dst=0, addr=0, data=0, we=0, excl=0):
    """Present a message on the NIC's message input until it is accepted."""
    dut.in_msg.value = msg
    dut.in_dst.value = dst
    dut.in_addr.value = addr
    dut.in_data.value = data
    dut.in_we.value = we
    dut.in_excl.value = excl
    dut.in_valid.value = 1
    for _ in range(200):
        await FallingEdge(dut.clk)
        if int(dut.in_ready.value):
            await RisingEdge(dut.clk)          # the accept edge
            await Timer(1, unit="ps")
            dut.in_valid.value = 0
            return
    raise AssertionError("the NIC never accepted the message")


async def inject_packet(dut, msg, addr=0, data=0, we=0, excl=0, dst=0, src=0,
                        vc=None, length=None):
    """Inject a packet on the NIC's RX port: one head flit + body flits."""
    vc = msg_to_vc(msg) if vc is None else vc
    length = msg_to_len(msg) if length is None else length
    head = (((dst & 0xFF) << HDR_DEST_LO)
            | ((src & 0xFF) << HDR_SRC_LO)
            | ((msg & 0xF) << HDR_MSG_LO)
            | ((vc & 0x3) << HDR_VC_LO)
            | (1 << HDR_HEAD)
            | ((1 if length == 1 else 0) << HDR_TAIL)
            | ((we & 1) << HDR_WE)
            | ((excl & 1) << HDR_EXCL)
            | ((length & 0x3F) << HDR_LEN_LO)
            | (addr & 0xFFFFFFFF))
    dut.rx_flit.value = head
    dut.rx_vc.value = vc
    dut.rx_valid.value = 1
    await RisingEdge(dut.clk)                   # the head is accepted
    await Timer(1, unit="ps")
    assert int(dut.rx_ready.value) == 1, "the NIC's RX FIFO was full"
    for i in range(length - 1):
        dut.rx_flit.value = (data >> (64 * i)) & MASK64
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        assert int(dut.rx_ready.value) == 1, "the NIC's RX FIFO was full"
    dut.rx_valid.value = 0


@cocotb.test()
async def test_packetisation_control_and_cache_line(dut):
    """1. packetisation: GETS -> one flit; PUTM -> nine flits."""
    tap = Tap(dut)
    await boot(dut, tap)

    # ---- (a) the control message: exactly ONE flit ----
    await send_msg(dut, MSG_GETS, dst=2, addr=0x40)
    assert await wait_until(dut, lambda: len(tap.tx) == 1), \
        "the GETS was not transmitted"
    await Timer(50, unit="ns")
    assert len(tap.tx) == 1, \
        f"the GETS produced {len(tap.tx)} flits (want exactly 1)"
    vc, f = tap.tx[0]
    assert vc == VC_REQ, f"the GETS went out on VC{vc} (want VC0)"
    assert (f >> HDR_HEAD) & 1 == 1, "the GETS head bit is not set"
    assert (f >> HDR_TAIL) & 1 == 1, "the single-flit GETS has no tail bit"
    assert ((f >> HDR_LEN_LO) & 0x3F) == 1, "the GETS length is not 1"
    assert ((f >> HDR_MSG_LO) & 0xF) == MSG_GETS, "the GETS message type is wrong"
    assert ((f >> HDR_VC_LO) & 0x3) == VC_REQ, "the GETS VC field is wrong"
    assert ((f >> HDR_DEST_LO) & 0xFF) == 2, "the GETS destination is wrong"
    assert ((f >> HDR_SRC_LO) & 0xFF) == TILE_ID, "the GETS source is wrong"
    assert (f & 0xFFFFFFFF) == 0x40, "the GETS address is wrong"

    # ---- (b) the cache-line message: exactly NINE flits ----
    data = line_data()
    dut.credit_ret.value = 1 << VC_REQ      # keep the credits flowing
    await send_msg(dut, MSG_PUTM, dst=3, addr=0x1000, data=data, we=1, excl=0)
    assert await wait_until(dut, lambda: len(tap.tx) == 10), \
        f"only {len(tap.tx)} flits left (want 1 + 9)"
    await Timer(50, unit="ns")
    assert len(tap.tx) == 10, \
        f"the PUTM produced {len(tap.tx) - 1} flits (want exactly 9)"
    dut.credit_ret.value = 0

    flits = tap.tx[1:]
    for v, _ in flits:
        assert v == VC_REQ, f"a PUTM flit went out on VC{v} (want VC0)"
    hdr = flits[0][1]
    assert (hdr >> HDR_HEAD) & 1 == 1, "the PUTM head bit is not set"
    assert (hdr >> HDR_TAIL) & 1 == 0, "the multi-flit PUTM has a tail bit"
    assert ((hdr >> HDR_LEN_LO) & 0x3F) == 9, "the PUTM length is not 9"
    assert ((hdr >> HDR_MSG_LO) & 0xF) == MSG_PUTM, "the PUTM message type is wrong"
    assert ((hdr >> HDR_VC_LO) & 0x3) == VC_REQ, "the PUTM VC field is wrong"
    assert (hdr >> HDR_WE) & 1 == 1, "the PUTM write-enable bit is not set"
    assert ((hdr >> HDR_DEST_LO) & 0xFF) == 3, "the PUTM destination is wrong"
    assert ((hdr >> HDR_SRC_LO) & 0xFF) == TILE_ID, "the PUTM source is wrong"
    assert (hdr & 0xFFFFFFFF) == 0x1000, "the PUTM address is wrong"
    for i in range(8):
        body = flits[i + 1][1]
        assert body == ((data >> (64 * i)) & MASK64), \
            f"body flit {i + 1} does not carry data[{64 * i + 63}:{64 * i}]"


@cocotb.test()
async def test_vc_by_message_class(dut):
    """2. the VC index is the message class: REQ/FWD/RESP/INV = 0/1/2/3."""
    tap = Tap(dut)
    await boot(dut, tap)

    cases = [(MSG_GETS, VC_REQ, 1), (MSG_FWD_GETS, VC_FWD, 1),
             (MSG_DATA, VC_RESP, 9), (MSG_INV, VC_INV, 1)]
    n = 0
    for msg, vc, nflits in cases:
        dut.credit_ret.value = 1 << vc         # let the whole packet leave
        await send_msg(dut, msg, dst=1, addr=0x40)
        n += nflits
        assert await wait_until(dut, lambda n=n: len(tap.tx) == n), \
            f"MSG {msg} did not put {nflits} flit(s) on the wire"
        for v, _ in tap.tx[n - nflits:]:
            assert v == vc, \
                f"MSG {msg} went out on VC{v} (want VC{vc})"
        # the VC field IN the header must carry the class too (§3.8: the VC
        # field is a checked field, so the NIC must set it correctly)
        hdr = tap.tx[n - nflits][1]
        assert ((hdr >> HDR_VC_LO) & 0x3) == vc, \
            f"MSG {msg} has VC field {((hdr >> HDR_VC_LO) & 0x3)} in its header " \
            f"(want {vc})"
    dut.credit_ret.value = 0


@cocotb.test()
async def test_credit_decrement_and_stall(dut):
    """3. a 9-flit PUTM drains credit_o[VC0] from 4 to 0, then the TX stalls."""
    tap = Tap(dut)
    await boot(dut, tap)

    assert credits(dut)[VC_REQ] == 4, \
        f"the VC0 credit starts at {credits(dut)[VC_REQ]} (want 4)"
    await send_msg(dut, MSG_PUTM, dst=1, addr=0x80, data=0, we=1)
    assert await wait_until(dut, lambda: len(tap.tx) == 4), \
        f"only {len(tap.tx)} flits left (want 4)"
    assert credits(dut)[VC_REQ] == 0, \
        f"the VC0 credit is {credits(dut)[VC_REQ]} after 4 flits (want 0)"
    await Timer(50, unit="ns")
    assert len(tap.tx) == 4, \
        f"{len(tap.tx)} flits left although the VC0 credit is 0"
    assert int(dut.tx_valid.value) == 0, \
        "the NIC offered a flit with a zero credit"


@cocotb.test()
async def test_credit_stall_and_single_return(dut):
    """4. no credit, no flit; one credit-return pulse releases exactly one."""
    tap = Tap(dut)
    await boot(dut, tap)

    await send_msg(dut, MSG_PUTM, dst=1, addr=0x80, data=0, we=1)
    assert await wait_until(dut, lambda: len(tap.tx) == 4), \
        f"only {len(tap.tx)} flits left (want 4)"
    assert credits(dut)[VC_REQ] == 0, "the VC0 credit is not 0"

    # no credit, no transmission
    await Timer(50, unit="ns")
    assert len(tap.tx) == 4, "a flit left with a zero credit"
    assert int(dut.tx_valid.value) == 0, "a flit was offered with a zero credit"

    # one credit returns: exactly ONE flit may leave, the credit is 0 again
    n = len(tap.tx)
    dut.credit_ret.value = 1 << VC_REQ
    await RisingEdge(dut.clk)                  # the credit is sampled here
    await Timer(1, unit="ps")
    dut.credit_ret.value = 0
    assert await wait_until(dut, lambda: len(tap.tx) == n + 1), \
        "the returned credit did not release a flit"
    assert credits(dut)[VC_REQ] == 0, \
        f"the VC0 credit is {credits(dut)[VC_REQ]} after the flit (want 0)"
    await Timer(50, unit="ns")
    assert len(tap.tx) == n + 1, \
        f"{len(tap.tx) - n} flits left on one returned credit (want 1)"
    assert credits(dut)[VC_REQ] == 0, "the VC0 credit did not stay at 0"


@cocotb.test()
async def test_rx_line_packet_with_body_bits_set(dut):
    """5. a body flit with bit 41 set does not look like a header."""
    tap = Tap(dut)
    await boot(dut, tap)

    data = line_data(bit41=True)   # every payload bit 41 is set
    await inject_packet(dut, MSG_DATA, addr=0x2000, data=data, we=0, excl=1,
                        src=3)
    assert await wait_until(dut, lambda: len(tap.msg) == 1), \
        "the valid DATA packet was not delivered"
    m = tap.msg[0]
    assert m["msg"] == MSG_DATA, f"the delivered message is {m['msg']}"
    assert m["src"] == 3, f"the delivered source is {m['src']}"
    assert m["addr"] == 0x2000, f"the delivered address is {m['addr']:#x}"
    assert m["data"] == data, "the delivered line is not the injected line"
    assert m["we"] == 0, "the delivered write-enable bit is wrong"
    assert m["excl"] == 1, "the delivered exclusive bit is wrong"
    assert int(dut.len_mismatch_o.value) == 0, \
        "a valid 9-flit DATA tripped the length check"
    assert int(dut.vc_mismatch_o.value) == 0, \
        "a valid 9-flit DATA tripped the VC check"


@cocotb.test()
async def test_rx_length_mismatch_is_dropped(dut):
    """6. MSG=DATA with LEN=5 is flagged and dropped."""
    tap = Tap(dut)
    await boot(dut, tap)

    await inject_packet(dut, MSG_DATA, addr=0x2000, data=0x1234, length=5)
    assert await wait_until(dut, lambda: int(dut.len_mismatch_o.value) == 1), \
        "the length mismatch was not flagged"
    await Timer(50, unit="ns")
    assert len(tap.msg) == 0, "the bad packet was delivered to the tile"
    assert int(dut.vc_mismatch_o.value) == 0, \
        "the length mismatch was reported as a VC mismatch"
