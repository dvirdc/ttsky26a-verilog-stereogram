# Host side: video → token stream for the Icepi Zero

The FPGA decodes run-length tokens in hardware, but it cannot demux UDF or
decode MPEG-2. This tool does that part once, offline, and writes a `.tts`
token file you put on the medium the player reads.

```
DVD / video file ──▶ ffmpeg ──▶ 320x240 RGB ──▶ RGB332 ──▶ per-line RLE ──▶ .tts
   UDF / VOB         dvdvideo                  quantise      16-bit tokens
                     demuxer
```

## Requirements

```bash
sudo apt install ffmpeg libdvdcss2      # libdvdcss only for encrypted retail discs
pip install numpy
```

ffmpeg 6.1 or newer is needed for the `dvdvideo` demuxer, which handles UDF,
title selection and VOB concatenation. A USB optical drive shows up as
`/dev/sr0`.

## Commands

```bash
# What is on the disc?
./dvd_stream.py titles --source /dev/sr0

# Encode title 1 to a token file
./dvd_stream.py encode --source /dev/sr0 --title 1 --out title1.tts

# Render exactly what the FPGA will display - no hardware needed.
# Runs the tokens back through a model of rtl/video/rle_frame_decoder.v.
./dvd_stream.py preview --source clip.mp4 --frames 5 --out-dir /tmp/preview

# Will it fit down the USB link?
./dvd_stream.py rate --source clip.mp4 --frames 120 --fps 24
```

Any file ffmpeg can read works as a source, so you can develop without a drive:
`--source bigbuckbunny.mp4`.

## What the FPGA expects

Geometry is 320x240 RGB332, doubled to 640x480 on output. A `16:9` source is
letterboxed into rows 30..209, which the FPGA blanks for free — those lines
cost one token each.

Token format, matching `rtl/video/rle_frame_decoder.v`:

| Token | Meaning |
|---|---|
| `1_LLLLLLL_CCCCCCCC` | RUN — `L+1` pixels (1…128) of RGB332 colour `C` |
| `0_000_x…` | EOL — pad the rest of the line with the border colour |
| `0_001_x…` | EOF — end of frame |
| `0_010_AAAADDDDDDDD` | REGWR — write control register `A` |
| `0_011_x…` | NOP |

## Bit rate is the only budget

The FPGA has a frame buffer, so there is no per-scanline deadline. What matters
is bytes per second: D+/D− go straight to FPGA pins with no PHY, so the link is
full-speed USB (12 Mbit/s) and mass storage sustains roughly 1 MB/s of that.
Check before writing the file:

```bash
./dvd_stream.py rate --source clip.mp4 --frames 120 --fps 24
```

If it reports TOO FAST, lower `--fps` or cap runs per line with `--budget 40`.
The cap drops runs cheapest-first — cost is a run's length times the colour
error dropping it causes — so a busy line posterises instead of losing its
right-hand side.

## Board wiring

| Board pin | |
|---|---|
| GPDI connector | HDMI out, 640x480 @ 60 Hz |
| USB port 0 (`usb_dp` / `usb_dn`, sites F15 / E16) | the drive to read from |
| `button[0]` | PLAY / PAUSE (active low) |
| `button[1]` | STOP (active low) |
| `led[0]` | PLL locked |
| `led[2:1]` | transport state |
| `led[3]` | frame heartbeat |

## Notes and limits

* **Encoding cost.** Smooth frames encode in ~10 ms; pathological noise takes a
  couple of seconds. ffmpeg's `smartblur` pass before quantisation is not
  cosmetic — long runs are what the file size is made of, so blurring first buys
  detail everywhere else.
* **No dithering.** It would look better on a frame buffer, but it destroys run
  lengths, which costs more here than it buys.
* **Encrypted discs.** ffmpeg reads CSS-protected discs only with `libdvdcss`
  installed. Region and copy protection are the host's problem, not the FPGA's.
