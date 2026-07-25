// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// USB 1.1 full-speed serial interface engine (12 Mbit/s).
//
// The Icepi Zero wires USB D+/D- straight to FPGA pins with no PHY, so the
// line coding is done in fabric.  This block is the bit-level half of the
// host: it turns a byte stream into a wire packet and back.  Everything above
// it - PIDs, CRCs, tokens, transfers - is byte-oriented and lives in
// usb_fs_host.v.
//
// Clock: 60 MHz, i.e. CLKS_PER_BIT = 5 samples per full-speed bit.
//
// Transmit  SYNC (0x80) + caller-supplied bytes + EOP, NRZI encoded with a
//           zero inserted after every six consecutive ones.
// Receive   a DPLL re-centres on every line transition, NRZI is decoded,
//           stuffed zeros are dropped, and bytes are emitted as they complete.
//
// Full speed idles in J, which is D+ high and D- low.

module usb_fs_sie #(
    parameter CLKS_PER_BIT = 5
) (
    input  wire       clk,
    input  wire       rst_n,

    // ---- USB pins -------------------------------------------------
    input  wire       dp_i,
    input  wire       dn_i,
    output reg        dp_o,
    output reg        dn_o,
    output reg        oe,          // 1 = host drives the bus

    // ---- Bus-level control ----------------------------------------
    input  wire       tx_se0,      // force SE0 (bus reset)

    // ---- Transmit -------------------------------------------------
    input  wire       tx_start,    // pulse to begin a packet
    input  wire [7:0] tx_data,     // must be valid when tx_take pulses
    input  wire       tx_valid,
    input  wire       tx_last,     // this byte is the last of the packet
    output reg        tx_take,     // byte consumed this cycle
    output reg        tx_busy,
    output reg        tx_underrun,

    // ---- Receive --------------------------------------------------
    output reg        rx_active,
    output reg  [7:0] rx_data,
    output reg        rx_valid,
    output reg        rx_eop,
    output reg        rx_error,

    output wire       bus_se0,
    output wire       bus_j
);
    localparam [1:0] TX_IDLE = 2'd0,
                     TX_SEND = 2'd1,
                     TX_EOP  = 2'd2;

    // ---------------------------------------------------------------
    // Input synchronisers and line state decode
    // ---------------------------------------------------------------
    reg [1:0] dp_sync, dn_sync;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dp_sync <= 2'b11;
            dn_sync <= 2'b00;
        end else begin
            dp_sync <= {dp_sync[0], dp_i};
            dn_sync <= {dn_sync[0], dn_i};
        end
    end

    wire dp = dp_sync[1];
    wire dn = dn_sync[1];

    assign bus_se0 = !dp && !dn;
    assign bus_j   =  dp && !dn;
    wire   bus_k   = !dp &&  dn;

    // ===============================================================
    // Transmitter
    // ===============================================================
    reg [1:0]  tx_state;
    reg [2:0]  tx_phase;      // cycle within the bit
    reg [2:0]  tx_bit;        // bit within the byte
    reg [7:0]  tx_sr;
    reg [2:0]  tx_ones;       // consecutive ones sent
    reg        tx_nrzi;       // current line state, 1 = J
    reg        tx_sync;       // still sending the SYNC byte
    reg        tx_final;      // the byte in the shift register is the last
    reg [1:0]  tx_eop_cnt;

    wire tx_bit_edge = (tx_phase == CLKS_PER_BIT - 1);
    wire tx_stuff    = (tx_ones == 3'd6);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_state    <= TX_IDLE;
            tx_phase    <= 3'd0;
            tx_bit      <= 3'd0;
            tx_sr       <= 8'd0;
            tx_ones     <= 3'd0;
            tx_nrzi     <= 1'b1;
            tx_sync     <= 1'b0;
            tx_final    <= 1'b0;
            tx_eop_cnt  <= 2'd0;
            tx_take     <= 1'b0;
            tx_busy     <= 1'b0;
            tx_underrun <= 1'b0;
            oe          <= 1'b0;
            dp_o        <= 1'b1;
            dn_o        <= 1'b0;
        end else begin
            tx_take <= 1'b0;

            case (tx_state)
                // -------------------------------------------------------
                TX_IDLE: begin
                    tx_busy <= 1'b0;
                    if (tx_se0) begin
                        oe   <= 1'b1;
                        dp_o <= 1'b0;
                        dn_o <= 1'b0;
                    end else if (tx_start) begin
                        tx_state    <= TX_SEND;
                        tx_sr       <= 8'h80;      // SYNC
                        tx_sync     <= 1'b1;
                        tx_bit      <= 3'd0;
                        tx_ones     <= 3'd0;
                        tx_nrzi     <= 1'b1;
                        tx_phase    <= 3'd0;
                        tx_final    <= 1'b0;
                        tx_busy     <= 1'b1;
                        tx_underrun <= 1'b0;
                        oe          <= 1'b1;
                        dp_o        <= 1'b1;
                        dn_o        <= 1'b0;
                    end else begin
                        oe   <= 1'b0;
                        dp_o <= 1'b1;
                        dn_o <= 1'b0;
                    end
                end

                // -------------------------------------------------------
                TX_SEND: begin
                    if (tx_bit_edge) begin
                        tx_phase <= 3'd0;

                        if (tx_stuff) begin
                            // Forced zero after six ones: always a transition.
                            tx_nrzi <= ~tx_nrzi;
                            dp_o    <= ~tx_nrzi;
                            dn_o    <=  tx_nrzi;
                            tx_ones <= 3'd0;
                        end else begin
                            // NRZI: a zero toggles the line, a one holds it.
                            if (tx_sr[0]) begin
                                tx_ones <= tx_ones + 3'd1;
                            end else begin
                                tx_ones <= 3'd0;
                                tx_nrzi <= ~tx_nrzi;
                                dp_o    <= ~tx_nrzi;
                                dn_o    <=  tx_nrzi;
                            end

                            tx_sr  <= {1'b0, tx_sr[7:1]};
                            tx_bit <= tx_bit + 3'd1;

                            if (tx_bit == 3'd7) begin
                                // Byte finished: fetch the next one.
                                if (tx_final) begin
                                    tx_state   <= TX_EOP;
                                    tx_eop_cnt <= 2'd0;
                                end else if (tx_valid) begin
                                    tx_sr    <= tx_data;
                                    tx_final <= tx_last;
                                    tx_take  <= 1'b1;
                                    tx_sync  <= 1'b0;
                                end else begin
                                    // Nothing to send and no last flag: the
                                    // caller lost the race with the bit clock.
                                    tx_underrun <= 1'b1;
                                    tx_state    <= TX_EOP;
                                    tx_eop_cnt  <= 2'd0;
                                end
                            end
                        end
                    end else begin
                        tx_phase <= tx_phase + 3'd1;
                    end
                end

                // -------------------------------------------------------
                // EOP: SE0 for two bit times, then J for one, then release.
                TX_EOP: begin
                    if (tx_bit_edge) begin
                        tx_phase   <= 3'd0;
                        tx_eop_cnt <= tx_eop_cnt + 2'd1;
                        case (tx_eop_cnt)
                            2'd0, 2'd1: begin
                                dp_o <= 1'b0;
                                dn_o <= 1'b0;
                            end
                            default: begin
                                dp_o <= 1'b1;      // idle J
                                dn_o <= 1'b0;
                            end
                        endcase
                        if (tx_eop_cnt == 2'd2) begin
                            oe       <= 1'b0;
                            tx_busy  <= 1'b0;
                            tx_state <= TX_IDLE;
                        end
                    end else begin
                        tx_phase <= tx_phase + 3'd1;
                    end
                end

                default: tx_state <= TX_IDLE;
            endcase
        end
    end

    // ===============================================================
    // Receiver
    // ===============================================================
    reg        rx_run;         // inside a packet
    reg        rx_in_sync;     // still collecting the SYNC byte
    reg [2:0]  rx_phase;
    reg [2:0]  rx_bit;
    reg [7:0]  rx_sr;
    reg [2:0]  rx_ones;
    reg        rx_last_level;  // previous sampled line state, 1 = J
    reg        prev_dp, prev_dn;
    reg [1:0]  se0_cnt;

    wire line_change = (dp != prev_dp) || (dn != prev_dn);
    wire sample_now  = (rx_phase == (CLKS_PER_BIT / 2));
    wire level_j     = bus_j;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_run        <= 1'b0;
            rx_in_sync    <= 1'b0;
            rx_phase      <= 3'd0;
            rx_bit        <= 3'd0;
            rx_sr         <= 8'd0;
            rx_ones       <= 3'd0;
            rx_last_level <= 1'b1;
            prev_dp       <= 1'b1;
            prev_dn       <= 1'b0;
            se0_cnt       <= 2'd0;
            rx_active     <= 1'b0;
            rx_data       <= 8'd0;
            rx_valid      <= 1'b0;
            rx_eop        <= 1'b0;
            rx_error      <= 1'b0;
        end else begin
            rx_valid <= 1'b0;
            rx_eop   <= 1'b0;
            rx_error <= 1'b0;

            prev_dp <= dp;
            prev_dn <= dn;

            // The host does not listen to its own transmission.
            if (oe) begin
                rx_run    <= 1'b0;
                rx_active <= 1'b0;
                se0_cnt   <= 2'd0;
                rx_phase  <= 3'd0;
            end else if (!rx_run) begin
                // Idle: a K on the line is the start of SYNC.
                if (bus_k) begin
                    rx_run        <= 1'b1;
                    rx_active     <= 1'b1;
                    rx_in_sync    <= 1'b1;
                    rx_phase      <= 3'd0;
                    rx_bit        <= 3'd0;
                    rx_ones       <= 3'd0;
                    rx_sr         <= 8'd0;
                    rx_last_level <= 1'b1;      // the bus was idling in J
                    se0_cnt       <= 2'd0;
                end
            end else begin
                // ---- End of packet -----------------------------------
                if (bus_se0) begin
                    se0_cnt <= se0_cnt + 2'd1;
                    if (se0_cnt == 2'd1) begin
                        rx_run     <= 1'b0;
                        rx_active  <= 1'b0;
                        rx_eop     <= 1'b1;
                        rx_in_sync <= 1'b0;
                    end
                end else begin
                    se0_cnt <= 2'd0;
                end

                // ---- DPLL: re-centre on every transition -------------
                if (line_change) begin
                    rx_phase <= 3'd0;
                end else if (rx_phase == CLKS_PER_BIT - 1) begin
                    rx_phase <= 3'd0;
                end else begin
                    rx_phase <= rx_phase + 3'd1;
                end

                // ---- Sample at the middle of the bit ----------------
                if (sample_now && !bus_se0) begin
                    rx_last_level <= level_j;

                    if (rx_ones == 3'd6) begin
                        // Stuffed zero: drop it, and it must be a transition.
                        rx_ones <= 3'd0;
                        if (level_j == rx_last_level)
                            rx_error <= 1'b1;      // stuff-bit violation
                    end else begin
                        // NRZI: no change is a one, a change is a zero.
                        if (level_j == rx_last_level) begin
                            rx_sr   <= {1'b1, rx_sr[7:1]};
                            rx_ones <= rx_ones + 3'd1;
                        end else begin
                            rx_sr   <= {1'b0, rx_sr[7:1]};
                            rx_ones <= 3'd0;
                        end

                        rx_bit <= rx_bit + 3'd1;
                        if (rx_bit == 3'd7) begin
                            if (rx_in_sync) begin
                                rx_in_sync <= 1'b0;
                                // The completed byte must be the SYNC pattern.
                                if ({(level_j == rx_last_level), rx_sr[7:1]} != 8'h80)
                                    rx_error <= 1'b1;
                            end else begin
                                rx_data  <= {(level_j == rx_last_level), rx_sr[7:1]};
                                rx_valid <= 1'b1;
                            end
                        end
                    end
                end
            end
        end
    end

endmodule
