"""Step 6.1 - the ZedBoard wrapper's directed tests (3 tests).

The wrapper (rtl/mesh/fpga_top.sv) is the FPGA build of the 2x2 mesh: the
board's clock and reset button in, the four user LEDs out, the mesh and the
BRAM main memories inside, and an on-chip self-test stimulus that drives
tile 0's core port (the board has no CPU - the WP leaves the JTAG bridge as
future scope, §6.1).

  T1_reset_button   the reset button: the assert is asynchronous, the release
                    is synchronous (two clock edges).
  T2_led_status     the LEDs: the self-test passed, the configuration is
                    legal, the heartbeat runs.
  T3_end_to_end     the self-test really went through the tile and the BRAM
                    main memory (the core requests, the memory channel, the
                    data checks, the L1's state).
  T4_fpga_mem       the BRAM main memory itself: the write path, the read
                    path, the zero line and the window (the mesh only reads
                    the main memory, so it is driven directly).
  T5_dma_config     the DMA configuration: the 2x2 build has the DMA off and
                    the tripwire is quiet; the misuse (DMA_EN=1) fires it.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer

LED_HEARTBEAT = 0
LED_PASS = 1
LED_FAIL = 2
LED_CFG = 3

D_IDLE, D_WR_REQ, D_WR_WAIT, D_RD1_REQ, D_RD1_WAIT, D_RD2_REQ, D_RD2_WAIT, D_DONE = range(8)

L1_I, L1_S, L1_E, L1_M = 0, 1, 2, 3

# the self-test's two lines and its pattern - spelled out HERE, independently
# of the wrapper's own localparams (the test must not trust the DUT's copy)
ADDR_A = 0x40
ADDR_B = 0x80
PATTERN = int.from_bytes(
    bytes.fromhex("A5A55A5A12345678") * 8, "big")   # 512 bits


def maybe(dut, path):
    """The handle of an internal signal, or None (the red-first baseline)."""
    obj = dut
    for part in path.split("."):
        try:
            obj = getattr(obj, part)
        except AttributeError:
            return None
    return obj


class Board:
    """The wrapper's handles and the counters the monitor keeps."""

    def __init__(self, dut):
        self.dut = dut
        self.state = maybe(dut, "u_dut.demo_state")
        self.done = maybe(dut, "u_dut.demo_done")
        self.chk_data = maybe(dut, "u_dut.chk_data")
        self.chk_miss = maybe(dut, "u_dut.chk_miss")
        self.rst_n = maybe(dut, "u_dut.rst_n")
        self.hb = maybe(dut, "u_dut.hb_cnt")
        self.mesi = maybe(dut, "u_dut.mesi_state")
        self.mem_rd = maybe(dut, "u_dut.mem_rd")
        self.mem_wr = maybe(dut, "u_dut.mem_wr")
        self.mem_addr = maybe(dut, "u_dut.mem_addr")
        self.mem_wdata = maybe(dut, "u_dut.mem_wdata")
        self.core_req_valid = maybe(dut, "u_dut.core_req_valid")
        self.core_rsp_valid = maybe(dut, "u_dut.core_rsp_valid")
        self.core_rsp_rdata = maybe(dut, "u_dut.core_rsp_rdata")
        self.mem_reads = 0
        self.core_reqs = 0
        self.responses = []       # the data of every core response
        self.mem_writes = []      # (address, data) of every main-memory write

    async def monitor(self):
        """Count the core requests and the memory reads."""
        while True:
            await FallingEdge(self.dut.clk)
            if self.mem_rd is not None:
                self.mem_reads += bin(int(self.mem_rd.value)).count("1")
            if self.core_req_valid is not None:
                self.core_reqs += bin(int(self.core_req_valid.value)).count("1")
            # the core responses of tile 0, with the data they carry
            if self.core_rsp_valid is not None and \
                    int(self.core_rsp_valid.value) & 1:
                self.responses.append(int(self.core_rsp_rdata.value))
            # the main-memory writes of tile 0
            if self.mem_wr is not None and int(self.mem_wr.value) & 1:
                self.mem_writes.append((int(self.mem_addr.value),
                                        int(self.mem_wdata.value)))

    async def boot(self):
        """Press the button, release it, let the design come out of reset."""
        self.dut.reset_btn.value = 0
        await Timer(1, unit="ns")
        self.dut.reset_btn.value = 1
        # the release is synchronous: two clock edges
        for _ in range(2):
            await RisingEdge(self.dut.clk)
        await Timer(1, unit="ps")

    async def wait_done(self, cycles=4000):
        """Wait for the self-test to finish (and for the result to be latched)."""
        for _ in range(cycles):
            if self.done is not None and int(self.done.value) == 1:
                return True
            if self.done is None and self.state is not None and \
                    int(self.state.value) == D_DONE:
                # the baseline has no `demo_done`: the state is the evidence
                await RisingEdge(self.dut.clk)
                await Timer(1, unit="ps")
                return True
            await RisingEdge(self.dut.clk)
            await Timer(1, unit="ps")
        return False


@cocotb.test()
async def test_T1_reset_button(dut):
    """1. The reset button: the assert is asynchronous, the release is
    synchronous (the wrapper has a reset synchroniser)."""
    b = Board(dut)
    dut.reset_btn.value = 1
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await Timer(1, unit="ns")

    assert b.rst_n is not None, \
        "the wrapper has no reset synchroniser (no `rst_n`): the button is wired straight to the design"

    # the button is active low: press it. The assert must be asynchronous, so
    # the design is in reset without waiting for a clock edge.
    dut.reset_btn.value = 0
    await Timer(1, unit="ps")
    assert int(b.rst_n.value) == 0, \
        "the reset did not assert when the button was pressed"

    # release: the release must be synchronous, so the design stays in reset
    # for two clock edges
    dut.reset_btn.value = 1
    await Timer(1, unit="ps")
    assert int(b.rst_n.value) == 0, "the reset released asynchronously"
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")
    assert int(b.rst_n.value) == 0, "the reset released after one clock edge"
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")
    assert int(b.rst_n.value) == 1, "the reset did not release after two clock edges"


@cocotb.test()
async def test_T2_led_status(dut):
    """2. The LEDs: the self-test passed, the configuration is legal (the DMA
    is off in the 2x2 build), the heartbeat runs."""
    b = Board(dut)
    dut.reset_btn.value = 1
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await b.boot()

    assert b.state is not None, \
        "the wrapper has no self-test stimulus (no `demo_state`): the board has nothing to show"
    done = await b.wait_done()
    assert done, \
        f"the self-test did not finish (state {int(b.state.value)})"

    led = int(dut.led.value)
    assert ((led >> LED_PASS) & 1) == 1, \
        f"LED1 (the self-test passed) is off: led={led:#x}"
    assert ((led >> LED_FAIL) & 1) == 0, \
        f"LED2 (the design is unhealthy) is on: led={led:#x}"
    assert ((led >> LED_CFG) & 1) == 1, \
        f"LED3 (the configuration is legal) is off: led={led:#x}"
    assert ((led >> LED_HEARTBEAT) & 1) == (int(b.hb.value) >> 15), \
        f"LED0 does not follow the heartbeat counter: led={led:#x}"


@cocotb.test()
async def test_T3_end_to_end(dut):
    """3. The self-test went through the tile and the BRAM main memory."""
    b = Board(dut)
    dut.reset_btn.value = 1
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    cocotb.start_soon(b.monitor())
    await b.boot()

    assert b.state is not None, \
        "the wrapper has no self-test stimulus (no `demo_state`)"
    done = await b.wait_done()
    assert done, f"the self-test did not finish (state {int(b.state.value)})"

    assert b.core_reqs >= 3, \
        f"the self-test issued {b.core_reqs} core request(s) (want 3: a write and two reads)"
    assert b.mem_reads >= 2, \
        (f"the main memory was read {b.mem_reads} time(s) (want at least 2: the "
         f"write's fill and the cold read's fill)")
    assert int(b.chk_data.value) == 1, \
        "the L1 hit did not return the written pattern"
    assert int(b.chk_miss.value) == 1, \
        "the cold read did not return the memory's zero line"

    # the data path, checked HERE and not through the wrapper's own verdict
    # flags: the write's response, the hit's response and the cold read's
    # response, in that order.
    assert len(b.responses) == 3, \
        f"the core got {len(b.responses)} response(s) (want 3: the write and the two reads)"
    assert b.responses[0] == PATTERN, \
        f"the write's response was {b.responses[0]:#x} (want the pattern {PATTERN:#x})"
    assert b.responses[1] == PATTERN, \
        f"the read of line A returned {b.responses[1]:#x} (want the pattern {PATTERN:#x})"
    assert b.responses[2] == 0, \
        f"the cold read of line B returned {b.responses[2]:#x} (want the memory's zero line)"

    mesi = int(b.mesi.value) & 0xF
    assert mesi <= L1_M, \
        f"tile 0's L1 is stuck in the transient state {mesi} (want a stable state)"


@cocotb.test()
async def test_T5_dma_config(dut):
    """5. The DMA configuration: the 2x2 build has the DMA off (the config
    LED is on, the tripwire is quiet); the misuse instance (DMA_EN=1) fires
    the tripwire (its config LED reports the illegal configuration)."""
    b = Board(dut)
    dut.reset_btn.value = 1
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await b.boot()

    # the committed configuration: the DMA is off
    cfg = maybe(dut, "u_dut.dma_config_error")
    assert cfg is not None, "the wrapper has no configuration check"
    assert int(cfg.value) == 0, \
        "the committed 2x2 build has the DMA engine enabled"
    assert ((int(dut.led.value) >> LED_CFG) & 1) == 1, \
        f"LED3 (the configuration is legal) is off: led={int(dut.led.value):#x}"

    # the misuse: DMA_EN = 1 in the 2x2 build
    for _ in range(4):
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
    bad = int(dut.bad_led.value)
    assert ((bad >> LED_CFG) & 1) == 0, \
        f"the tripwire did not fire on the DMA_EN=1 misuse: bad_led={bad:#x}"


@cocotb.test()
async def test_T4_fpga_mem(dut):
    """4. The BRAM main memory: the write path, the read path, the zero line
    and the window. The mesh only reads the main memory (a dirty line lives
    in the L2 bank), so the memory is driven directly here."""
    dut.reset_btn.value = 1
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())

    async def mem_write(addr, data):
        dut.umem_wr.value = 1
        dut.umem_addr.value = addr
        dut.umem_wdata.value = data
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        dut.umem_wr.value = 0

    async def mem_read(addr):
        dut.umem_rd.value = 1
        dut.umem_addr.value = addr
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        dut.umem_rd.value = 0
        # the data is registered: it is valid in the cycle AFTER the read
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        return int(dut.umem_rdata.value)

    # reset: the button clears the "written" flags
    dut.reset_btn.value = 0
    await Timer(1, unit="ns")
    dut.reset_btn.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")

    assert int(dut.umem_ready.value) == 1, "the main memory is not always ready"

    # an unwritten line reads as zero
    got = await mem_read(ADDR_A)
    assert got == 0, f"an unwritten line read {got:#x} (want zero)"

    # the write path
    await mem_write(ADDR_A, PATTERN)
    got = await mem_read(ADDR_A)
    assert got == PATTERN, \
        f"the written line read {got:#x} (want the pattern {PATTERN:#x})"

    # a neighbouring line is a different line
    got = await mem_read(ADDR_B)
    assert got == 0, f"the neighbouring line read {got:#x} (want zero)"

    # outside the window: the write is ignored and the read is zero
    await mem_write(0x1_0000, PATTERN)
    got = await mem_read(0x1_0000)
    assert got == 0, f"the address outside the window read {got:#x} (want zero)"

    # the reset clears the flags again: the line reads zero
    dut.reset_btn.value = 0
    await Timer(1, unit="ns")
    dut.reset_btn.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ps")
    got = await mem_read(ADDR_A)
    assert got == 0, \
        f"after the reset the line read {got:#x} (want zero: the reset clears the flags)"
