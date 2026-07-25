// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// ===========================================================================
//  DVD Video Player - Icepi Zero (Lattice ECP5-25F)
// ===========================================================================
//
// Board top level.  Unlike the Tiny Tapeout version, this FPGA can host the
// USB drive itself and drive HDMI directly, so the whole player lives on one
// chip:
//
//   USB drive -> USB FS host -> mass storage -> file reader
//             -> RLE video decoder -> frame buffer -> scan-out -> DVI/HDMI
//
// Clocks (one PLL):
//   clk        50 MHz  board MEMS oscillator
//   clk_pixel  25 MHz  everything in the video and player domain
//   clk_bit   250 MHz  TMDS serialisers only
//
// The USB host will add a second PLL at 60 MHz; only the serial interface
// engine runs there, crossing into this domain through a token FIFO.

module top (
    input  wire       clk,            // 50 MHz, site M1
    input  wire [1:0] button,         // active low, sites C4 / C5
    output wire [4:0] led,            // sites E13 D14 E12 C13 D13
    output wire [3:0] gpdi_dp         // GPDI/HDMI, {clk, red, green, blue}
);
    localparam FB_W = 320;
    localparam FB_H = 240;

    // ------------------------------------------------------------------
    // Clocks and reset
    // ------------------------------------------------------------------
    wire clk_pixel, clk_bit, pll_locked;

    dvi_pll u_pll (
        .clk_in    (clk),
        .clk_pixel (clk_pixel),
        .clk_bit   (clk_bit),
        .locked    (pll_locked)
    );

    // Release reset a few cycles after the PLL locks.
    reg [3:0] reset_cnt;
    reg       rst_n;

    always @(posedge clk_pixel or negedge pll_locked) begin
        if (!pll_locked) begin
            reset_cnt <= 4'd0;
            rst_n     <= 1'b0;
        end else if (reset_cnt != 4'd15) begin
            reset_cnt <= reset_cnt + 4'd1;
            rst_n     <= 1'b0;
        end else begin
            rst_n <= 1'b1;
        end
    end

    // ------------------------------------------------------------------
    // Video timing
    // ------------------------------------------------------------------
    wire [9:0] hcount, vcount;
    wire       hsync_raw, vsync_raw, de_raw, vblank, frame_start;

    video_timing u_timing (
        .clk         (clk_pixel),
        .rst_n       (rst_n),
        .hcount      (hcount),
        .vcount      (vcount),
        .hsync       (hsync_raw),
        .vsync       (vsync_raw),
        .de          (de_raw),
        .vblank      (vblank),
        .frame_start (frame_start)
    );

    // ------------------------------------------------------------------
    // Token source.  The USB mass-storage file reader replaces this; until a
    // device is attached the built-in demo stream exercises the whole path.
    // ------------------------------------------------------------------
    wire        tok_valid, tok_ready;
    wire [15:0] tok_data;
    wire        media_ready = 1'b1;      // demo source is always "loaded"

    demo_source #(.FB_W(FB_W), .FB_H(FB_H)) u_source (
        .clk       (clk_pixel),
        .rst_n     (rst_n),
        .enable    (media_ready),
        .tok_valid (tok_valid),
        .tok_data  (tok_data),
        .tok_ready (tok_ready)
    );

    // ------------------------------------------------------------------
    // Decode into the frame buffer
    // ------------------------------------------------------------------
    wire        fb_we;
    wire [16:0] fb_waddr, fb_raddr;
    wire [7:0]  fb_wdata, fb_rdata;
    wire        reg_wr;
    wire [3:0]  reg_addr;
    wire [7:0]  reg_data;
    wire        frame_done;
    wire [7:0]  border_colour;

    rle_frame_decoder #(.FB_W(FB_W), .FB_H(FB_H)) u_decoder (
        .clk           (clk_pixel),
        .rst_n         (rst_n),
        .tok_valid     (tok_valid),
        .tok_data      (tok_data),
        .tok_ready     (tok_ready),
        .fb_we         (fb_we),
        .fb_addr       (fb_waddr),
        .fb_data       (fb_wdata),
        .border_colour (border_colour),
        .reg_wr        (reg_wr),
        .reg_addr      (reg_addr),
        .reg_data      (reg_data),
        .frame_done    (frame_done)
    );

    framebuffer #(.FB_W(FB_W), .FB_H(FB_H)) u_fb (
        .wclk  (clk_pixel),
        .we    (fb_we),
        .waddr (fb_waddr),
        .wdata (fb_wdata),
        .rclk  (clk_pixel),
        .raddr (fb_raddr),
        .rdata (fb_rdata)
    );

    // ------------------------------------------------------------------
    // Transport control
    // ------------------------------------------------------------------
    wire [1:0] state;
    wire [7:0] ctrl, progress;
    wire       osd_visible, next_req;

    // Board buttons are active low.
    wire btn_play = ~button[0];
    wire btn_stop = ~button[1];

    player_ctrl u_ctrl (
        .clk           (clk_pixel),
        .rst_n         (rst_n),
        .btn_play      (btn_play),
        .btn_stop      (btn_stop),
        .btn_next      (1'b0),
        .btn_osd       (1'b0),
        .disc_present  (media_ready),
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

    // ------------------------------------------------------------------
    // Scan-out and HDMI
    // ------------------------------------------------------------------
    wire [7:0] red, green, blue;
    wire       hsync, vsync, de;

    scanout #(.FB_W(FB_W), .FB_H(FB_H)) u_scanout (
        .clk           (clk_pixel),
        .rst_n         (rst_n),
        .hcount        (hcount),
        .vcount        (vcount),
        .hsync_in      (hsync_raw),
        .vsync_in      (vsync_raw),
        .de_in         (de_raw),
        .fb_addr       (fb_raddr),
        .fb_data       (fb_rdata),
        .state         (state),
        .ctrl          (ctrl),
        .border_colour (border_colour),
        .progress      (progress),
        .osd_visible   (osd_visible),
        .frame_start   (frame_start),
        .red           (red),
        .green         (green),
        .blue          (blue),
        .hsync         (hsync),
        .vsync         (vsync),
        .de            (de)
    );

    hdmi_tx u_hdmi (
        .clk_pixel (clk_pixel),
        .clk_bit   (clk_bit),
        .red       (red),
        .green     (green),
        .blue      (blue),
        .hsync     (hsync),
        .vsync     (vsync),
        .de        (de),
        .gpdi_dp   (gpdi_dp)
    );

    // ------------------------------------------------------------------
    // Status LEDs
    // ------------------------------------------------------------------
    reg heartbeat;
    always @(posedge clk_pixel or negedge rst_n) begin
        if (!rst_n)          heartbeat <= 1'b0;
        else if (frame_done) heartbeat <= ~heartbeat;
    end

    assign led = {next_req, heartbeat, state[1], state[0], pll_locked};

    wire _unused = &{vblank, 1'b0};

endmodule
