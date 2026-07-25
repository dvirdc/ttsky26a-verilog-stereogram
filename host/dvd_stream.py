#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025 dvirdc
# SPDX-License-Identifier: Apache-2.0
"""DVD -> Tiny Tapeout video-player token stream.

This is the host half of the player.  The chip cannot mount a disc or decode
MPEG-2, so the host owns the USB DVD drive and does everything up to the point
where pixels become cheap:

    USB DVD drive -> ffmpeg (UDF/VOB demux, MPEG-2 decode, scale to 640x480)
                  -> 64-colour quantisation
                  -> per-scanline run-length encoding within a fixed budget
                  -> 16-bit tokens over SPI -> the chip expands them to VGA

Three modes:

    encode    write the token stream to a file (for an RP2040 to play back)
    preview   decode the token stream the same way the hardware does and write
              PPM frames, so you can see exactly what the monitor will show
    play      stream to /dev/spidevX.Y in real time (Raspberry Pi and friends)

Examples
--------
  # What is on the disc?
  ./dvd_stream.py titles --source /dev/sr0

  # Encode title 1 of a real DVD to a token stream
  ./dvd_stream.py encode --source /dev/sr0 --title 1 --out title1.tts

  # See what it will look like without any hardware
  ./dvd_stream.py preview --source movie.mp4 --frames 5 --out-dir /tmp/preview

  # Play it on a Raspberry Pi wired to the chip
  ./dvd_stream.py play --source /dev/sr0 --title 1 --spi 0.0
"""

import argparse
import os
import struct
import subprocess
import sys
import time

try:
    import numpy as np
except ImportError:                                     # pragma: no cover
    sys.exit("numpy is required: pip install numpy")

# ---------------------------------------------------------------------------
# Geometry and link budget
# ---------------------------------------------------------------------------
WIDTH, HEIGHT = 640, 480
LETTERBOX_TOP, LETTERBOX_BOT = 60, 420      # 16:9 picture rows on a 4:3 frame

# The chip's token FIFO is 16 entries deep.  In "unpaced" mode the host sends a
# continuous stream at a rate matched to the pixel rate and relies on the FIFO
# to absorb the jitter within a line, so a whole line must fit inside it.  A
# host that can watch the fifo_ready pin per line (RP2040 PIO) can use a much
# larger budget - see host/README.md.
FIFO_DEPTH = 16
DEFAULT_BUDGET = 12                          # runs per line, unpaced mode
PACED_BUDGET = 25                            # runs per line at 12.5 MHz SCLK

# ---------------------------------------------------------------------------
# Token encoding (must match src/rle_decoder.v)
# ---------------------------------------------------------------------------
TOK_EOL = 0x0000
TOK_EOF = 0x1000
TOK_NOP = 0x3000

REG_CTRL, REG_BORDER, REG_PROGRESS, REG_STATE, REG_OSD_HOLD = 0, 1, 2, 3, 4

CTRL_VIDEO_EN = 0x01
CTRL_LETTERBOX = 0x02
CTRL_OSD_FORCE = 0x04
CTRL_OSD_OFF = 0x08
CTRL_TEST_PAT = 0x10
CTRL_SAVER_EN = 0x20
CTRL_HOST_DISC = 0x40

ST_NO_DISC, ST_STOPPED, ST_PLAYING, ST_PAUSED = 0, 1, 2, 3

MAX_RUN = 512


def tok_run(length, colour):
    """RUN token: `length` (1..512) pixels of 6-bit `colour`."""
    return 0x8000 | ((length - 1) << 6) | (colour & 0x3F)


def tok_regwr(addr, data):
    return 0x2000 | ((addr & 0xF) << 8) | (data & 0xFF)


# ---------------------------------------------------------------------------
# ffmpeg front end
# ---------------------------------------------------------------------------
def is_disc(source):
    """True for a raw optical device or a mounted disc directory."""
    if os.path.isdir(source):
        return os.path.isdir(os.path.join(source, "VIDEO_TS"))
    try:
        return os.path.exists(source) and source.startswith("/dev/")
    except OSError:
        return False


def list_titles(source):
    """Ask ffmpeg's dvdvideo demuxer what is on the disc."""
    cmd = ["ffmpeg", "-hide_banner", "-f", "dvdvideo", "-list_titles", "1",
           "-i", source, "-f", "null", "-"]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    return proc.stderr


def ffmpeg_command(source, title, fps, aspect, start, extra_filters):
    """Build the decode pipeline.  Output is raw RGB24 at 640x480."""
    height = (LETTERBOX_BOT - LETTERBOX_TOP) if aspect == "16:9" else HEIGHT

    filters = [
        f"fps={fps}",
        f"scale={WIDTH}:{height}:flags=area",
        # Smoothing before quantisation buys longer runs, which is the scarce
        # resource on this link.  Without it the encoder has to merge runs and
        # detail is lost anyway - better to lose it gracefully.
        "smartblur=luma_radius=1.5:luma_strength=0.8",
    ]
    filters += extra_filters

    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error"]
    if is_disc(source):
        cmd += ["-f", "dvdvideo", "-title", str(title)]
    if start:
        cmd += ["-ss", str(start)]
    cmd += ["-i", source,
            "-an", "-sn",
            "-vf", ",".join(filters),
            "-pix_fmt", "rgb24",
            "-f", "rawvideo", "-"]
    return cmd, height


# ---------------------------------------------------------------------------
# Quantisation and run-length encoding
# ---------------------------------------------------------------------------
def quantise(frame):
    """RGB24 -> the chip's 6-bit {B[1:0], G[1:0], R[1:0]} palette."""
    q = (frame.astype(np.uint16) + 42) // 85          # 0..255 -> 0..3
    np.clip(q, 0, 3, out=q)
    return (q[:, :, 2] << 4) | (q[:, :, 1] << 2) | q[:, :, 0]


def colour_distance(a, b):
    """Rough perceptual distance between 6-bit palette entries (vectorised)."""
    a = a.astype(np.int16)
    b = b.astype(np.int16)
    dr = (a & 3) - (b & 3)
    dg = ((a >> 2) & 3) - ((b >> 2) & 3)
    db = ((a >> 4) & 3) - ((b >> 4) & 3)
    return 3 * dr * dr + 6 * dg * dg + db * db


def _coalesce(lengths, colours):
    """Merge neighbouring runs that ended up the same colour."""
    if len(colours) < 2:
        return lengths, colours
    keep = np.concatenate(([True], colours[1:] != colours[:-1]))
    idx = np.flatnonzero(keep)
    return np.add.reduceat(lengths, idx), colours[idx]


def encode_line(row, budget):
    """Run-length encode one 640-pixel row into at most `budget` runs.

    Runs are dropped cheapest-first: the cost of removing a run is its length
    times the colour error that removing it introduces, so thin near-matching
    slivers go before wide contrasting ones.  A busy line degrades into a
    posterised version of itself rather than losing its right-hand side.

    Each pass removes a batch of runs (never two adjacent ones, so every
    removed run still has a kept neighbour to be absorbed into) and then
    recomputes the costs, which keeps this O(R log R) instead of O(R^2).
    """
    changes = np.flatnonzero(row[1:] != row[:-1]) + 1
    starts = np.concatenate(([0], changes))
    lengths = np.diff(np.concatenate((starts, [len(row)]))).astype(np.int32)
    colours = row[starts]

    while len(lengths) > budget:
        cost = lengths[1:] * colour_distance(colours[1:], colours[:-1])
        excess = len(lengths) - budget
        victims = np.argsort(cost, kind="stable")[:excess] + 1

        remove = np.zeros(len(lengths), bool)
        remove[victims] = True
        remove &= ~np.concatenate(([False], remove[:-1]))

        gain = np.zeros(len(lengths), np.int32)
        np.add.at(gain, np.flatnonzero(remove) - 1, lengths[remove])
        lengths = (lengths + gain)[~remove]
        colours = colours[~remove]
        lengths, colours = _coalesce(lengths, colours)

    tokens = []
    for length, colour in zip(lengths.tolist(), colours.tolist()):
        while length > MAX_RUN:                       # split over-long runs
            tokens.append(tok_run(MAX_RUN, colour))
            length -= MAX_RUN
        tokens.append(tok_run(length, colour))
    return tokens


def encode_frame(frame, aspect, budget, pad_to=None, progress=0, first=False):
    """One decoded RGB frame -> the token list for one VGA frame."""
    tokens = []
    if first:
        ctrl = CTRL_VIDEO_EN | CTRL_SAVER_EN | CTRL_HOST_DISC
        if aspect == "16:9":
            ctrl |= CTRL_LETTERBOX
        tokens.append(tok_regwr(REG_CTRL, ctrl))
        tokens.append(tok_regwr(REG_BORDER, 0))
        tokens.append(tok_regwr(REG_STATE, ST_PLAYING))
    tokens.append(tok_regwr(REG_PROGRESS, progress & 0xFF))

    q = quantise(frame)
    top = LETTERBOX_TOP if aspect == "16:9" else 0

    for y in range(HEIGHT):
        if top <= y < top + q.shape[0]:
            line = encode_line(q[y - top], budget)
        else:
            line = []                                  # letterbox bar
        line.append(TOK_EOL)
        if pad_to is not None and len(line) < pad_to:
            line += [TOK_NOP] * (pad_to - len(line))
        tokens += line

    tokens.append(TOK_EOF)
    return tokens


# ---------------------------------------------------------------------------
# Hardware-faithful decoder, used by `preview`
# ---------------------------------------------------------------------------
def decode_tokens(tokens, border=0):
    """Model of src/rle_decoder.v: tokens -> a 640x480 palette image.

    Mirrors the hardware line-by-line: each visible line consumes tokens up to
    its EOL, surplus runs are dropped, and pixels the stream never described
    take the border colour.
    """
    img = np.full((HEIGHT, WIDTH), border, dtype=np.uint8)
    pos = 0
    for y in range(HEIGHT):
        x = 0
        while pos < len(tokens):
            tok = tokens[pos]
            if tok & 0x8000:
                length = ((tok >> 6) & 0x1FF) + 1
                colour = tok & 0x3F
                pos += 1
                if x < WIDTH:
                    end = min(x + length, WIDTH)
                    img[y, x:end] = colour
                x += length
                continue
            op = (tok >> 12) & 7
            pos += 1
            if op in (0, 1):                           # EOL / EOF
                break
            # REGWR / NOP: no effect on the picture model
    return img


def palette_to_rgb(img):
    r = ((img & 3) * 85).astype(np.uint8)
    g = (((img >> 2) & 3) * 85).astype(np.uint8)
    b = (((img >> 4) & 3) * 85).astype(np.uint8)
    return np.dstack((r, g, b))


def write_ppm(path, rgb):
    with open(path, "wb") as fh:
        fh.write(b"P6\n%d %d\n255\n" % (rgb.shape[1], rgb.shape[0]))
        fh.write(rgb.tobytes())


# ---------------------------------------------------------------------------
# Frame source
# ---------------------------------------------------------------------------
def frames(args):
    """Yield decoded RGB frames from ffmpeg."""
    cmd, height = ffmpeg_command(args.source, args.title, args.fps,
                                 args.aspect, args.start, args.filter or [])
    frame_bytes = WIDTH * height * 3
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, bufsize=frame_bytes * 4)
    try:
        while True:
            buf = proc.stdout.read(frame_bytes)
            if len(buf) < frame_bytes:
                return
            yield np.frombuffer(buf, np.uint8).reshape(height, WIDTH, 3)
    finally:
        proc.stdout.close()
        proc.terminate()
        proc.wait()


def pack(tokens):
    """Tokens -> big-endian bytes; the chip clocks each word in MSB first."""
    return struct.pack(f">{len(tokens)}H", *tokens)


# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
def cmd_titles(args):
    print(list_titles(args.source))
    return 0


def cmd_encode(args):
    pad_to = None if args.no_pad else args.budget + 1
    out = open(args.out, "wb")
    count = 0
    for frame in frames(args):
        if args.frames and count >= args.frames:
            break
        progress = int(255 * count / args.frames) if args.frames else 0
        tokens = encode_frame(frame, args.aspect, args.budget, pad_to,
                              progress, first=(count == 0))
        out.write(pack(tokens))
        count += 1
        if count % 30 == 0:
            print(f"\r{count} frames, {out.tell() / 1024:.0f} KiB", end="")
    out.close()
    per_frame = (pad_to * HEIGHT + 5) if pad_to else None
    print(f"\nwrote {args.out}: {count} frames"
          + (f", {per_frame} tokens/frame (fixed)" if per_frame else ""))
    return 0


def cmd_preview(args):
    os.makedirs(args.out_dir, exist_ok=True)
    count = 0
    for frame in frames(args):
        if args.frames and count >= args.frames:
            break
        tokens = encode_frame(frame, args.aspect, args.budget,
                              None, 0, first=(count == 0))
        img = decode_tokens(tokens)
        path = os.path.join(args.out_dir, f"frame{count:04d}.ppm")
        write_ppm(path, palette_to_rgb(img))
        runs = sum(1 for t in tokens if t & 0x8000)
        print(f"{path}: {len(tokens)} tokens, {runs} runs "
              f"({runs / HEIGHT:.1f} per line)")
        count += 1
    return 0


def cmd_play(args):
    try:
        import spidev
    except ImportError:
        sys.exit("spidev is required for `play`: pip install spidev")

    bus, dev = (int(x) for x in args.spi.split("."))
    spi = spidev.SpiDev()
    spi.open(bus, dev)
    spi.max_speed_hz = args.sclk
    spi.mode = 0

    vblank = None
    if args.vblank_chip is not None:
        try:
            import gpiod
            chip = gpiod.Chip(args.vblank_chip)
            vblank = chip.get_line(args.vblank_line)
            vblank.request(consumer="ttdvd", type=gpiod.LINE_REQ_EV_RISING_EDGE)
        except Exception as exc:                        # pragma: no cover
            print(f"vblank sync unavailable ({exc}); free-running at "
                  f"{args.fps} fps", file=sys.stderr)
            vblank = None

    pad_to = args.budget + 1
    period = 1.0 / 60.0
    next_frame = time.monotonic()
    count = 0

    for frame in frames(args):
        tokens = encode_frame(frame, args.aspect, args.budget, pad_to,
                              (count * 4) & 0xFF, first=(count == 0))
        data = pack(tokens)

        if vblank is not None:
            vblank.event_wait(sec=1)
            vblank.event_read()
        else:
            next_frame += period
            delay = next_frame - time.monotonic()
            if delay > 0:
                time.sleep(delay)
            else:
                next_frame = time.monotonic()

        # spidev caps a single transfer at `bufsiz` bytes (4096 by default;
        # raise it with `spidev.bufsiz=65536` on the kernel command line).
        for off in range(0, len(data), args.chunk):
            spi.writebytes2(data[off:off + args.chunk])
        count += 1

    spi.close()
    print(f"played {count} frames")
    return 0


# ---------------------------------------------------------------------------
def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    def common(p, need_source=True):
        p.add_argument("--source", required=need_source,
                       help="DVD device (/dev/sr0), mounted disc directory, "
                            "or any file ffmpeg can read")
        p.add_argument("--title", type=int, default=1,
                       help="DVD title number (disc sources only)")
        p.add_argument("--start", default=None, help="seek before decoding")
        p.add_argument("--fps", type=float, default=24,
                       help="frames decoded per second (default 24)")
        p.add_argument("--aspect", choices=("4:3", "16:9"), default="16:9",
                       help="16:9 letterboxes the picture on chip")
        p.add_argument("--budget", type=int, default=DEFAULT_BUDGET,
                       help=f"runs per scanline (default {DEFAULT_BUDGET}; "
                            f"use {PACED_BUDGET} with a fifo_ready-paced host)")
        p.add_argument("--frames", type=int, default=0,
                       help="stop after N frames (0 = all)")
        p.add_argument("--filter", action="append",
                       help="extra ffmpeg video filter, repeatable")

    p = sub.add_parser("titles", help="list the titles on a disc")
    p.add_argument("--source", required=True)
    p.set_defaults(func=cmd_titles)

    p = sub.add_parser("encode", help="write a token stream file")
    common(p)
    p.add_argument("--out", required=True)
    p.add_argument("--no-pad", action="store_true",
                   help="do not pad lines to a fixed token count")
    p.set_defaults(func=cmd_encode)

    p = sub.add_parser("preview", help="render what the chip will display")
    common(p)
    p.add_argument("--out-dir", default="preview")
    p.set_defaults(func=cmd_preview)

    p = sub.add_parser("play", help="stream over SPI in real time")
    common(p)
    p.add_argument("--spi", default="0.0", help="spidev bus.device")
    p.add_argument("--sclk", type=int, default=12_500_000)
    p.add_argument("--chunk", type=int, default=4096)
    p.add_argument("--vblank-chip", default=None,
                   help="gpiochip holding the chip's vblank pin, e.g. gpiochip0")
    p.add_argument("--vblank-line", type=int, default=17)
    p.set_defaults(func=cmd_play)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
