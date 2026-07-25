// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// Display scan-out: frame buffer -> RGB888 for the DVI transmitter.
//
// Reads the 320x240 frame buffer with 2x pixel doubling to fill 640x480,
// selects between the decoded picture, the colour bars and the screensaver
// according to the transport state, applies the 16:9 letterbox and composites
// the OSD on top.
//
// Two pipeline stages, because the block RAM read is registered:
//   stage 0  address from (hcount, vcount)
//   stage 1  frame buffer data valid; OSD and logo evaluated on the delayed
//            coordinates
//   stage 2  final RGB888 registered out
// The sync signals are delayed by the same two clocks.

module scanout #(
    parameter FB_W = 320,
    parameter FB_H = 240
) (
    input  wire        clk,          // pixel clock
    input  wire        rst_n,

    // Timing in
    input  wire [9:0]  hcount,
    input  wire [9:0]  vcount,
    input  wire        hsync_in,
    input  wire        vsync_in,
    input  wire        de_in,

    // Frame buffer read port
    output wire [16:0] fb_addr,
    input  wire [7:0]  fb_data,

    // Player state (already synchronised into this clock domain)
    input  wire [1:0]  state,
    input  wire [7:0]  ctrl,
    input  wire [7:0]  border_colour,
    input  wire [7:0]  progress,
    input  wire        osd_visible,
    input  wire        frame_start,

    // Video out
    output reg  [7:0]  red,
    output reg  [7:0]  green,
    output reg  [7:0]  blue,
    output reg         hsync,
    output reg         vsync,
    output reg         de
);
    localparam [1:0] ST_NO_DISC = 2'd0;
    localparam [1:0] ST_STOPPED = 2'd1;

    wire video_en  = ctrl[0];
    wire letterbox = ctrl[1];
    wire test_pat  = ctrl[4];
    wire saver_en  = ctrl[5];

    // ---------------------------------------------------------------
    // Stage 0: frame buffer address, 2x pixel doubling
    //   addr = (vcount>>1) * 320 + (hcount>>1) = (y<<8) + (y<<6) + x
    // ---------------------------------------------------------------
    wire [8:0] fb_y = vcount[9:1];
    wire [8:0] fb_x = hcount[9:1];

    assign fb_addr = {fb_y, 8'd0} + {2'b0, fb_y, 6'd0} + {8'd0, fb_x};

    // ---------------------------------------------------------------
    // Stage 1: delayed coordinates and sync
    // ---------------------------------------------------------------
    reg [9:0] h1, v1;
    reg       hs1, vs1, de1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            h1 <= 10'd0; v1 <= 10'd0;
            hs1 <= 1'b0; vs1 <= 1'b0; de1 <= 1'b0;
        end else begin
            h1  <= hcount;  v1  <= vcount;
            hs1 <= hsync_in; vs1 <= vsync_in; de1 <= de_in;
        end
    end

    // ---------------------------------------------------------------
    // Overlays, evaluated on the stage 1 coordinates
    // ---------------------------------------------------------------
    wire       logo_on;
    wire [7:0] logo_colour;

    dvd_logo u_logo (
        .clk         (clk),
        .rst_n       (rst_n),
        .frame_start (frame_start),
        .hcount      (h1),
        .vcount      (v1),
        .on          (logo_on),
        .colour      (logo_colour)
    );

    wire       osd_band, osd_draw;
    wire [7:0] osd_colour;

    osd u_osd (
        .hcount   (h1),
        .vcount   (v1),
        .state    (state),
        .progress (progress),
        .band     (osd_band),
        .draw     (osd_draw),
        .colour   (osd_colour)
    );

    // Colour bars, eight 80-pixel bars.  h1/80 needs no counter here because
    // scan-out is free-running: compare against the eight boundaries.
    reg [7:0] bars;
    always @(*) begin
        if      (h1 <  10'd80)  bars = 8'hFF;   // white
        else if (h1 < 10'd160)  bars = 8'hFC;   // yellow
        else if (h1 < 10'd240)  bars = 8'h1F;   // cyan
        else if (h1 < 10'd320)  bars = 8'h1C;   // green
        else if (h1 < 10'd400)  bars = 8'hE3;   // magenta
        else if (h1 < 10'd480)  bars = 8'hE0;   // red
        else if (h1 < 10'd560)  bars = 8'h03;   // blue
        else                    bars = 8'h00;   // black
    end

    // ---------------------------------------------------------------
    // Source select and compositing
    // ---------------------------------------------------------------
    reg [7:0] source;
    always @(*) begin
        if (test_pat || (state == ST_NO_DISC))
            source = bars;
        else if (state == ST_STOPPED)
            source = (saver_en && logo_on) ? logo_colour : 8'h00;
        else if (!video_en)
            source = 8'h00;
        else
            source = fb_data;
    end

    wire       in_bar  = letterbox && ((v1 < 10'd60) || (v1 >= 10'd420));
    wire [7:0] framed  = in_bar ? 8'h00 : source;

    // OSD band dims the picture: every channel shifted right by one.
    wire [7:0] dimmed = {1'b0, framed[7:6], 1'b0, framed[4:3], 1'b0, framed[1]};

    reg [7:0] composed;
    always @(*) begin
        if (osd_visible && osd_draw)
            composed = osd_colour;
        else if (osd_visible && osd_band)
            composed = dimmed;
        else
            composed = framed;
    end

    // Undescribed pixels: the border colour shows through where the decoder
    // has not written this frame (the decoder clears to border on EOF).
    wire [7:0] shown = composed;

    // ---------------------------------------------------------------
    // Stage 2: RGB332 -> RGB888, registered out
    // ---------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            red <= 8'd0; green <= 8'd0; blue <= 8'd0;
            hsync <= 1'b0; vsync <= 1'b0; de <= 1'b0;
        end else begin
            red   <= de1 ? {shown[7:5], shown[7:5], shown[7:6]} : 8'd0;
            green <= de1 ? {shown[4:2], shown[4:2], shown[4:3]} : 8'd0;
            blue  <= de1 ? {shown[1:0], shown[1:0], shown[1:0], shown[1:0]} : 8'd0;
            hsync <= hs1;
            vsync <= vs1;
            de    <= de1;
        end
    end

    wire _unused = &{border_colour, 1'b0};

endmodule
