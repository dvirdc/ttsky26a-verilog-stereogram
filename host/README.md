# Host side: USB DVD drive → token stream

The chip cannot mount a disc or decode MPEG-2, so the host does everything up to
the point where pixels become cheap and hands the result over SPI.

```
USB DVD drive ──▶ ffmpeg ──▶ 640×480 RGB ──▶ 64-colour quantise ──▶ per-line RLE ──▶ SPI ──▶ chip
  UDF / VOB       dvdvideo                     {B,G,R} 2 bits          run budget      16-bit
                  demuxer                       per channel            per line        tokens
```

## Requirements

```bash
sudo apt install ffmpeg libdvdcss2      # libdvdcss only for encrypted retail discs
pip install numpy spidev                # spidev only for `play`
```

ffmpeg 6.1 or newer is needed for the `dvdvideo` demuxer, which handles UDF, title
selection and VOB concatenation. Any USB optical drive shows up as `/dev/sr0`.

## Commands

```bash
# What is on the disc?
./dvd_stream.py titles --source /dev/sr0

# Encode title 1 to a token stream file (for an RP2040 to play back)
./dvd_stream.py encode --source /dev/sr0 --title 1 --out title1.tts

# Render what the chip will actually display - no hardware needed.
# This runs the tokens back through a model of src/rle_decoder.v.
./dvd_stream.py preview --source title1.vob --frames 5 --out-dir /tmp/preview

# Stream to the chip in real time
./dvd_stream.py play --source /dev/sr0 --title 1 --spi 0.0 --vblank-chip gpiochip0
```

Any file ffmpeg can read works as a source, so you can develop without a drive:
`--source bigbuckbunny.mp4`.

## Wiring

| Chip pin | Direction | Host |
|---|---|---|
| `ui_in[0]` | in | SPI SCLK, mode 0, ≤ 12.5 MHz |
| `ui_in[1]` | in | SPI MOSI |
| `ui_in[2]` | in | SPI CS, active low |
| `ui_in[3..6]` | in | PLAY/PAUSE, STOP, NEXT, OSD buttons |
| `ui_in[7]` | in | DISC PRESENT — drive high once media is mounted |
| `uio_out[0]` | out | `vblank` — rising edge means "send the next frame" |
| `uio_out[1]` | out | `hblank` — line boundary, for per-line pacing |
| `uio_out[2]` | out | `fifo_ready` — token FIFO has room |
| `uio_out[3]` | out | `error` — the frame underran or overflowed |
| `uio_out[5:4]` | out | transport state: 00 no disc, 01 stopped, 10 playing, 11 paused |
| `uio_out[6]` | out | `next_req` — the user pressed NEXT CHAPTER; seek |

## Pacing: why the run budget matters

SCLK tops out at 12.5 MHz, so the link carries about 780,000 tokens/s while the
chip consumes pixels at 25 MHz. A run therefore has to cover ~32 pixels on
average. The encoder guarantees this per line rather than hoping for it: it
quantises the line, then drops runs cheapest-first (cost = run length × the
colour error dropping it causes) until the line fits the budget. Detail is lost
as posterisation spread across the whole line, not as a truncated right edge.

Two ways to pace the link:

**Unpaced (default, `--budget 12`).** Every line is padded to a fixed 13 tokens,
so a continuous stream at 12.5 MHz stays in lockstep with the pixel rate, and
the chip's 16-entry FIFO absorbs the jitter within a line. The host only needs
one GPIO read per frame — a `vblank` edge — and one big SPI write. This is what
`play` does, and it is why a plain Raspberry Pi can drive the chip.

**Paced (`--budget 25`).** A host that can watch `fifo_ready` and issue one DMA
per scanline can use the full link. On the Tiny Tapeout demo board this is a
PIO state machine on the RP2040 clocking out 16-bit words with a DMA channel
retriggered on each `hblank` edge. Double the runs per line, noticeably more
detail.

## Notes and limits

* **The chip has no frame buffer**, so the host re-sends the frame every VGA
  frame (60 Hz). Video only has to be *decoded* at its own rate — 24 fps is
  plenty — and the same compressed buffer is re-blasted in between.
* **Encoding cost.** Smooth frames encode in ~10 ms; pathological noise takes a
  couple of seconds. ffmpeg's `smartblur` pass before quantisation is not
  cosmetic — long runs are the scarce resource, so blurring first buys detail
  everywhere else.
* **No dithering.** Ordered or error-diffusion dithering would look better on a
  frame buffer but destroys run lengths, which costs far more here than it buys.
* **spidev transfer size.** A frame is ~12 KiB while `spidev` caps a single
  transfer at 4096 bytes by default; `play` chunks around this. Raising it
  (`spidev.bufsiz=65536` on the kernel command line) removes the inter-chunk
  gaps and the brief starvation they cause.
* **Encrypted discs.** ffmpeg reads CSS-protected discs only with `libdvdcss`
  installed. Region and copy protection are the host's problem, not the chip's.
