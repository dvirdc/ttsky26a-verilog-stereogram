// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// Built-in demo token source.
//
// Generates a moving colour-gradient stream in the same token format the file
// reader produces, so the whole decode -> frame buffer -> scan-out -> HDMI
// path can be brought up before any USB device is attached.  Each frame is
// 240 lines of 10 runs of 32 pixels, with the colour ramp shifted one step per
// frame.

module demo_source #(
    parameter FB_W = 320,
    parameter FB_H = 240
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,

    output reg         tok_valid,
    output reg  [15:0] tok_data,
    input  wire        tok_ready
);
    localparam       RUNS_PER_LINE = 10;
    localparam       RUN_PIXELS    = FB_W / RUNS_PER_LINE;   // 32
    localparam [6:0] RUN_LEN_M1    = RUN_PIXELS - 1;         // token field
    localparam [3:0] RUNS_LAST     = RUNS_PER_LINE;

    reg [3:0] run_idx;
    reg [8:0] line;
    reg [7:0] phase;

    wire accept = tok_valid && tok_ready;

    // RGB332 ramp: red from the run index, green from the line, blue fixed.
    wire [7:0] colour = {run_idx[3:1] + phase[7:5],
                         line[7:5]    + phase[6:4],
                         2'b01};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tok_valid <= 1'b0;
            tok_data  <= 16'd0;
            run_idx   <= 4'd0;
            line      <= 9'd0;
            phase     <= 8'd0;
        end else if (!enable) begin
            tok_valid <= 1'b0;
        end else begin
            tok_valid <= 1'b1;

            if (accept || !tok_valid) begin
                if (run_idx < RUNS_LAST) begin
                    // RUN token: RUN_PIXELS pixels of `colour`
                    tok_data <= {1'b1, RUN_LEN_M1, colour};
                    run_idx  <= run_idx + 4'd1;
                end else begin
                    run_idx <= 4'd0;
                    if (line == FB_H - 1) begin
                        tok_data <= 16'h1000;         // EOF
                        line     <= 9'd0;
                        phase    <= phase + 8'd4;
                    end else begin
                        tok_data <= 16'h0000;         // EOL
                        line     <= line + 9'd1;
                    end
                end
            end
        end
    end

endmodule
