// SPDX-License-Identifier: Zlib
//
// ECP5 PLL for DVI output on the Icepi Zero: 50 MHz in, 25 MHz pixel clock and
// 250 MHz TMDS bit clock out.
//
// The EHXPLLL parameters are taken from the Icepi Zero board support gateware
// (https://github.com/cheyao/icepi-zero, gateware/dvi/hdl/pll.v, Zlib licence)
// because they are known good on this board.  VCO = 500 MHz:
//   CLKI 50 MHz / CLKI_DIV 12 * CLKFB_DIV 60 = 250 MHz  (CLKOP, bit clock)
//   VCO 500 MHz / CLKOS_DIV 20                = 25 MHz  (CLKOS, pixel clock)
//
// 25.000 MHz rather than the nominal 25.175 MHz gives 59.94 Hz refresh, which
// every DVI sink accepts.

`default_nettype none

module dvi_pll (
    input  wire clk_in,      // 50 MHz board oscillator
    output wire clk_pixel,   // 25 MHz
    output wire clk_bit,     // 250 MHz, 10x pixel
    output wire locked
);
(* FREQUENCY_PIN_CLKI="50" *)
(* FREQUENCY_PIN_CLKOP="250" *)
(* FREQUENCY_PIN_CLKOS="25" *)
(* ICP_CURRENT="12" *) (* LPF_RESISTOR="8" *)
(* MFG_ENABLE_FILTEROPAMP="1" *) (* MFG_GMCREF_SEL="2" *)
    EHXPLLL #(
        .PLLRST_ENA("DISABLED"),
        .INTFB_WAKE("DISABLED"),
        .STDBY_ENABLE("DISABLED"),
        .DPHASE_SOURCE("DISABLED"),
        .OUTDIVIDER_MUXA("DIVA"),
        .OUTDIVIDER_MUXB("DIVB"),
        .OUTDIVIDER_MUXC("DIVC"),
        .OUTDIVIDER_MUXD("DIVD"),
        .CLKI_DIV(12),
        .CLKOP_ENABLE("ENABLED"),
        .CLKOP_DIV(2),
        .CLKOP_CPHASE(0),
        .CLKOP_FPHASE(0),
        .CLKOS_ENABLE("ENABLED"),
        .CLKOS_DIV(20),
        .CLKOS_CPHASE(0),
        .CLKOS_FPHASE(0),
        .FEEDBK_PATH("CLKOP"),
        .CLKFB_DIV(60)
    ) pll_i (
        .RST(1'b0),
        .STDBY(1'b0),
        .CLKI(clk_in),
        .CLKOP(clk_bit),
        .CLKOS(clk_pixel),
        .CLKFB(clk_bit),
        .CLKINTFB(),
        .PHASESEL0(1'b0),
        .PHASESEL1(1'b0),
        .PHASEDIR(1'b1),
        .PHASESTEP(1'b1),
        .PHASELOADREG(1'b1),
        .PLLWAKESYNC(1'b0),
        .ENCLKOP(1'b0),
        .LOCK(locked)
    );
endmodule
