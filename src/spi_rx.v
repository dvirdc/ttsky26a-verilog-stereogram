// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// SPI slave receiver (mode 0: CPOL=0, CPHA=0, MSB first).
//
// The host (RP2040 / Raspberry Pi) is the SPI master and pushes a stream of
// 16-bit video tokens into the chip.  Only MOSI is used - the chip reports
// status on the dedicated uio status pins instead of MISO, which keeps the
// host side to a plain unidirectional SPI TX DMA.
//
// SCLK, MOSI and CS are asynchronous to the 50 MHz system clock, so they are
// passed through two-stage synchronisers and edge-detected.  This requires
// SCLK <= sysclk/4, i.e. 12.5 MHz with the standard 50 MHz Tiny Tapeout clock.
//
// The bit counter is cleared whenever CS is de-asserted, so every chip-select
// frame re-aligns the word boundary and a glitch can never desynchronise the
// stream for more than one frame.

module spi_rx (
    input  wire        clk,
    input  wire        rst_n,

    input  wire        spi_sclk,      // asynchronous
    input  wire        spi_mosi,      // asynchronous
    input  wire        spi_cs_n,      // asynchronous, active low

    output reg  [15:0] word,          // received 16-bit token
    output reg         word_valid     // 1 system clock strobe
);
    // ---------------------------------------------------------------
    // Input synchronisers
    // ---------------------------------------------------------------
    reg [2:0] sclk_sync;
    reg [1:0] mosi_sync;
    reg [1:0] cs_sync;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sclk_sync <= 3'b000;
            mosi_sync <= 2'b00;
            cs_sync   <= 2'b11;
        end else begin
            sclk_sync <= {sclk_sync[1:0], spi_sclk};
            mosi_sync <= {mosi_sync[0],   spi_mosi};
            cs_sync   <= {cs_sync[0],     spi_cs_n};
        end
    end

    wire sclk_rise = (sclk_sync[2:1] == 2'b01);
    wire cs_active = ~cs_sync[1];
    wire mosi      = mosi_sync[1];

    // ---------------------------------------------------------------
    // Shift register
    // ---------------------------------------------------------------
    reg [14:0] shreg;
    reg [3:0]  bitcnt;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            shreg      <= 15'd0;
            bitcnt     <= 4'd0;
            word       <= 16'd0;
            word_valid <= 1'b0;
        end else begin
            word_valid <= 1'b0;

            if (!cs_active) begin
                // Idle between frames: re-align to the next word boundary.
                bitcnt <= 4'd0;
            end else if (sclk_rise) begin
                if (bitcnt == 4'd15) begin
                    word       <= {shreg, mosi};
                    word_valid <= 1'b1;
                end else begin
                    shreg <= {shreg[13:0], mosi};
                end
                bitcnt <= bitcnt + 4'd1;
            end
        end
    end

endmodule
