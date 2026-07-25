# DVD Video Player — Icepi Zero (Lattice ECP5-25F)

A video player built for the [Icepi Zero](https://github.com/cheyao/icepi-zero):
it hosts the USB drive itself and drives HDMI directly, so the whole player
lives on one FPGA.

```
   USB drive                      ECP5-25F                             HDMI
  ┌──────────┐   D+/D-   ┌────────────────────────────────────┐   TMDS  ┌───────┐
  │ mass     │──────────▶│ USB FS host ─▶ file reader          │        │ 640   │
  │ storage  │  12 Mbps  │        ↓                            │───────▶│ x480  │
  │ /optical │           │ RLE decoder ─▶ frame buffer ─▶ scan │  GPDI  │ 60 Hz │
  └──────────┘           │        OSD · letterbox · transport  │        └───────┘
                         └────────────────────────────────────┘
```

| | |
|---|---|
| Board | Icepi Zero, Lattice ECP5-25F, CABGA256 |
| Toolchain | yosys · nextpnr-ecp5 · prjtrellis · openFPGALoader |
| Output | 640×480 @ 60 Hz DVI over GPDI, 250 MHz TMDS bit clock |
| Frame buffer | 320×240 RGB332 in block RAM, doubled 2× on scan-out |
| Utilisation | 2085 / 24288 LUTs (8%), 38 / 56 BRAM, 1 of 2 PLLs |

## Build

```bash
make          # bitstream -> build/player.bit
make prog     # load into SRAM
make flash    # write to QSPI flash
make sim      # cocotb regression (15 tests)
make lint     # verilator
```

Timing closes with margin: the 250 MHz TMDS clock reaches 299 MHz, the 25 MHz
pixel domain 48 MHz.

## What is on the FPGA

| Block | |
|---|---|
| `rtl/hdmi/dvi_pll.v` | 50 MHz → 25 MHz pixel + 250 MHz bit clock (EHXPLLL) |
| `rtl/hdmi/tmds_encoder.v` | DVI 8b/10b: transition minimisation + DC balancing |
| `rtl/hdmi/hdmi_tx.v` | three encoders + 10:1 serialisers onto the GPDI pairs |
| `rtl/video/video_timing.v` | 640×480 @ 60 Hz |
| `rtl/video/framebuffer.v` | 320×240 RGB332, true dual port |
| `rtl/video/rle_frame_decoder.v` | run-length tokens → frame buffer writes |
| `rtl/video/scanout.v` | 2× doubling, colour bars, letterbox, OSD compositing |
| `rtl/video/osd.v` | transport icon + progress bar over dimmed video |
| `rtl/video/dvd_logo.v` | the bouncing DVD logo screensaver |
| `rtl/video/player_ctrl.v` | debounced buttons, transport state, control registers |
| `rtl/usb/usb_fs_sie.v` | USB 1.1 full-speed serial interface engine |

### The frame buffer changes the design

The Tiny Tapeout version had no memory, so the decoder had to produce a pixel
every 40 ns and the host had to re-send every frame at 60 Hz. Here a 320×240
RGB332 buffer fits in block RAM, so decode rate and refresh rate are separate
numbers: the decoder writes whenever tokens arrive and scan-out reads at 60 Hz
regardless. The per-line run budget that constrained picture quality is gone —
the only limit now is bytes per second across the USB link.

The buffer is single-buffered, so a frame that arrives slowly can tear. Double
buffering needs either 4 bpp with a palette or the on-board 32 MB SDRAM.

### Video format

16-bit tokens, produced by `host/dvd_stream.py`:

| Token | Meaning |
|---|---|
| `1_LLLLLLL_CCCCCCCC` | RUN — `L+1` pixels (1…128) of RGB332 colour `C` |
| `0_000_x…` | EOL — pad the rest of the line with the border colour |
| `0_001_x…` | EOF — end of frame |
| `0_010_AAAADDDDDDDD` | REGWR — write control register `A` |
| `0_011_x…` | NOP |

## Status

**Working and verified in simulation and through the build flow:**

- HDMI/DVI output, video timing, frame buffer, RLE decode, scan-out, OSD,
  screensaver, colour bars, letterbox, transport state machine — 6 cocotb tests
- USB full-speed serial interface engine: NRZI, bit stuffing, SYNC framing, EOP,
  and a receive DPLL — 9 cocotb tests, checked by having two SIEs talk to each
  other across a modelled bus
- Whole design synthesises, places, routes and packs, meeting timing

**Not built yet** — the layers between the SIE and the file reader:

- device enumeration (GET_DESCRIPTOR / SET_ADDRESS / SET_CONFIGURATION)
- bulk-only mass storage transport and the SCSI commands (READ CAPACITY,
  READ(10))
- ISO 9660 directory walk to locate the video file

Until those land, `rtl/video/demo_source.v` feeds the decoder a generated
animation so the whole display path runs on real hardware today.

## Honest limits

- **This does not play a retail DVD-Video disc.** Those hold MPEG-2 in VOB
  files, usually CSS-encrypted. An MPEG-2 decoder — variable-length decode,
  IDCT, motion compensation, reference frames — is a much larger core than this
  whole design and does not fit alongside it in a 24k-LUT ECP5. The player reads
  a pre-transcoded token file from the medium instead; `host/dvd_stream.py`
  produces it from a disc, a VOB or any file ffmpeg can read.
- **Full speed only.** D+/D− go straight to FPGA pins with no PHY, so the link
  is 12 Mbit/s and realistically about 1 MB/s of mass-storage throughput. High
  speed would need a ULPI PHY the board does not have. At 320×240 a typical
  frame is a few KB, so 24 fps fits comfortably — `dvd_stream.py rate` will tell
  you before you write the file.
- **USB host pull-downs.** `usb_pull_dp` / `usb_pull_dn` select the resistor
  network; the host-mode setting should be confirmed against the board
  schematic during bring-up.

## Host software

See [host/README.md](host/README.md). Quick look at what the FPGA will show,
with no hardware at all:

```bash
host/dvd_stream.py preview --source clip.mp4 --frames 3 --out-dir /tmp/preview
```

`preview` runs the encoded tokens back through a Python model of
`rle_frame_decoder.v`, including the RGB332 expansion `scanout.v` performs.

## Credits

Pin assignments and the PLL configuration come from the
[Icepi Zero board support package](https://github.com/cheyao/icepi-zero)
(Zlib / Solderpad).
