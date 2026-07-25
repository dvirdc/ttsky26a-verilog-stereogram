// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// 320x240 8-bit (RGB332) frame buffer in ECP5 block RAM.
//
// 76,800 bytes = 614,400 bits, about 61% of the ECP5-25F's 1,008 kbit of EBR.
// True dual port with independent clocks: the decoder writes from the 60 MHz
// system domain while scan-out reads in the 25 MHz pixel domain.
//
// Having a frame buffer at all is what the Tiny Tapeout version could not
// afford, and it is what decouples decode rate from refresh rate: the player
// decodes at the video's own frame rate and the display reads it at 60 Hz.

module framebuffer #(
    parameter FB_W = 320,
    parameter FB_H = 240
) (
    input  wire        wclk,
    input  wire        we,
    input  wire [16:0] waddr,
    input  wire [7:0]  wdata,

    input  wire        rclk,
    input  wire [16:0] raddr,
    output reg  [7:0]  rdata
);
    localparam PIXELS = FB_W * FB_H;

    reg [7:0] mem [0:PIXELS-1];

    always @(posedge wclk) begin
        if (we)
            mem[waddr] <= wdata;
    end

    always @(posedge rclk) begin
        rdata <= mem[raddr];
    end

endmodule
