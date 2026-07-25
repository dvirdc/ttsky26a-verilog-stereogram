// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// DVI/HDMI TMDS 8b/10b encoder.
//
// Two stages, as in the DVI 1.0 specification:
//   1. transition minimisation - XOR or XNOR chain, whichever produces fewer
//      transitions, with bit 8 recording which was used;
//   2. DC balancing - the running disparity decides whether the byte is sent
//      as-is or inverted, with bit 9 recording the inversion.
//
// During blanking the encoder emits one of the four control characters, which
// are chosen for their high transition count so the sink can lock to them.

module tmds_encoder (
    input  wire       clk,
    input  wire [7:0] data,      // pixel data for this channel
    input  wire [1:0] ctrl,      // control bits, used while blanked
    input  wire       de,        // display enable
    output reg  [9:0] tmds
);
    // ---------------------------------------------------------------
    // Stage 1: transition minimisation
    // ---------------------------------------------------------------
    wire [3:0] ones_data = {3'b0, data[0]} + {3'b0, data[1]} +
                           {3'b0, data[2]} + {3'b0, data[3]} +
                           {3'b0, data[4]} + {3'b0, data[5]} +
                           {3'b0, data[6]} + {3'b0, data[7]};

    wire use_xnor = (ones_data > 4'd4) ||
                    ((ones_data == 4'd4) && (data[0] == 1'b0));

    wire [8:0] q_m;
    assign q_m[0] = data[0];
    assign q_m[1] = use_xnor ? ~(q_m[0] ^ data[1]) : (q_m[0] ^ data[1]);
    assign q_m[2] = use_xnor ? ~(q_m[1] ^ data[2]) : (q_m[1] ^ data[2]);
    assign q_m[3] = use_xnor ? ~(q_m[2] ^ data[3]) : (q_m[2] ^ data[3]);
    assign q_m[4] = use_xnor ? ~(q_m[3] ^ data[4]) : (q_m[3] ^ data[4]);
    assign q_m[5] = use_xnor ? ~(q_m[4] ^ data[5]) : (q_m[4] ^ data[5]);
    assign q_m[6] = use_xnor ? ~(q_m[5] ^ data[6]) : (q_m[5] ^ data[6]);
    assign q_m[7] = use_xnor ? ~(q_m[6] ^ data[7]) : (q_m[6] ^ data[7]);
    assign q_m[8] = ~use_xnor;

    // ---------------------------------------------------------------
    // Stage 2: DC balancing
    // ---------------------------------------------------------------
    wire [3:0] ones_qm = {3'b0, q_m[0]} + {3'b0, q_m[1]} +
                         {3'b0, q_m[2]} + {3'b0, q_m[3]} +
                         {3'b0, q_m[4]} + {3'b0, q_m[5]} +
                         {3'b0, q_m[6]} + {3'b0, q_m[7]};

    wire signed [4:0] balance = $signed({1'b0, ones_qm}) - 5'sd4;  // ones - zeros, /2

    reg signed [4:0] disparity;   // running disparity, in units of 2

    wire balanced   = (balance == 5'sd0);
    wire same_sign  = (disparity[4] == balance[4]);   // both positive or both negative

    always @(posedge clk) begin
        if (!de) begin
            case (ctrl)
                2'b00:   tmds <= 10'b1101010100;
                2'b01:   tmds <= 10'b0010101011;
                2'b10:   tmds <= 10'b0101010100;
                default: tmds <= 10'b1010101011;
            endcase
            disparity <= 5'sd0;
        end else if ((disparity == 5'sd0) || balanced) begin
            // No bias to correct: invert only if bit 8 says to.
            tmds      <= {~q_m[8], q_m[8], q_m[8] ? q_m[7:0] : ~q_m[7:0]};
            disparity <= q_m[8] ? (disparity + balance) : (disparity - balance);
        end else if (same_sign) begin
            // Word and running disparity pull the same way: invert.
            // Cnt += 2*q_m[8] + (N0-N1), halved: += q_m[8] - balance.
            tmds      <= {1'b1, q_m[8], ~q_m[7:0]};
            disparity <= disparity + (q_m[8] ? 5'sd1 : 5'sd0) - balance;
        end else begin
            // Cnt += -2*(~q_m[8]) + (N1-N0), halved: += balance - ~q_m[8].
            tmds      <= {1'b0, q_m[8], q_m[7:0]};
            disparity <= disparity - (q_m[8] ? 5'sd0 : 5'sd1) + balance;
        end
    end

endmodule
