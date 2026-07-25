`default_nettype none
`timescale 1ns / 1ps

// Two serial interface engines facing each other across a USB bus, which is
// how the encode and decode halves get checked against each other: whatever A
// puts on the wire, B has to recover byte for byte.
//
// The bus models a full-speed device's pull-ups: when nobody drives, the line
// idles in J (D+ high, D- low).

module tb_usb_sie ();

    initial begin
        $dumpfile("tb_usb_sie.fst");
        $dumpvars(0, tb_usb_sie);
        #1;
    end

    reg clk;
    reg rst_n;

    // ---- A: transmitter side ----
    reg        a_tx_start;
    reg  [7:0] a_tx_data;
    reg        a_tx_valid;
    reg        a_tx_last;
    reg        a_tx_se0;
    wire       a_tx_take, a_tx_busy, a_tx_underrun;
    wire       a_dp_o, a_dn_o, a_oe;
    wire       a_rx_active, a_rx_valid, a_rx_eop, a_rx_error;
    wire [7:0] a_rx_data;
    wire       a_bus_se0, a_bus_j;

    // ---- B: receiver side ----
    reg        b_tx_start;
    reg  [7:0] b_tx_data;
    reg        b_tx_valid;
    reg        b_tx_last;
    reg        b_tx_se0;
    wire       b_tx_take, b_tx_busy, b_tx_underrun;
    wire       b_dp_o, b_dn_o, b_oe;
    wire       b_rx_active, b_rx_valid, b_rx_eop, b_rx_error;
    wire [7:0] b_rx_data;
    wire       b_bus_se0, b_bus_j;

    // Wired-or bus with idle-J pull-ups.
    wire bus_dp = a_oe ? a_dp_o : (b_oe ? b_dp_o : 1'b1);
    wire bus_dn = a_oe ? a_dn_o : (b_oe ? b_dn_o : 1'b0);

    usb_fs_sie u_a (
        .clk(clk), .rst_n(rst_n),
        .dp_i(bus_dp), .dn_i(bus_dn),
        .dp_o(a_dp_o), .dn_o(a_dn_o), .oe(a_oe),
        .tx_se0(a_tx_se0),
        .tx_start(a_tx_start), .tx_data(a_tx_data), .tx_valid(a_tx_valid),
        .tx_last(a_tx_last), .tx_take(a_tx_take), .tx_busy(a_tx_busy),
        .tx_underrun(a_tx_underrun),
        .rx_active(a_rx_active), .rx_data(a_rx_data), .rx_valid(a_rx_valid),
        .rx_eop(a_rx_eop), .rx_error(a_rx_error),
        .bus_se0(a_bus_se0), .bus_j(a_bus_j)
    );

    usb_fs_sie u_b (
        .clk(clk), .rst_n(rst_n),
        .dp_i(bus_dp), .dn_i(bus_dn),
        .dp_o(b_dp_o), .dn_o(b_dn_o), .oe(b_oe),
        .tx_se0(b_tx_se0),
        .tx_start(b_tx_start), .tx_data(b_tx_data), .tx_valid(b_tx_valid),
        .tx_last(b_tx_last), .tx_take(b_tx_take), .tx_busy(b_tx_busy),
        .tx_underrun(b_tx_underrun),
        .rx_active(b_rx_active), .rx_data(b_rx_data), .rx_valid(b_rx_valid),
        .rx_eop(b_rx_eop), .rx_error(b_rx_error),
        .bus_se0(b_bus_se0), .bus_j(b_bus_j)
    );

endmodule
