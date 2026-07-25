# SPDX-FileCopyrightText: 2025 dvirdc
# SPDX-License-Identifier: Apache-2.0
"""Cocotb tests for the DVD video player VGA playback engine.

All waiting is done with Timer rather than ClockCycles: a frame is 840,000
system clocks, and cocotb's ClockCycles awaits every single edge in Python,
which makes frame-length waits unusably slow.  Signals are sampled 10 ns after
a rising edge, so there is never a read/write race with the DUT.
"""

import os
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer
from cocotb.utils import get_sim_time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import dvd_stream                                   # noqa: E402  (host encoder)

# ---------------------------------------------------------------------------
# Timing constants
# ---------------------------------------------------------------------------
CLK_NS      = 20                      # 50 MHz system clock
PIX_NS      = 2 * CLK_NS              # 25 MHz pixel rate
H_TOTAL     = 800
V_TOTAL     = 525
LINE_NS     = H_TOTAL * PIX_NS        # 32 us
FRAME_NS    = V_TOTAL * LINE_NS       # 16.8 ms
DEBOUNCE_NS = 65536 * CLK_NS          # one debounce tick

# ---------------------------------------------------------------------------
# Colours, {B[1:0], G[1:0], R[1:0]}
# ---------------------------------------------------------------------------
BLACK   = 0b000000
RED     = 0b000011
GREEN   = 0b001100
BLUE    = 0b110000
YELLOW  = 0b001111
CYAN    = 0b111100
MAGENTA = 0b110011
WHITE   = 0b111111
GREY    = 0b010101

BAR_COLOURS = [WHITE, YELLOW, CYAN, GREEN, MAGENTA, RED, BLUE, BLACK]

# ---------------------------------------------------------------------------
# Pin assignments
# ---------------------------------------------------------------------------
UI_SCLK, UI_MOSI, UI_CS_N = 0, 1, 2
UI_PLAY, UI_STOP, UI_NEXT, UI_OSD, UI_DISC = 3, 4, 5, 6, 7

UO_VBLANK, UO_HBLANK, UO_READY, UO_ERR = 0, 1, 2, 3
UO_STATE0, UO_STATE1, UO_NEXT, UO_ACTIVE = 4, 5, 6, 7

ST_NO_DISC, ST_STOPPED, ST_PLAYING, ST_PAUSED = 0, 1, 2, 3

# Control register bits
CTRL_VIDEO_EN, CTRL_LETTERBOX, CTRL_OSD_FORCE = 0x01, 0x02, 0x04
CTRL_OSD_OFF, CTRL_TEST_PAT, CTRL_SAVER_EN = 0x08, 0x10, 0x20
CTRL_DEFAULT = CTRL_VIDEO_EN | CTRL_SAVER_EN


# ---------------------------------------------------------------------------
# Token helpers
# ---------------------------------------------------------------------------
def run_token(length, colour):
    """RUN: emit `length` (1..512) pixels of `colour`."""
    assert 1 <= length <= 512
    return 0x8000 | ((length - 1) << 6) | (colour & 0x3F)


EOL = 0x0000
EOF = 0x1000


def regwr(addr, data):
    return 0x2000 | ((addr & 0xF) << 8) | (data & 0xFF)


# ---------------------------------------------------------------------------
# Host model: SPI master + front panel
# ---------------------------------------------------------------------------
class Host:
    def __init__(self, dut):
        self.dut = dut
        self.bits = 1 << UI_CS_N        # CS idle high
        self.dut.ui_in.value = self.bits

    def set_pin(self, idx, value):
        if value:
            self.bits |= 1 << idx
        else:
            self.bits &= ~(1 << idx)
        self.dut.ui_in.value = self.bits

    async def send(self, words):
        """SPI mode 0, MSB first, SCLK = sysclk/4 = 12.5 MHz."""
        self.set_pin(UI_CS_N, 0)
        await Timer(PIX_NS, "ns")
        for word in words:
            for i in range(15, -1, -1):
                self.set_pin(UI_MOSI, (word >> i) & 1)
                self.set_pin(UI_SCLK, 0)
                await Timer(PIX_NS, "ns")
                self.set_pin(UI_SCLK, 1)
                await Timer(PIX_NS, "ns")
        self.set_pin(UI_SCLK, 0)
        await Timer(PIX_NS, "ns")
        self.set_pin(UI_CS_N, 1)
        await Timer(PIX_NS, "ns")

    async def press(self, idx):
        """Press and release, held well past the debounce interval."""
        self.set_pin(idx, 1)
        await Timer(3 * DEBOUNCE_NS, "ns")
        self.set_pin(idx, 0)
        await Timer(3 * DEBOUNCE_NS, "ns")


# ---------------------------------------------------------------------------
# Sampling helpers
# ---------------------------------------------------------------------------
def decode_pixel(uo):
    """TinyVGA PMOD bits -> internal 6-bit {B,G,R} value."""
    r = (((uo >> 0) & 1) << 1) | ((uo >> 4) & 1)
    g = (((uo >> 1) & 1) << 1) | ((uo >> 5) & 1)
    b = (((uo >> 2) & 1) << 1) | ((uo >> 6) & 1)
    return (b << 4) | (g << 2) | r


def uio_bit(dut, idx):
    return (int(dut.uio_out.value) >> idx) & 1


def state_of(dut):
    return (uio_bit(dut, UO_STATE1) << 1) | uio_bit(dut, UO_STATE0)


async def wait_bit(dut, idx, level, step_ns=CLK_NS, limit_ns=2 * FRAME_NS):
    """Poll uio_out[idx] until it reads `level`."""
    waited = 0
    while uio_bit(dut, idx) != level:
        await Timer(step_ns, "ns")
        waited += step_ns
        if waited > limit_ns:
            raise AssertionError(f"uio_out[{idx}] never reached {level}")


async def wait_frame_start(dut):
    """Return shortly after the first pixel of line 0."""
    await wait_bit(dut, UO_VBLANK, 1, step_ns=32 * CLK_NS)
    await wait_bit(dut, UO_VBLANK, 0, step_ns=32 * CLK_NS)


async def capture_line(dut):
    """Sync to the next visible line and sample its 640 pixels.

    Alignment is accurate to about one pixel, so tests check region centres
    rather than exact edges.
    """
    await wait_bit(dut, UO_HBLANK, 1, step_ns=4 * CLK_NS)
    await wait_bit(dut, UO_HBLANK, 0, step_ns=CLK_NS)
    await Timer(PIX_NS, "ns")

    pixels = []
    for _ in range(640):
        pixels.append(decode_pixel(int(dut.uo_out.value)))
        await Timer(PIX_NS, "ns")
    return pixels


async def capture_line_at(dut, y):
    """Capture visible line `y` (1..479) of the next frame."""
    assert 1 <= y <= 479
    await wait_frame_start(dut)
    if y > 1:
        await Timer(LINE_NS * (y - 1), "ns")
    return await capture_line(dut)


async def reset(dut, disc=False):
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns", impl="gpi").start())

    host = Host(dut)
    dut.ena.value = 1
    dut.uio_in.value = 0
    host.set_pin(UI_DISC, 1 if disc else 0)

    dut.rst_n.value = 0
    await Timer(10 * CLK_NS, "ns")
    dut.rst_n.value = 1

    # Settle on a stable sampling phase: 10 ns after a rising clock edge.
    await RisingEdge(dut.clk)
    await Timer(CLK_NS // 2, "ns")
    return host


# ===========================================================================
# Tests
# ===========================================================================
@cocotb.test()
async def test_vga_timing(dut):
    """HSYNC pulse width and line period must match 640x480 @ 60 Hz."""
    await reset(dut)

    def hsync():
        return (int(dut.uo_out.value) >> 7) & 1

    while hsync() == 0:
        await Timer(CLK_NS, "ns")
    while hsync() == 1:
        await Timer(CLK_NS, "ns")

    low = 0
    while hsync() == 0:
        low += CLK_NS
        await Timer(CLK_NS, "ns")
    high = 0
    while hsync() == 1:
        high += CLK_NS
        await Timer(CLK_NS, "ns")

    dut._log.info(f"HSYNC low {low} ns, high {high} ns, period {low + high} ns")
    assert abs(low - 96 * PIX_NS) <= 2 * CLK_NS, \
        f"HSYNC width {low} ns, expected {96 * PIX_NS} ns"
    assert abs((low + high) - LINE_NS) <= 2 * CLK_NS, \
        f"line period {low + high} ns, expected {LINE_NS} ns"


@cocotb.test()
async def test_frame_period(dut):
    """One vertical blanking interval per 525-line frame."""
    await reset(dut)

    await wait_frame_start(dut)
    start = get_sim_time(units="ns")
    await wait_frame_start(dut)
    period = get_sim_time(units="ns") - start

    dut._log.info(f"frame period {period} ns, expected {FRAME_NS} ns")
    assert abs(period - FRAME_NS) <= 2000, "frame period out of spec"


@cocotb.test()
async def test_no_disc_colour_bars(dut):
    """With no media loaded the player shows colour bars."""
    host = await reset(dut, disc=False)
    await host.send([regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF)])

    line = await capture_line_at(dut, 100)
    assert state_of(dut) == ST_NO_DISC, f"state {state_of(dut)}, expected no-disc"

    for i, expected in enumerate(BAR_COLOURS):
        x = i * 80 + 40
        assert line[x] == expected, \
            f"bar {i} at x={x}: got {line[x]:06b}, expected {expected:06b}"


@cocotb.test()
async def test_disc_insert_stops(dut):
    """Asserting DISC PRESENT moves the player out of the no-disc state."""
    host = await reset(dut, disc=False)
    assert state_of(dut) == ST_NO_DISC

    host.set_pin(UI_DISC, 1)
    await Timer(20 * CLK_NS, "ns")
    assert state_of(dut) == ST_STOPPED, \
        f"state {state_of(dut)}, expected stopped after disc insert"


@cocotb.test()
async def test_transport_buttons(dut):
    """PLAY / PAUSE / STOP front-panel buttons drive the state machine."""
    host = await reset(dut, disc=True)
    await Timer(20 * CLK_NS, "ns")
    assert state_of(dut) == ST_STOPPED

    await host.press(UI_PLAY)
    assert state_of(dut) == ST_PLAYING, f"state {state_of(dut)}, expected playing"

    await host.press(UI_PLAY)
    assert state_of(dut) == ST_PAUSED, f"state {state_of(dut)}, expected paused"

    await host.press(UI_PLAY)
    assert state_of(dut) == ST_PLAYING, f"state {state_of(dut)}, expected playing"

    await host.press(UI_STOP)
    assert state_of(dut) == ST_STOPPED, f"state {state_of(dut)}, expected stopped"


@cocotb.test()
async def test_next_chapter_request(dut):
    """NEXT button raises the chapter request for the host."""
    host = await reset(dut, disc=True)
    assert uio_bit(dut, UO_NEXT) == 0

    host.set_pin(UI_NEXT, 1)
    await Timer(3 * DEBOUNCE_NS, "ns")
    assert uio_bit(dut, UO_NEXT) == 1, "next_req not asserted"
    host.set_pin(UI_NEXT, 0)


@cocotb.test()
async def test_host_state_register(dut):
    """The host can drive the transport state over the video stream."""
    host = await reset(dut, disc=True)
    await Timer(20 * CLK_NS, "ns")

    await host.send([regwr(3, ST_PLAYING)])
    await Timer(20 * CLK_NS, "ns")
    assert state_of(dut) == ST_PLAYING, f"state {state_of(dut)}, expected playing"


@cocotb.test()
async def test_rle_video_decode(dut):
    """A streamed line of runs is expanded into the right pixels."""
    host = await reset(dut, disc=True)

    # Play, hide the OSD, and make undescribed pixels obvious.
    await host.send([regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF),
                     regwr(1, BLUE),
                     regwr(3, ST_PLAYING)])
    await Timer(20 * CLK_NS, "ns")
    assert state_of(dut) == ST_PLAYING

    # Terminate the line in progress, then describe the following one.
    await wait_frame_start(dut)
    await host.send([
        EOL,
        run_token(160, RED),
        run_token(160, GREEN),
        run_token(160, WHITE),
        run_token(160, YELLOW),
        EOL,
    ])

    line = await capture_line(dut)
    for x, expected in [(40, RED), (200, GREEN), (400, WHITE), (600, YELLOW)]:
        assert line[x] == expected, \
            f"x={x}: got {line[x]:06b}, expected {expected:06b}"


@cocotb.test()
async def test_underrun_flag(dut):
    """With no video streamed the picture is the border colour and ERR is set."""
    host = await reset(dut, disc=True)
    await host.send([regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF),
                     regwr(1, MAGENTA),
                     regwr(3, ST_PLAYING)])

    line = await capture_line_at(dut, 100)
    assert all(p == MAGENTA for p in line[4:620]), \
        "starved decoder did not fall back to the border colour"
    assert uio_bit(dut, UO_ERR) == 1, "underrun flag not reported to the host"


@cocotb.test()
async def test_short_line_uses_border(dut):
    """An early EOL fills the rest of the line with the border colour."""
    host = await reset(dut, disc=True)
    await host.send([regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF),
                     regwr(1, MAGENTA),
                     regwr(3, ST_PLAYING)])
    await Timer(20 * CLK_NS, "ns")

    await wait_frame_start(dut)
    await host.send([EOL, run_token(100, CYAN), EOL])

    line = await capture_line(dut)
    assert line[50] == CYAN, f"x=50: got {line[50]:06b}, expected cyan"
    assert line[300] == MAGENTA, \
        f"x=300: got {line[300]:06b}, expected border magenta"


@cocotb.test()
async def test_line_resync_after_overrun(dut):
    """A line with too much data cannot shift the following line."""
    host = await reset(dut, disc=True)
    await host.send([regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF),
                     regwr(1, BLACK),
                     regwr(3, ST_PLAYING)])

    await wait_frame_start(dut)
    # Line 1 is described with 3 x 512 = 1536 pixels, far more than 640.
    await host.send([EOL] + [run_token(512, RED)] * 3 + [EOL])
    await capture_line(dut)

    # The decoder must drop the surplus and start line 2 cleanly.
    await host.send([run_token(320, GREEN), run_token(320, CYAN), EOL])
    line = await capture_line(dut)
    assert line[100] == GREEN, f"x=100: got {line[100]:06b}, expected green"
    assert line[500] == CYAN, f"x=500: got {line[500]:06b}, expected cyan"


@cocotb.test()
async def test_host_encoder_matches_hardware(dut):
    """A line encoded by host/dvd_stream.py decodes to the pixels it predicts.

    This is the end-to-end check: the same tokens go through the host's model
    of the decoder and through the RTL, and the two pictures must agree.
    """
    import numpy as np

    # Deterministic test picture: colour wedges plus a couple of thin slivers
    # that the run budget has to merge away.
    width = dvd_stream.WIDTH
    row = np.zeros((1, width, 3), np.uint8)
    row[0, :, 0] = np.linspace(0, 255, width)          # red ramp
    row[0, :, 2] = 255 - np.linspace(0, 255, width)    # blue ramp
    row[0, 300:303] = [0, 255, 0]                      # 3-pixel sliver
    row[0, 400:460] = [255, 255, 255]

    budget = dvd_stream.DEFAULT_BUDGET
    tokens = dvd_stream.encode_line(dvd_stream.quantise(row)[0], budget)
    assert len(tokens) <= budget, f"{len(tokens)} runs exceeds the budget"

    expected = dvd_stream.decode_tokens(tokens + [dvd_stream.TOK_EOL])[0]

    host = await reset(dut, disc=True)
    await host.send([regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF),
                     regwr(1, BLACK),
                     regwr(3, ST_PLAYING)])

    await wait_frame_start(dut)
    await host.send([EOL] + tokens + [EOL])
    line = await capture_line(dut)

    # Compare away from run boundaries, where the one-pixel capture alignment
    # uncertainty would otherwise show up as a false mismatch.
    mismatches = [
        (x, line[x], int(expected[x]))
        for x in range(2, 638)
        if line[x] != expected[x]
        and expected[x] == expected[x - 2] == expected[x + 2]
    ]
    assert not mismatches, f"host/hardware disagree at {mismatches[:5]}"
    dut._log.info(f"{len(tokens)} runs matched the host model across the line")


@cocotb.test()
async def test_letterbox(dut):
    """16:9 mode blanks the top and bottom 60 lines."""
    host = await reset(dut, disc=False)
    await host.send([regwr(0, CTRL_DEFAULT | CTRL_LETTERBOX | CTRL_OSD_OFF)])

    top = await capture_line_at(dut, 30)
    assert all(p == BLACK for p in top[4:620]), "letterbox bar is not black"

    middle = await capture_line_at(dut, 240)
    assert middle[40] == WHITE, \
        f"picture area blanked: got {middle[40]:06b} at x=40"


@cocotb.test()
async def test_osd_progress_bar(dut):
    """The OSD draws a progress bar filled proportionally to the register."""
    host = await reset(dut, disc=True)

    # Half way through the title: the bar spans x=32..607, so the filled
    # section ends near x = 32 + 288 = 320.
    await host.send([regwr(2, 128), regwr(3, ST_PLAYING)])

    line = await capture_line_at(dut, 448)
    assert line[100] == WHITE, f"filled bar at x=100: got {line[100]:06b}"
    assert line[500] == GREY, f"bar track at x=500: got {line[500]:06b}"
    assert line[16] == WHITE, f"play icon at x=16: got {line[16]:06b}"


@cocotb.test()
async def test_osd_can_be_disabled(dut):
    """CTRL bit 3 removes the OSD entirely."""
    host = await reset(dut, disc=True)
    await host.send([regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF),
                     regwr(1, BLUE),
                     regwr(3, ST_PLAYING)])

    line = await capture_line_at(dut, 448)
    assert all(p == BLUE for p in line[4:620]), "OSD still visible with osd_off"
