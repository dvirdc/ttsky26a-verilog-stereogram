# SPDX-FileCopyrightText: 2025 dvirdc
# SPDX-License-Identifier: Apache-2.0
"""Video pipeline tests: tokens -> frame buffer -> scan-out -> RGB888."""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

CLK_NS   = 40                 # 25 MHz pixel clock
H_TOTAL  = 800
V_TOTAL  = 525
LINE_NS  = H_TOTAL * CLK_NS   # 32 us
FRAME_NS = V_TOTAL * LINE_NS  # 16.8 ms

FB_W, FB_H = 320, 240

# RGB332 values
BLACK, WHITE = 0x00, 0xFF
RED, GREEN, BLUE = 0xE0, 0x1C, 0x03
YELLOW, CYAN, MAGENTA = 0xFC, 0x1F, 0xE3
GREY = 0x92

BAR_COLOURS = [WHITE, YELLOW, CYAN, GREEN, MAGENTA, RED, BLUE, BLACK]

ST_NO_DISC, ST_STOPPED, ST_PLAYING, ST_PAUSED = 0, 1, 2, 3

CTRL_VIDEO_EN, CTRL_LETTERBOX = 0x01, 0x02
CTRL_OSD_FORCE, CTRL_OSD_OFF = 0x04, 0x08
CTRL_TEST_PAT, CTRL_SAVER_EN = 0x10, 0x20
CTRL_DEFAULT = CTRL_VIDEO_EN | CTRL_SAVER_EN


def run_token(length, colour):
    """RUN: 1..128 pixels of an RGB332 colour."""
    assert 1 <= length <= 128
    return 0x8000 | ((length - 1) << 8) | (colour & 0xFF)


EOL = 0x0000
EOF = 0x1000


def regwr(addr, data):
    return 0x2000 | ((addr & 0xF) << 8) | (data & 0xFF)


def rgb332_to_888(value):
    r3, g3, b2 = (value >> 5) & 7, (value >> 2) & 7, value & 3
    return ((r3 << 5) | (r3 << 2) | (r3 >> 1),
            (g3 << 5) | (g3 << 2) | (g3 >> 1),
            (b2 << 6) | (b2 << 4) | (b2 << 2) | b2)


async def reset(dut, media=False):
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns", impl="gpi").start())
    dut.rst_n.value = 0
    dut.tok_valid.value = 0
    dut.tok_data.value = 0
    dut.media_ready.value = 1 if media else 0
    dut.btn_play.value = 0
    dut.btn_stop.value = 0
    await Timer(10 * CLK_NS, "ns")
    dut.rst_n.value = 1
    await Timer(10 * CLK_NS, "ns")


async def send_tokens(dut, tokens):
    """Push tokens through the decoder's ready/valid handshake."""
    for tok in tokens:
        dut.tok_data.value = tok
        dut.tok_valid.value = 1
        # Wait for the decoder to be ready, then let it consume this token.
        while True:
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            if dut.tok_ready.value == 1:
                break
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
    dut.tok_valid.value = 0


async def wait_frame_start(dut):
    """Return just after the first visible pixel of a frame."""
    for _ in range(2 * V_TOTAL):
        while True:
            await Timer(CLK_NS, "ns")
            if dut.vcount.value.is_resolvable and int(dut.vcount.value) == 0 \
               and int(dut.hcount.value) < 4:
                return
    raise AssertionError("no frame start")


async def capture_line(dut, y):
    """Sample the 640 RGB888 pixels of visible line `y`."""
    await wait_frame_start(dut)
    await Timer(LINE_NS * y, "ns")

    # Align to the start of the line, then account for the two-stage
    # scan-out pipeline.
    while int(dut.hcount.value) != 0:
        await Timer(CLK_NS, "ns")
    await Timer(2 * CLK_NS, "ns")

    pixels = []
    for _ in range(640):
        pixels.append((int(dut.red.value), int(dut.green.value),
                       int(dut.blue.value)))
        await Timer(CLK_NS, "ns")
    return pixels


def state_of(dut):
    return int(dut.state.value)


# ===========================================================================
@cocotb.test()
async def test_video_timing(dut):
    """640x480 @ 60 Hz: line period and HSYNC width."""
    await reset(dut)

    while int(dut.hsync.value) == 0:
        await Timer(CLK_NS, "ns")
    while int(dut.hsync.value) == 1:
        await Timer(CLK_NS, "ns")

    high = 0
    while int(dut.hsync.value) == 0:
        await Timer(CLK_NS, "ns")
    while int(dut.hsync.value) == 1:
        high += CLK_NS
        await Timer(CLK_NS, "ns")

    assert abs(high - 96 * CLK_NS) <= 2 * CLK_NS, \
        f"HSYNC width {high} ns, expected {96 * CLK_NS} ns"


@cocotb.test()
async def test_no_disc_colour_bars(dut):
    """No media loaded: eight colour bars and the no-disc state."""
    await reset(dut, media=False)
    await send_tokens(dut, [regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF)])

    assert state_of(dut) == ST_NO_DISC, f"state {state_of(dut)}"

    line = await capture_line(dut, 100)
    for i, colour in enumerate(BAR_COLOURS):
        x = i * 80 + 40
        assert line[x] == rgb332_to_888(colour), \
            f"bar {i} at x={x}: got {line[x]}, expected {rgb332_to_888(colour)}"


@cocotb.test()
async def test_decoded_frame_reaches_the_screen(dut):
    """A streamed frame lands in the frame buffer and is scanned out 2x.

    Each frame buffer pixel covers a 2x2 block of the 640x480 output, so a
    64-pixel run in the stream is 128 pixels wide on screen.
    """
    await reset(dut, media=True)
    await send_tokens(dut, [regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF),
                            regwr(1, BLACK),
                            regwr(3, ST_PLAYING)])
    await Timer(10 * CLK_NS, "ns")
    assert state_of(dut) == ST_PLAYING, f"state {state_of(dut)}"

    # Five 64-pixel runs fill one 320-pixel frame buffer line.
    line_tokens = [run_token(64, RED), run_token(64, GREEN),
                   run_token(64, BLUE), run_token(64, YELLOW),
                   run_token(64, WHITE), EOL]
    await send_tokens(dut, line_tokens * FB_H + [EOF])

    line = await capture_line(dut, 200)
    for i, colour in enumerate([RED, GREEN, BLUE, YELLOW, WHITE]):
        x = i * 128 + 64
        assert line[x] == rgb332_to_888(colour), \
            f"run {i} at x={x}: got {line[x]}, expected {rgb332_to_888(colour)}"


@cocotb.test()
async def test_short_line_padded_with_border(dut):
    """An early EOL fills the rest of the frame buffer line with border."""
    await reset(dut, media=True)
    await send_tokens(dut, [regwr(0, CTRL_DEFAULT | CTRL_OSD_OFF),
                            regwr(1, MAGENTA),
                            regwr(3, ST_PLAYING)])

    await send_tokens(dut, ([run_token(50, CYAN), EOL] * FB_H) + [EOF])

    line = await capture_line(dut, 200)
    assert line[50] == rgb332_to_888(CYAN), f"x=50: {line[50]}"
    assert line[400] == rgb332_to_888(MAGENTA), \
        f"x=400 should be border magenta, got {line[400]}"


@cocotb.test()
async def test_letterbox(dut):
    """16:9 mode blanks the top and bottom 60 lines."""
    await reset(dut, media=False)
    await send_tokens(dut, [regwr(0, CTRL_DEFAULT | CTRL_LETTERBOX | CTRL_OSD_OFF)])

    top = await capture_line(dut, 30)
    assert all(p == (0, 0, 0) for p in top[4:620]), "letterbox bar is not black"

    middle = await capture_line(dut, 240)
    assert middle[40] == rgb332_to_888(WHITE), \
        f"picture area blanked: {middle[40]}"


@cocotb.test()
async def test_osd_progress_bar(dut):
    """The OSD bar fills in proportion to the PROGRESS register."""
    await reset(dut, media=True)
    await send_tokens(dut, [regwr(2, 128), regwr(3, ST_PLAYING)])

    line = await capture_line(dut, 448)
    assert line[100] == rgb332_to_888(WHITE), f"filled bar at x=100: {line[100]}"
    assert line[500] == rgb332_to_888(GREY), f"bar track at x=500: {line[500]}"
