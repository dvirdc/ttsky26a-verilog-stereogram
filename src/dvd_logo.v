// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// The bouncing "DVD" logo screensaver, shown while the player is stopped.
//
// A 16x8 cell bitmap scaled 8x in both directions gives a 128x64 logo.  The
// position advances once per frame and the colour changes on every wall hit.
// This runs entirely on chip with no host attached, which makes it a handy
// bring-up test: if the logo bounces, the clock, reset, timing generator and
// VGA PMOD are all working.

module dvd_logo (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        frame_start,
    input  wire [9:0]  hcount,
    input  wire [9:0]  vcount,

    output wire        on,
    output wire [5:0]  colour
);
    localparam [9:0] LOGO_W = 10'd128;
    localparam [9:0] LOGO_H = 10'd64;
    localparam [9:0] X_MAX  = 10'd640 - LOGO_W;   // 512
    localparam [9:0] Y_MAX  = 10'd480 - LOGO_H;   // 416

    reg [9:0] x, y;
    reg       dir_x, dir_y;    // 1 = increasing
    reg [2:0] cidx;

    wire hit_x = dir_x ? (x >= X_MAX - 10'd2) : (x <= 10'd2);
    wire hit_y = dir_y ? (y >= Y_MAX - 10'd1) : (y <= 10'd1);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            x     <= 10'd64;
            y     <= 10'd48;
            dir_x <= 1'b1;
            dir_y <= 1'b1;
            cidx  <= 3'd1;
        end else if (frame_start) begin
            x     <= dir_x ? (x + 10'd2) : (x - 10'd2);
            y     <= dir_y ? (y + 10'd1) : (y - 10'd1);

            if (hit_x) dir_x <= ~dir_x;
            if (hit_y) dir_y <= ~dir_y;
            if (hit_x || hit_y)
                cidx <= (cidx == 3'd7) ? 3'd1 : (cidx + 3'd1);
        end
    end

    // ---------------------------------------------------------------
    // Bitmap lookup: 16 columns x 8 rows, each cell 8x8 pixels
    // ---------------------------------------------------------------
    wire [9:0] dx = hcount - x;
    wire [9:0] dy = vcount - y;

    wire in_box = (hcount >= x) && (dx < LOGO_W) &&
                  (vcount >= y) && (dy < LOGO_H);

    wire [3:0] col = dx[6:3];
    wire [2:0] row = dy[5:3];

    reg [15:0] rowbits;
    always @(*) begin
        case (row)
            3'd1:    rowbits = 16'b1110010010111000;
            3'd2:    rowbits = 16'b1001010010100100;
            3'd3:    rowbits = 16'b1001010010100100;
            3'd4:    rowbits = 16'b1001001100100100;
            3'd5:    rowbits = 16'b1110001100111000;
            default: rowbits = 16'b0000000000000000;
        endcase
    end

    assign on = in_box && rowbits[4'd15 - col];

    // Colour cycle: 7 saturated colours, {BB,GG,RR}
    reg [5:0] col_lut;
    always @(*) begin
        case (cidx)
            3'd1:    col_lut = 6'b000011;   // red
            3'd2:    col_lut = 6'b001111;   // yellow
            3'd3:    col_lut = 6'b001100;   // green
            3'd4:    col_lut = 6'b111100;   // cyan
            3'd5:    col_lut = 6'b110000;   // blue
            3'd6:    col_lut = 6'b110011;   // magenta
            default: col_lut = 6'b111111;   // white
        endcase
    end

    assign colour = col_lut;

endmodule
