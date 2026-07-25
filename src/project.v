// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// ===========================================================================
//  DVD Video Player - VGA playback engine
// ===========================================================================
//
// The chip is the back end of a DVD player.  A host (RP2040 on the Tiny
// Tapeout demo board, or a Raspberry Pi) owns the USB DVD drive: it mounts the
// disc, reads the VOB title, decodes MPEG-2 and run-length encodes each
// scanline.  This chip owns everything from there to the monitor:
//
//   SPI tokens -> FIFO -> RLE video decoder -> aspect/letterbox -> OSD -> VGA
//
// plus the transport state machine (no disc / stopped / playing / paused), the
// colour-bar generator and the bouncing DVD logo screensaver, which all run
// with no host attached at all.
//
// ---- Outputs --------------------------------------------------------------
//  uo_out -> TinyVGA PMOD, 640x480 @ 60 Hz
//    [0] R1  [1] G1  [2] B1  [3] VSYNC
//    [4] R0  [5] G0  [6] B0  [7] HSYNC
//
// ---- Inputs ---------------------------------------------------------------
//  ui_in[0] SPI SCLK   (mode 0, MSB first, <= 12.5 MHz)
//  ui_in[1] SPI MOSI
//  ui_in[2] SPI CS_N
//  ui_in[3] PLAY/PAUSE button (active high)
//  ui_in[4] STOP button
//  ui_in[5] NEXT CHAPTER button
//  ui_in[6] OSD button
//  ui_in[7] DISC PRESENT (drive reports media loaded)
//
// ---- Status / pacing outputs (uio, all driven) ----------------------------
//  uio_out[0] vblank       high during vertical blanking - start of frame
//  uio_out[1] hblank       high during horizontal blanking - line boundary
//  uio_out[2] fifo_ready   token FIFO has room; host may send
//  uio_out[3] error        sticky underrun/overflow for the current frame
//  uio_out[4] state[0]
//  uio_out[5] state[1]     00=no disc 01=stopped 10=playing 11=paused
//  uio_out[6] next_req     user asked for the next chapter
//  uio_out[7] video_active high over the visible 640x480 area
//
// ---- Clock ----------------------------------------------------------------
//  50 MHz system clock; the 25 MHz pixel rate is a clock enable, so the whole
//  design is a single clock domain.

module tt_um_ttsky26a_dvd_player (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);
    localparam [1:0] ST_NO_DISC = 2'd0;
    localparam [1:0] ST_STOPPED = 2'd1;

    // ------------------------------------------------------------------
    // 25 MHz pixel enable
    // ------------------------------------------------------------------
    reg pix_en;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) pix_en <= 1'b0;
        else        pix_en <= ~pix_en;
    end

    // ------------------------------------------------------------------
    // VGA timing
    // ------------------------------------------------------------------
    wire [9:0] hcount, vcount;
    wire hsync, vsync, active, vblank;
    wire line_start, line_end, frame_start, vblank_start;

    vga_sync u_vga (
        .clk          (clk),
        .rst_n        (rst_n),
        .pix_en       (pix_en),
        .hcount       (hcount),
        .vcount       (vcount),
        .hsync        (hsync),
        .vsync        (vsync),
        .active       (active),
        .vblank       (vblank),
        .line_start   (line_start),
        .line_end     (line_end),
        .frame_start  (frame_start),
        .vblank_start (vblank_start)
    );

    wire hblank = (hcount >= 10'd640);

    // ------------------------------------------------------------------
    // SPI receiver -> token FIFO
    // ------------------------------------------------------------------
    wire [15:0] spi_word;
    wire        spi_valid;

    spi_rx u_spi (
        .clk        (clk),
        .rst_n      (rst_n),
        .spi_sclk   (ui_in[0]),
        .spi_mosi   (ui_in[1]),
        .spi_cs_n   (ui_in[2]),
        .word       (spi_word),
        .word_valid (spi_valid)
    );

    wire [15:0] tok_data;
    wire        tok_empty, tok_rd, fifo_ready, fifo_overflow;

    token_fifo #(.W(16), .AW(4)) u_fifo (
        .clk      (clk),
        .rst_n    (rst_n),
        .flush    (vblank_start),
        .wr_en    (spi_valid),
        .wr_data  (spi_word),
        .rd_en    (tok_rd),
        .rd_data  (tok_data),
        .empty    (tok_empty),
        .ready    (fifo_ready),
        .overflow (fifo_overflow)
    );

    // ------------------------------------------------------------------
    // Video decode
    // ------------------------------------------------------------------
    wire [5:0] video_pixel;
    wire       underrun;
    wire       reg_wr;
    wire [3:0] reg_addr;
    wire [7:0] reg_data;
    wire [5:0] border_colour;

    rle_decoder u_dec (
        .clk           (clk),
        .rst_n         (rst_n),
        .pix_en        (pix_en),
        .active        (active),
        .line_start    (line_start),
        .line_end      (line_end),
        .frame_flush   (vblank_start),
        .tok_valid     (!tok_empty),
        .tok_data      (tok_data),
        .tok_rd        (tok_rd),
        .border_colour (border_colour),
        .reg_wr        (reg_wr),
        .reg_addr      (reg_addr),
        .reg_data      (reg_data),
        .pixel         (video_pixel),
        .underrun      (underrun)
    );

    // ------------------------------------------------------------------
    // Transport control
    // ------------------------------------------------------------------
    wire [1:0] state;
    wire [7:0] ctrl;
    wire [7:0] progress;
    wire       osd_visible, next_req;

    player_ctrl u_ctrl (
        .clk           (clk),
        .rst_n         (rst_n),
        .btn_play      (ui_in[3]),
        .btn_stop      (ui_in[4]),
        .btn_next      (ui_in[5]),
        .btn_osd       (ui_in[6]),
        .disc_present  (ui_in[7]),
        .frame_start   (frame_start),
        .reg_wr        (reg_wr),
        .reg_addr      (reg_addr),
        .reg_data      (reg_data),
        .state         (state),
        .ctrl          (ctrl),
        .border_colour (border_colour),
        .progress      (progress),
        .osd_visible   (osd_visible),
        .next_req      (next_req)
    );

    wire video_en   = ctrl[0];
    wire letterbox  = ctrl[1];
    wire test_pat   = ctrl[4];
    wire saver_en   = ctrl[5];

    // ------------------------------------------------------------------
    // Screensaver + OSD
    // ------------------------------------------------------------------
    wire       logo_on;
    wire [5:0] logo_colour;

    dvd_logo u_logo (
        .clk         (clk),
        .rst_n       (rst_n),
        .frame_start (frame_start),
        .hcount      (hcount),
        .vcount      (vcount),
        .on          (logo_on),
        .colour      (logo_colour)
    );

    wire       osd_band, osd_draw;
    wire [5:0] osd_colour;

    osd u_osd (
        .hcount   (hcount),
        .vcount   (vcount),
        .state    (state),
        .progress (progress),
        .band     (osd_band),
        .draw     (osd_draw),
        .colour   (osd_colour)
    );

    // ------------------------------------------------------------------
    // Colour bars: eight 80-pixel bars across the visible line.
    // Colour format is {B[1:0], G[1:0], R[1:0]}.
    // ------------------------------------------------------------------
    reg [6:0] bar_cnt;
    reg [2:0] bar_idx;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bar_cnt <= 7'd0;
            bar_idx <= 3'd0;
        end else if (line_start) begin
            bar_cnt <= 7'd1;          // pixel 0 of bar 0 is being emitted now
            bar_idx <= 3'd0;
        end else if (pix_en && active) begin
            if (bar_cnt == 7'd79) begin
                bar_cnt <= 7'd0;
                bar_idx <= bar_idx + 3'd1;
            end else begin
                bar_cnt <= bar_cnt + 7'd1;
            end
        end
    end

    reg [5:0] bars;
    always @(*) begin
        case (bar_idx)
            3'd0:    bars = 6'b111111;   // white
            3'd1:    bars = 6'b001111;   // yellow
            3'd2:    bars = 6'b111100;   // cyan
            3'd3:    bars = 6'b001100;   // green
            3'd4:    bars = 6'b110011;   // magenta
            3'd5:    bars = 6'b000011;   // red
            3'd6:    bars = 6'b110000;   // blue
            default: bars = 6'b000000;   // black
        endcase
    end

    // ------------------------------------------------------------------
    // Source select
    // ------------------------------------------------------------------
    reg [5:0] source;
    always @(*) begin
        if (test_pat || state == ST_NO_DISC)
            source = bars;
        else if (state == ST_STOPPED)
            source = (saver_en && logo_on) ? logo_colour : 6'b000000;
        else
            source = video_en ? video_pixel : 6'b000000;
    end

    // 16:9 anamorphic titles are letterboxed into the 4:3 frame: 640x360
    // active picture with 60 black lines top and bottom.
    wire in_bars = letterbox && ((vcount < 10'd60) || (vcount >= 10'd420));
    wire [5:0] framed = in_bars ? 6'b000000 : source;

    // OSD band dims the picture underneath it (each channel >> 1).
    wire [5:0] dimmed = {1'b0, framed[5], 1'b0, framed[3], 1'b0, framed[1]};

    reg [5:0] composed;
    always @(*) begin
        if (osd_visible && osd_draw)
            composed = osd_colour;
        else if (osd_visible && osd_band)
            composed = dimmed;
        else
            composed = framed;
    end

    // ------------------------------------------------------------------
    // Registered VGA output
    // ------------------------------------------------------------------
    reg [5:0] rgb_q;
    reg       hsync_q, vsync_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rgb_q   <= 6'd0;
            hsync_q <= 1'b1;
            vsync_q <= 1'b1;
        end else if (pix_en) begin
            rgb_q   <= active ? composed : 6'd0;
            hsync_q <= hsync;
            vsync_q <= vsync;
        end
    end

    // TinyVGA PMOD: [0]=R1 [1]=G1 [2]=B1 [3]=VSYNC [4]=R0 [5]=G0 [6]=B0 [7]=HSYNC
    assign uo_out = {hsync_q, rgb_q[4], rgb_q[2], rgb_q[0],
                     vsync_q, rgb_q[5], rgb_q[3], rgb_q[1]};

    // ------------------------------------------------------------------
    // Status / pacing outputs
    // ------------------------------------------------------------------
    assign uio_out = {active, next_req, state[1], state[0],
                      underrun | fifo_overflow, fifo_ready, hblank, vblank};
    assign uio_oe  = 8'hFF;

    wire _unused = &{ena, uio_in, 1'b0};

endmodule
