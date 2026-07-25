// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// DVI transmitter for the Icepi Zero's GPDI connector.
//
// Three TMDS encoders in the pixel clock domain feed 10:1 shift registers
// clocked at 10x in the bit clock domain.  The Icepi Zero routes each GPDI
// pair as an LVCMOS33D differential output, so only the positive half of each
// pair is driven here - the IO buffer generates the complement.
//
// The blanking control bits go on the blue channel (channel 0) as required by
// DVI: {vsync, hsync}.  Green and red carry zero.
//
// This is a DVI stream, which HDMI sinks accept: no audio, no data islands,
// no AVI InfoFrame.

module hdmi_tx (
    input  wire       clk_pixel,
    input  wire       clk_bit,      // 10x clk_pixel

    input  wire [7:0] red,
    input  wire [7:0] green,
    input  wire [7:0] blue,
    input  wire       hsync,
    input  wire       vsync,
    input  wire       de,

    output wire [3:0] gpdi_dp      // {clock, red, green, blue}
);
    wire [9:0] tmds_r, tmds_g, tmds_b;

    tmds_encoder enc_b (
        .clk(clk_pixel), .data(blue),  .ctrl({vsync, hsync}), .de(de), .tmds(tmds_b));
    tmds_encoder enc_g (
        .clk(clk_pixel), .data(green), .ctrl(2'b00),          .de(de), .tmds(tmds_g));
    tmds_encoder enc_r (
        .clk(clk_pixel), .data(red),   .ctrl(2'b00),          .de(de), .tmds(tmds_r));

    // ---------------------------------------------------------------
    // 10:1 serialisers.  `load` is registered so that the parallel word is
    // captured on the bit clock edge that follows the pixel clock edge which
    // produced it; in between, each shift register walks out LSB first.
    // ---------------------------------------------------------------
    reg [3:0] phase;
    reg       load;
    reg [9:0] sr_r, sr_g, sr_b;

    always @(posedge clk_bit) begin
        load  <= (phase == 4'd9);
        phase <= (phase == 4'd9) ? 4'd0 : (phase + 4'd1);

        sr_r <= load ? tmds_r : {1'b0, sr_r[9:1]};
        sr_g <= load ? tmds_g : {1'b0, sr_g[9:1]};
        sr_b <= load ? tmds_b : {1'b0, sr_b[9:1]};
    end

    assign gpdi_dp[0] = sr_b[0];     // channel 0: blue + sync
    assign gpdi_dp[1] = sr_g[0];     // channel 1: green
    assign gpdi_dp[2] = sr_r[0];     // channel 2: red
    assign gpdi_dp[3] = clk_pixel;   // channel 3: TMDS clock

endmodule
