// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// VGA timing generator: 640x480 @ 60 Hz.
//
// Everything runs in the 50 MHz system clock domain; `pix_en` is the
// 25 MHz pixel-rate clock enable.  Using an enable instead of a divided
// clock keeps the whole design in a single clock domain, which is what
// the Tiny Tapeout hardening flow expects.
//
// Horizontal: 640 active + 16 FP + 96 sync + 48 BP = 800 total
// Vertical:   480 active + 10 FP +  2 sync + 33 BP = 525 total
// Both sync pulses are active-low (standard for this mode).

module vga_sync (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        pix_en,        // 1 system clock every pixel time

    output reg  [9:0]  hcount,        // 0..799
    output reg  [9:0]  vcount,        // 0..524

    output wire        hsync,         // active-low
    output wire        vsync,         // active-low
    output wire        active,        // high over the visible 640x480 area
    output wire        vblank,        // high during vertical blanking

    // Single-system-clock strobes (all implicitly qualified by pix_en)
    output wire        line_start,    // first pixel of a visible row
    output wire        line_end,      // first blanked pixel of a visible row
    output wire        frame_start,   // pixel (0,0)
    output wire        vblank_start   // first pixel of vertical blanking
);
    localparam [9:0] H_ACTIVE = 10'd640;
    localparam [9:0] H_FP     = 10'd16;
    localparam [9:0] H_SYNC_W = 10'd96;
    localparam [9:0] H_TOTAL  = 10'd800;

    localparam [9:0] V_ACTIVE = 10'd480;
    localparam [9:0] V_FP     = 10'd10;
    localparam [9:0] V_SYNC_W = 10'd2;
    localparam [9:0] V_TOTAL  = 10'd525;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hcount <= 10'd0;
            vcount <= 10'd0;
        end else if (pix_en) begin
            if (hcount == H_TOTAL - 10'd1) begin
                hcount <= 10'd0;
                vcount <= (vcount == V_TOTAL - 10'd1) ? 10'd0 : vcount + 10'd1;
            end else begin
                hcount <= hcount + 10'd1;
            end
        end
    end

    wire h_visible = (hcount < H_ACTIVE);
    wire v_visible = (vcount < V_ACTIVE);

    assign active = h_visible && v_visible;
    assign vblank = !v_visible;

    assign hsync  = ~(hcount >= H_ACTIVE + H_FP &&
                      hcount <  H_ACTIVE + H_FP + H_SYNC_W);
    assign vsync  = ~(vcount >= V_ACTIVE + V_FP &&
                      vcount <  V_ACTIVE + V_FP + V_SYNC_W);

    assign line_start   = pix_en && (hcount == 10'd0)    && v_visible;
    assign line_end     = pix_en && (hcount == H_ACTIVE) && v_visible;
    assign frame_start  = pix_en && (hcount == 10'd0)    && (vcount == 10'd0);
    assign vblank_start = pix_en && (hcount == 10'd0)    && (vcount == V_ACTIVE);

endmodule
