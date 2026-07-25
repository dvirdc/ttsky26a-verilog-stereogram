// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// On-screen display: transport icon + playback progress bar.
//
// Drawn as a 32-pixel band across the bottom of the 640x480 picture.  Inside the band
// the video is dimmed (each colour channel shifted right by one) so the OSD
// stays readable over bright scenes, exactly like a consumer player.
//
//   x   8..28   transport icon (no-disc / stop / play / pause)
//   x  32..607  progress bar, filled proportionally to `progress`
//
// The whole block is pure combinational decode of (hcount, vcount) - no line
// buffer, no character ROM.

module osd (
    input  wire [9:0] hcount,
    input  wire [9:0] vcount,
    input  wire [1:0] state,        // 0=no disc, 1=stopped, 2=playing, 3=paused
    input  wire [7:0] progress,     // 0..255 through the title

    output wire       band,         // inside the OSD band -> dim the video
    output wire       draw,         // draw `colour` instead of the video
    output wire [7:0] colour
);
    localparam [9:0] BAND_TOP = 10'd432;
    localparam [9:0] BAND_BOT = 10'd464;   // exclusive

    localparam [9:0] ICON_X   = 10'd8;
    localparam [9:0] ICON_Y   = 10'd438;
    localparam [9:0] ICON_SZ  = 10'd21;

    localparam [9:0] BAR_X    = 10'd32;
    localparam [9:0] BAR_W    = 10'd576;
    localparam [9:0] BAR_TOP  = 10'd444;
    localparam [9:0] BAR_BOT  = 10'd452;   // exclusive

    assign band = (vcount >= BAND_TOP) && (vcount < BAND_BOT);

    // ---------------------------------------------------------------
    // Transport icon
    // ---------------------------------------------------------------
    wire [9:0] lx = hcount - ICON_X;
    wire [9:0] ly = vcount - ICON_Y;
    wire in_icon  = (hcount >= ICON_X) && (lx < ICON_SZ) &&
                    (vcount >= ICON_Y) && (ly < ICON_SZ);

    wire [4:0] ix = lx[4:0];
    wire [4:0] iy = ly[4:0];

    // Right-pointing triangle: |iy-10| <= (20-ix)/2
    wire [4:0] iy_dist = (iy >= 5'd10) ? (iy - 5'd10) : (5'd10 - iy);
    wire tri_shape = (iy_dist <= ((5'd20 - ix) >> 1));

    wire box_outer = (ix >= 5'd2) && (ix <= 5'd18) && (iy >= 5'd2) && (iy <= 5'd18);
    wire box_inner = (ix >= 5'd5) && (ix <= 5'd15) && (iy >= 5'd5) && (iy <= 5'd15);

    wire bars = ((ix >= 5'd3 && ix <= 5'd7) || (ix >= 5'd13 && ix <= 5'd17)) &&
                (iy >= 5'd2) && (iy <= 5'd18);

    reg icon_shape;
    always @(*) begin
        case (state)
            2'd0:    icon_shape = box_outer && !box_inner;  // no disc: hollow box
            2'd1:    icon_shape = box_outer;                // stop:    filled box
            2'd2:    icon_shape = tri_shape;                      // play:    triangle
            default: icon_shape = bars;                     // pause:   two bars
        endcase
    end

    wire icon_on = in_icon && icon_shape;

    // ---------------------------------------------------------------
    // Progress bar.  fill = progress * 2.25 ~= progress/255 * 576,
    // which needs only shifts and one add.
    // ---------------------------------------------------------------
    wire [9:0] fill_w = {1'b0, progress, 1'b0} + {4'b0, progress[7:2]};
    wire [9:0] bar_x  = hcount - BAR_X;

    wire in_bar   = band && (hcount >= BAR_X) && (bar_x < BAR_W) &&
                    (vcount >= BAR_TOP) && (vcount < BAR_BOT);
    wire bar_fill = in_bar && (bar_x < fill_w);

    // ---------------------------------------------------------------
    // Composite
    // ---------------------------------------------------------------
    assign draw   = band && (icon_on || in_bar);
    assign colour = (icon_on || bar_fill) ? 8'hFF    // white
                                          : 8'h92;   // dark grey track

endmodule
