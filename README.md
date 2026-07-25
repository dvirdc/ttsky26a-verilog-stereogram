![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# DVD Video Player — Tiny Tapeout VGA playback engine

A DVD player split the way real players split it: a host owns the USB drive and
the MPEG-2 decoder, and this chip owns everything from the compressed stream to
the monitor — real-time video decode, VGA timing, letterbox, on-screen display
and the transport state machine.

- [Project datasheet](docs/info.md)
- [Host software: USB DVD drive → token stream](host/README.md)

```
   USB DVD drive              Host (RP2040 / Raspberry Pi)              This chip              Monitor
  ┌──────────────┐  USB MSC  ┌──────────────────────────────┐  SPI   ┌──────────────────────┐  ┌───────┐
  │  /dev/sr0    │──────────▶│ UDF → VOB → MPEG-2 decode →  │───────▶│ SPI RX → FIFO →      │  │  VGA  │
  │  UDF / VOB   │           │ 640×480 → 64 colours → RLE   │ 16-bit │ RLE decoder → OSD    │─▶│640×480│
  └──────────────┘           └──────────────────────────────┘ tokens │ transport control    │  │ 60 Hz │
                                  ▲   status / pacing                └──────────────────────┘  └───────┘
                                  └───────────────────────────────────────────┘
```

## What is on the chip

| Block | What it does |
|---|---|
| `spi_rx.v` | SPI mode-0 receiver, 16-bit tokens, re-aligns on every chip select |
| `token_fifo.v` | 16-entry token FIFO, flushed each frame, sticky overflow flag |
| `rle_decoder.v` | Expands run-length tokens to pixels at 25 MHz with no frame buffer; every line resynchronises |
| `vga_sync.v` | 640×480 @ 60 Hz timing, single clock domain via a pixel clock enable |
| `osd.v` | Transport icon and progress bar over dimmed video |
| `dvd_logo.v` | The bouncing DVD logo screensaver |
| `player_ctrl.v` | Debounced buttons, no-disc/stopped/playing/paused state machine, control registers |
| `project.v` | Colour bars, source select, letterbox, compositing, TinyVGA PMOD output |

## Try it without hardware

```bash
make -C test                                    # 15 cocotb tests, ~2.5 minutes
host/dvd_stream.py preview --source clip.mp4 --frames 3 --out-dir /tmp/preview
```

`preview` runs the encoded tokens back through a model of `rle_decoder.v` and
writes the exact picture the chip will produce. One of the cocotb tests pushes
the same encoder output through the RTL and requires the two to agree.

## Try it with hardware

Plug a TinyVGA PMOD into `uo_out` and power up: colour bars and a "no disc" icon.
Pull `ui_in[7]` high and the DVD logo starts bouncing. No host required.

For video, see [host/README.md](host/README.md).

## Resources

- [Tiny Tapeout FAQ](https://tinytapeout.com/faq/)
- [Digital design lessons](https://tinytapeout.com/digital_design/)
- [Join the community](https://tinytapeout.com/discord)
