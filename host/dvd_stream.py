#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025 dvirdc
# SPDX-License-Identifier: Apache-2.0
"""DVD -> Icepi Zero video-player token stream.

This is the host half of the player.  The chip cannot mount a disc or decode
MPEG-2, so the host owns the USB DVD drive and does everything up to the point
where pixels become cheap:

    USB DVD drive -> ffmpeg (UDF/VOB demux, MPEG-2 decode, scale to 320x240)
                  -> RGB332 quantisation
                  -> per-scanline run-length encoding
                  -> a .tts token file the FPGA reads back over USB

The FPGA has a frame buffer, so there is no per-line timing deadline any more:
the only budget is bytes per second across a full-speed USB link (~1 MB/s).

Three modes:

    encode    write the token stream to a .tts file to put on the media
    preview   decode the token stream the same way the hardware does and write
              PPM frames, so you can see exactly what the monitor will show
    rate      report the bit rate an encode would need across the USB link

Examples
--------
  # What is on the disc?
  ./dvd_stream.py titles --source /dev/sr0

  # Encode title 1 of a real DVD to a token stream
  ./dvd_stream.py encode --source /dev/sr0 --title 1 --out title1.tts

  # See what it will look like without any hardware
  ./dvd_stream.py preview --source movie.mp4 --frames 5 --out-dir /tmp/preview

  # Will it fit down a 12 Mbit/s full-speed link?
  ./dvd_stream.py rate --source /dev/sr0 --title 1 --frames 120
"""

import argparse
import os
import struct
import subprocess
import sys

try:
    import numpy as np
except ImportError:                                     # pragma: no cover
    sys.exit("numpy is required: pip install numpy")

# ---------------------------------------------------------------------------
# Geometry and link budget
# ---------------------------------------------------------------------------
# The frame buffer is 320x240 and the display doubles it to 640x480.
WIDTH, HEIGHT = 320, 240
LETTERBOX_TOP, LETTERBOX_BOT = 30, 210      # 16:9 picture rows on a 4:3 frame

# A frame buffer means runs per line are not rationed by the pixel clock any
# more.  0 disables the budget entirely; set one only to hit a bit rate.
DEFAULT_BUDGET = 0

# Full-speed USB is 12 Mbit/s on the wire, and a bulk-only mass storage
# transfer realistically sustains around 1 MB/s of that.
USB_FS_BYTES_PER_SEC = 1_000_000

# ---------------------------------------------------------------------------
# Token encoding (must match rtl/video/rle_frame_decoder.v)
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

MAX_RUN = 128            # the RUN token carries a 7-bit length


def tok_run(length, colour):
    """RUN token: `length` (1..128) pixels of RGB332 `colour`."""
    return 0x8000 | ((length - 1) << 8) | (colour & 0xFF)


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
    """RGB24 -> RGB332, the frame buffer's pixel format."""
    r = (frame[:, :, 0].astype(np.uint16) * 7 + 127) // 255
    g = (frame[:, :, 1].astype(np.uint16) * 7 + 127) // 255
    b = (frame[:, :, 2].astype(np.uint16) * 3 + 127) // 255
    return ((r << 5) | (g << 2) | b).astype(np.uint8)


def colour_distance(a, b):
    """Rough perceptual distance between RGB332 entries (vectorised)."""
    a = a.astype(np.int16)
    b = b.astype(np.int16)
    dr = (a >> 5) - (b >> 5)
    dg = ((a >> 2) & 7) - ((b >> 2) & 7)
    db = (a & 3) - (b & 3)
    return 3 * dr * dr + 6 * dg * dg + db * db


def _coalesce(lengths, colours):
    """Merge neighbouring runs that ended up the same colour."""
    if len(colours) < 2:
        return lengths, colours
    keep = np.concatenate(([True], colours[1:] != colours[:-1]))
    idx = np.flatnonzero(keep)
    return np.add.reduceat(lengths, idx), colours[idx]


def encode_line(row, budget):
    """Run-length encode one row into at most `budget` runs (0 = no cap).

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

    while budget and len(lengths) > budget:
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


def encode_frame(frame, aspect, budget, progress=0, first=False):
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
                length = ((tok >> 8) & 0x7F) + 1
                colour = tok & 0xFF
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
    """RGB332 -> RGB888, exactly as scanout.v expands it."""
    r3 = (img >> 5) & 7
    g3 = (img >> 2) & 7
    b2 = img & 3
    r = ((r3 << 5) | (r3 << 2) | (r3 >> 1)).astype(np.uint8)
    g = ((g3 << 5) | (g3 << 2) | (g3 >> 1)).astype(np.uint8)
    b = ((b2 << 6) | (b2 << 4) | (b2 << 2) | b2).astype(np.uint8)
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
    out = open(args.out, "wb")
    count = 0
    for frame in frames(args):
        if args.frames and count >= args.frames:
            break
        progress = int(255 * count / args.frames) if args.frames else 0
        tokens = encode_frame(frame, args.aspect, args.budget,
                              progress, first=(count == 0))
        out.write(pack(tokens))
        count += 1
        if count % 30 == 0:
            print(f"\r{count} frames, {out.tell() / 1024:.0f} KiB", end="")
    out.close()
    size = os.path.getsize(args.out)
    rate = size / count * args.fps if count else 0
    print(f"\nwrote {args.out}: {count} frames, {size / 1024:.0f} KiB, "
          f"{rate / 1000:.0f} kB/s at {args.fps} fps")
    if rate > USB_FS_BYTES_PER_SEC:
        print(f"  warning: above the ~{USB_FS_BYTES_PER_SEC // 1000} kB/s a "
              f"full-speed link sustains; lower --fps or set --budget")
    return 0


def cmd_preview(args):
    os.makedirs(args.out_dir, exist_ok=True)
    count = 0
    for frame in frames(args):
        if args.frames and count >= args.frames:
            break
        tokens = encode_frame(frame, args.aspect, args.budget,
                              0, first=(count == 0))
        img = decode_tokens(tokens)
        path = os.path.join(args.out_dir, f"frame{count:04d}.ppm")
        write_ppm(path, palette_to_rgb(img))
        runs = sum(1 for t in tokens if t & 0x8000)
        print(f"{path}: {len(tokens)} tokens, {runs} runs "
              f"({runs / HEIGHT:.1f} per line)")
        count += 1
    return 0


def cmd_rate(args):
    """Measure what the encode would cost across the USB link."""
    total, count, worst = 0, 0, 0
    for frame in frames(args):
        if args.frames and count >= args.frames:
            break
        tokens = encode_frame(frame, args.aspect, args.budget,
                              0, first=(count == 0))
        size = 2 * len(tokens)
        total += size
        worst = max(worst, size)
        count += 1

    if not count:
        sys.exit("no frames decoded")

    mean = total / count
    rate = mean * args.fps
    print(f"{count} frames at {args.fps} fps")
    print(f"  mean {mean / 1024:6.1f} KiB/frame   peak {worst / 1024:6.1f} KiB")
    print(f"  {rate / 1000:.0f} kB/s = {rate * 8 / 1e6:.2f} Mbit/s")
    budget = USB_FS_BYTES_PER_SEC
    print(f"  full-speed USB sustains about {budget // 1000} kB/s: "
          f"{'FITS' if rate <= budget else 'TOO FAST'}")
    if rate > budget:
        print(f"  try --fps {max(1, int(args.fps * budget / rate))} "
              f"or --budget 40")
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
                       help="cap runs per scanline (0 = no cap); lower it to "
                            "fit a tighter bit rate")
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
    p.set_defaults(func=cmd_encode)

    p = sub.add_parser("preview", help="render what the chip will display")
    common(p)
    p.add_argument("--out-dir", default="preview")
    p.set_defaults(func=cmd_preview)

    p = sub.add_parser("rate", help="report the bit rate an encode needs")
    common(p)
    p.set_defaults(func=cmd_rate)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
