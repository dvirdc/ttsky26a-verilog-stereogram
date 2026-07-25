// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// Run-length video decoder that writes into the frame buffer.
//
// With a frame buffer in front of it this decoder has no real-time deadline -
// it writes as fast as tokens arrive from the file reader and the display
// reads the buffer independently at 60 Hz.  That is the whole reason for the
// frame buffer: decode rate and refresh rate stop being the same number.
//
// ---- Token format (16 bits) ----------------------------------------------
//
//   1_LLLLLLL_CCCCCCCC   RUN   : emit (L+1) pixels (1..128) of RGB332 colour C
//   0_000_xxxxxxxxxxxx   EOL   : end of line; the rest of the line is filled
//                                with the border colour
//   0_001_xxxxxxxxxxxx   EOF   : end of frame; the rest of the frame is filled
//                                and the write pointer returns to the top
//   0_010_AAAADDDDDDDD   REGWR : write control register A with D
//   0_011_xxxxxxxxxxxx   NOP   : padding
//
// The write address is kept as a running counter plus a line base, so no
// multiplier is needed to turn (x, y) into an address.

module rle_frame_decoder #(
    parameter FB_W = 320,
    parameter FB_H = 240
) (
    input  wire        clk,
    input  wire        rst_n,

    // Token stream in
    input  wire        tok_valid,
    input  wire [15:0] tok_data,
    output wire        tok_ready,

    // Frame buffer write port
    output reg         fb_we,
    output reg  [16:0] fb_addr,
    output reg  [7:0]  fb_data,

    input  wire [7:0]  border_colour,

    // Register writes carried in the stream
    output reg         reg_wr,
    output reg  [3:0]  reg_addr,
    output reg  [7:0]  reg_data,

    output reg         frame_done    // 1-cycle pulse at each EOF
);
    localparam [1:0] S_IDLE = 2'd0,
                     S_RUN  = 2'd1,
                     S_PAD  = 2'd2;

    // Token fields
    wire        is_run   = tok_data[15];
    wire [6:0]  run_len  = tok_data[14:8];
    wire [7:0]  run_col  = tok_data[7:0];
    wire [2:0]  ctrl_op  = tok_data[14:12];
    wire        is_eol   = !is_run && (ctrl_op == 3'd0);
    wire        is_eof   = !is_run && (ctrl_op == 3'd1);
    wire        is_regwr = !is_run && (ctrl_op == 3'd2);

    reg [1:0]  state;
    reg [8:0]  x;              // 0..FB_W-1
    reg [8:0]  y;              // 0..FB_H-1
    reg [16:0] line_base;
    reg [7:0]  run_left;       // pixels still to write from this run
    reg [7:0]  colour;
    reg        pad_to_eof;     // padding runs to the end of the frame

    // Tokens are accepted only while idle; everything else is a write burst.
    assign tok_ready = (state == S_IDLE);

    // x runs 0..FB_W; the value FB_W means "this line is already full", which
    // keeps a run that ends exactly on the right edge from being overwritten
    // by the padding that follows its EOL.
    wire line_full   = (x >= FB_W[8:0]);
    wire at_last_row = (y == FB_H - 1);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= S_IDLE;
            x          <= 9'd0;
            y          <= 9'd0;
            line_base  <= 17'd0;
            fb_addr    <= 17'd0;
            fb_we      <= 1'b0;
            fb_data    <= 8'd0;
            run_left   <= 8'd0;
            colour     <= 8'd0;
            pad_to_eof <= 1'b0;
            reg_wr     <= 1'b0;
            reg_addr   <= 4'd0;
            reg_data   <= 8'd0;
            frame_done <= 1'b0;
        end else begin
            fb_we      <= 1'b0;
            reg_wr     <= 1'b0;
            frame_done <= 1'b0;

            case (state)
                // -------------------------------------------------------
                S_IDLE: if (tok_valid) begin
                    if (is_run) begin
                        colour   <= run_col;
                        run_left <= {1'b0, run_len} + 8'd1;
                        state    <= S_RUN;
                    end else if (is_eol) begin
                        pad_to_eof <= 1'b0;
                        state      <= S_PAD;
                    end else if (is_eof) begin
                        if ((x == 9'd0) && (y == 9'd0)) begin
                            // The stream already described every line, so
                            // there is nothing to pad - padding here would
                            // erase the frame that was just written.
                            frame_done <= 1'b1;
                        end else begin
                            pad_to_eof <= 1'b1;
                            state      <= S_PAD;
                        end
                    end else if (is_regwr) begin
                        reg_wr   <= 1'b1;
                        reg_addr <= tok_data[11:8];
                        reg_data <= tok_data[7:0];
                    end
                    // NOP and reserved opcodes are consumed and ignored.
                end

                // -------------------------------------------------------
                // Write out one run, clipping at the right-hand edge.
                S_RUN: begin
                    if (line_full) begin
                        state <= S_IDLE;          // surplus pixels dropped
                    end else begin
                        fb_we    <= 1'b1;
                        fb_data  <= colour;
                        fb_addr  <= line_base + {8'd0, x};
                        x        <= x + 9'd1;
                        run_left <= run_left - 8'd1;
                        if (run_left == 8'd1)
                            state <= S_IDLE;
                    end
                end

                // -------------------------------------------------------
                // Fill the rest of the line - and after EOF the rest of the
                // frame - with the border colour so nothing stale shows.
                S_PAD: begin
                    if (!line_full) begin
                        fb_we   <= 1'b1;
                        fb_data <= border_colour;
                        fb_addr <= line_base + {8'd0, x};
                        x       <= x + 9'd1;
                    end else begin
                        x <= 9'd0;
                        if (at_last_row) begin
                            y          <= 9'd0;
                            line_base  <= 17'd0;
                            frame_done <= pad_to_eof;
                            pad_to_eof <= 1'b0;
                            state      <= S_IDLE;
                        end else begin
                            y         <= y + 9'd1;
                            line_base <= line_base + FB_W[16:0];
                            if (!pad_to_eof)
                                state <= S_IDLE;
                        end
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
