<!---
This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.
-->

## How it works

This chip is the **back end of a DVD player**: everything from a compressed video stream to the pixels on a VGA monitor, plus the transport controls and on-screen display.

### Why the chip is only half the player

A DVD player is two very different machines glued together. The front end mounts the disc over USB, walks the UDF filesystem, demuxes the MPEG-2 program stream and runs an IDCT-based video decoder — millions of gates, megabytes of reference frames, and an analogue USB PHY. None of that fits on a Tiny Tapeout tile, and the chip has 8 input pins and no RAM.

The back end is the part that *does* fit, and it is the part that has to be real-time: expanding a compressed line into pixels at exactly the right instant, generating video timing, overlaying the OSD. So the split is the same one consumer players use between their decoder SoC and their video back end:

```
   USB DVD drive                    Host (RP2040 / Raspberry Pi)                 This chip                 Monitor
  ┌──────────────┐   USB MSC   ┌───────────────────────────────┐   SPI    ┌─────────────────────────┐   ┌────────┐
  │  /dev/sr0    │────────────▶│ UDF mount → VOB → MPEG-2      │─────────▶│ SPI RX → token FIFO     │   │        │
  │  UDF / VOB   │             │ decode → 640×480 → 64 colours │  16-bit  │   ↓                     │──▶│  VGA   │
  │              │             │ → run-length encode per line  │  tokens  │ RLE video decoder       │   │ 640×480│
  └──────────────┘             └───────────────────────────────┘          │   ↓                     │   │  60 Hz │
                                    ▲  status / pacing                    │ letterbox → OSD → PMOD  │   │        │
                                    └─────────────────────────────────────│ transport state machine │   └────────┘
                                              uio[7:0]                    └─────────────────────────┘
```

`host/dvd_stream.py` is the complete host side: it drives ffmpeg's `dvdvideo` demuxer against a real USB DVD drive and produces the token stream.

### The video codec

Video arrives as a stream of 16-bit tokens describing one scanline at a time — the same run-length idea DVD sub-picture units use, which is exactly what suits a chip with no frame buffer:

| Token | Meaning |
|---|---|
| `1_LLLLLLLLL_CCCCCC` | **RUN** — emit `L+1` pixels (1…512) of colour `C` |
| `0_000_xxxxxxxxxxxx` | **EOL** — end of line; the rest of the line takes the border colour |
| `0_001_xxxxxxxxxxxx` | **EOF** — end of frame marker |
| `0_010_AAAADDDDDDDD` | **REGWR** — write control register `A` with `D` |
| `0_011_xxxxxxxxxxxx` | **NOP** — padding |

The decoder holds exactly one run plus one preloaded run for the next line — 35 flip-flops of state, no line buffer. Tokens are only popped on system-clock cycles where no pixel is being emitted, and since the 25 MHz pixel rate is a clock enable on a 50 MHz clock there is always a free cycle per pixel.

**Every line resynchronises.** A line that is under-described ends early and the remaining pixels take the border colour; a line that is over-described has its surplus dropped until the next `EOL`. At the start of vertical blanking the FIFO is flushed and the decoder re-armed. A corrupt or late token can therefore damage one line, never the frame geometry.

### Link budget

SCLK is limited to 12.5 MHz (the receiver oversamples in the 50 MHz domain), giving 780,000 tokens/s against a 25 MHz pixel rate — so a run has to average about 32 pixels. The host encoder enforces this directly: each line is quantised to the 64-colour palette and then reduced to a fixed **run budget**, dropping runs cheapest-first, where cost is a run's length times the colour error dropping it introduces. Busy content becomes posterised rather than losing the right-hand side of every line.

| Host pacing | Budget | Suits |
|---|---|---|
| Continuous stream, one SPI write per frame, synced on `vblank` | 12 runs/line | Raspberry Pi with `spidev` |
| Per-line, gated on `fifo_ready` | ~25 runs/line | RP2040 PIO on the TT demo board |

### On-chip video features

* **Colour bars** whenever no media is loaded — eight 80-pixel SMPTE-style bars.
* **Bouncing DVD logo screensaver** while stopped: a 128×64 logo that moves one step per frame and changes colour on every wall hit. It needs no host at all, so it doubles as a bring-up test — if the logo bounces, clock, reset, timing and the VGA PMOD are all good.
* **16:9 letterbox** for anamorphic titles: the picture is confined to lines 60…419 with black bars. Blanked lines cost the host one token each.
* **On-screen display**: a 32-pixel band across the bottom with a transport icon (no-disc / stop / play / pause) and a progress bar filled from the `PROGRESS` register. The video underneath is dimmed one bit per channel so the OSD stays readable. It auto-hides a configurable number of frames after the last event.

### Transport state machine

```
          ┌──────────┐  disc present   ┌──────────┐  play   ┌──────────┐
          │ NO DISC  │────────────────▶│ STOPPED  │────────▶│ PLAYING  │
          │colour bar│◀────────────────│screensaver│◀── stop │  video   │
          └──────────┘   disc removed  └──────────┘         └────┬─────┘
                                            ▲                play│▲ play
                                            │      stop          ▼│
                                            └───────────────┌──────────┐
                                                            │  PAUSED  │
                                                            └──────────┘
```

Buttons are debounced by sampling on a 1.3 ms tick. The host can also drive the state directly by writing the `STATE` register, and it reads the current state back on `uio[5:4]` so it knows whether to keep streaming.

### Control registers

Written with the `REGWR` token, so the host needs no second interface.

| Addr | Name | Bits |
|---|---|---|
| 0 | `CTRL` | 0 video_en · 1 letterbox · 2 osd_force · 3 osd_off · 4 test_pattern · 5 screensaver_en · 6 host_disc |
| 1 | `BORDER` | `[5:0]` colour for pixels the stream did not describe |
| 2 | `PROGRESS` | `[7:0]` position through the title, drives the OSD bar |
| 3 | `STATE` | `[1:0]` force the transport state |
| 4 | `OSD_HOLD` | `[7:0]` frames the OSD stays up after an event (default 120) |

`CTRL` resets to `0x21` — video enabled, screensaver enabled.

## How to test

### With nothing but the chip

Plug a TinyVGA PMOD into `uo_out` and power up. With `ui_in[7]` (DISC PRESENT) low you get colour bars and the OSD's hollow-box "no disc" icon. Pull `ui_in[7]` high and the display switches to the bouncing DVD logo; press PLAY (`ui_in[3]`) and the OSD icon becomes a play triangle. No host, no SPI, no software.

### With a host

1. Wire SPI: host SCLK → `ui_in[0]`, MOSI → `ui_in[1]`, CS → `ui_in[2]`. Mode 0, MSB first, ≤ 12.5 MHz.
2. Wire status back: `uio_out[0]` (vblank) → a host GPIO; optionally `uio_out[2]` (fifo_ready) and `uio_out[5:4]` (state).
3. Drive `ui_in[7]` high from the host when a disc is mounted.
4. Run the encoder:

```bash
# what is on the disc?
host/dvd_stream.py titles --source /dev/sr0

# see what the chip will show, without any hardware
host/dvd_stream.py preview --source /dev/sr0 --title 1 --frames 5 --out-dir /tmp/preview

# play it
host/dvd_stream.py play --source /dev/sr0 --title 1 --spi 0.0 --vblank-chip gpiochip0
```

The host must re-send the frame every VGA frame — the chip has no frame buffer — but it only has to *decode* video at its own rate, typically 24 fps, and re-blast the same compressed buffer at 60 Hz.

### Simulation

`make -C test` runs 15 cocotb tests covering VGA timing, the colour bars, the transport state machine, RLE decode, short-line and over-long-line handling, the underrun flag, letterbox and the OSD. The last one runs a line through **both** `host/dvd_stream.py`'s encoder and the RTL and requires the pictures to match.

## External hardware

### Required

* **TinyVGA PMOD** on `uo_out` — 2 bits per channel plus sync, into any VGA monitor.
* **A host with SPI**: the RP2040 on the Tiny Tapeout demo board, or a Raspberry Pi.
* **A USB DVD drive** — any USB mass-storage optical drive. On a Pi it appears as `/dev/sr0`.
* Encrypted retail discs need `libdvdcss` installed for ffmpeg to read them; unencrypted and self-authored discs need nothing extra.

### Optional

* Four push buttons on `ui_in[6:3]` for PLAY/PAUSE, STOP, NEXT CHAPTER and OSD — the Tiny Tapeout input PMOD or plain switches both work.
* Without a DVD drive, any video file works as a source: `--source movie.mp4`.
