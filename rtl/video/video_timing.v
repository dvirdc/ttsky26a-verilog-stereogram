// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// 640x480 @ 60 Hz video timing, run directly from the 25 MHz pixel clock.
//
// Horizontal: 640 active + 16 FP + 96 sync + 48 BP = 800
// Vertical:   480 active + 10 FP +  2 sync + 33 BP = 525
//
// The sync outputs are active-high pulses, which is what DVI TMDS control
// characters carry; the sink derives its timing from DE.

module video_timing (
    input  wire       clk,
    input  wire       rst_n,

    output reg  [9:0] hcount,
    output reg  [9:0] vcount,
    output wire       hsync,
    output wire       vsync,
    output wire       de,
    output wire       vblank,
    output wire       frame_start
);
    localparam [9:0] H_ACTIVE = 10'd640, H_FP = 10'd16, H_SYNC = 10'd96, H_TOTAL = 10'd800;
    localparam [9:0] V_ACTIVE = 10'd480, V_FP = 10'd10, V_SYNC = 10'd2,  V_TOTAL = 10'd525;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hcount <= 10'd0;
            vcount <= 10'd0;
        end else if (hcount == H_TOTAL - 10'd1) begin
            hcount <= 10'd0;
            vcount <= (vcount == V_TOTAL - 10'd1) ? 10'd0 : (vcount + 10'd1);
        end else begin
            hcount <= hcount + 10'd1;
        end
    end

    assign de     = (hcount < H_ACTIVE) && (vcount < V_ACTIVE);
    assign vblank = (vcount >= V_ACTIVE);
    assign hsync  = (hcount >= H_ACTIVE + H_FP) &&
                    (hcount <  H_ACTIVE + H_FP + H_SYNC);
    assign vsync  = (vcount >= V_ACTIVE + V_FP) &&
                    (vcount <  V_ACTIVE + V_FP + V_SYNC);

    assign frame_start = (hcount == 10'd0) && (vcount == 10'd0);

endmodule
