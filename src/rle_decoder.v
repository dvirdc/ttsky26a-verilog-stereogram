// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// Real-time run-length video decoder.
//
// This is the actual "video decode" block of the player.  The host streams a
// scanline-oriented RLE token stream (the same idea DVD sub-picture units use)
// and this block expands it into pixels at the 25 MHz VGA pixel rate with no
// frame buffer at all - the only storage is the current run and one preloaded
// run for the following line.
//
// ---- Token format (16 bits, MSB first on SPI) -----------------------------
//
//   1_LLLLLLLLL_CCCCCC   RUN    : emit (LLLLLLLLL + 1) pixels of colour CCCCCC
//                                 (run length 1..512, colour = {BB,GG,RR})
//   0_000_xxxxxxxxxxxx   EOL    : end of line; remaining pixels use the
//                                 border colour.  Mandatory after every line.
//   0_001_xxxxxxxxxxxx   EOF    : end of frame marker (treated as EOL)
//   0_010_AAAADDDDDDDD   REGWR  : write control register AAAA with DDDDDDDD
//   0_011_xxxxxxxxxxxx   NOP    : padding, ignored
//
// ---- Synchronisation ------------------------------------------------------
//
// * Each visible line consumes tokens until its EOL, so a line that is under-
//   or over-described can never shift the picture of the following lines: at
//   the end of every line the decoder either has already seen the EOL, or it
//   drops tokens until it finds one (`resync`).
// * At the start of vertical blanking the FIFO is flushed and the decoder is
//   re-armed, so each frame starts from a clean state.
// * Tokens are only ever popped on system clock cycles where no pixel is being
//   emitted; with pix_en at 50% duty there is always one free cycle per pixel,
//   which is far more decode bandwidth than the SPI link can supply.

module rle_decoder (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        pix_en,

    // VGA timing
    input  wire        active,
    input  wire        line_start,
    input  wire        line_end,
    input  wire        frame_flush,   // start of vertical blanking

    // Token source
    input  wire        tok_valid,     // FIFO not empty
    input  wire [15:0] tok_data,      // FIFO head
    output wire        tok_rd,        // pop strobe

    // Configuration
    input  wire [5:0]  border_colour,

    // Register writes carried in the video stream
    output wire        reg_wr,
    output wire [3:0]  reg_addr,
    output wire [7:0]  reg_data,

    // Pixel output for the current hcount (combinational)
    output wire [5:0]  pixel,
    output reg         underrun       // sticky, cleared by frame_flush
);
    // ---------------------------------------------------------------
    // Token decode
    // ---------------------------------------------------------------
    wire        is_run   = tok_data[15];
    wire [8:0]  run_len  = tok_data[14:6];
    wire [5:0]  run_col  = tok_data[5:0];
    wire [2:0]  ctrl_op  = tok_data[14:12];

    wire        is_eol   = !is_run && (ctrl_op == 3'd0);
    wire        is_eof   = !is_run && (ctrl_op == 3'd1);
    wire        is_regwr = !is_run && (ctrl_op == 3'd2);
    wire        is_other = !is_run && (ctrl_op >= 3'd3);   // NOP / reserved

    assign reg_addr = tok_data[11:8];
    assign reg_data = tok_data[7:0];

    // ---------------------------------------------------------------
    // State
    // ---------------------------------------------------------------
    reg [9:0] run_left;     // pixels still to emit from the current run
    reg [5:0] run_colour;
    reg       eol_seen;     // current line has been terminated
    reg       resync;       // dropping tokens until the next EOL

    reg       have_next;    // first run of the following line is held
    reg [9:0] next_run;
    reg [5:0] next_colour;

    wire pixel_evt = pix_en && active;

    // Tokens are processed only on cycles with no competing timing event.
    wire tok_ok = tok_valid && !frame_flush && !line_end && !pixel_evt;

    wire pop_resync  = tok_ok && resync;
    wire pop_preload = tok_ok && !resync && eol_seen &&
                       ((is_run && !have_next) || is_eof || is_regwr || is_other);
    wire pop_normal  = tok_ok && !resync && !eol_seen && (run_left == 10'd0);

    assign tok_rd = pop_resync || pop_preload || pop_normal;
    assign reg_wr = tok_rd && is_regwr;

    // ---------------------------------------------------------------
    // Pixel output.  On the first pixel of a line the preloaded run has not
    // been written into run_colour yet, so bypass it combinationally.
    // ---------------------------------------------------------------
    wire load_now = line_start && have_next;
    wire       px_on    = load_now ? 1'b1 : (run_left != 10'd0);
    wire [5:0] px_col   = load_now ? next_colour : run_colour;

    assign pixel = px_on ? px_col : border_colour;

    // ---------------------------------------------------------------
    // Sequencer
    // ---------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            run_left    <= 10'd0;
            run_colour  <= 6'd0;
            eol_seen    <= 1'b1;      // wait for the first run of line 0
            resync      <= 1'b0;
            have_next   <= 1'b0;
            next_run    <= 10'd0;
            next_colour <= 6'd0;
            underrun    <= 1'b0;
        end else if (frame_flush) begin
            // New frame: drop anything left over from the previous one.
            run_left  <= 10'd0;
            eol_seen  <= 1'b1;
            resync    <= 1'b0;
            have_next <= 1'b0;
            underrun  <= 1'b0;
        end else if (line_start) begin
            eol_seen <= 1'b0;
            resync   <= 1'b0;
            if (have_next) begin
                run_colour <= next_colour;
                run_left   <= next_run - 10'd1;   // this pixel is emitted now
                have_next  <= 1'b0;
            end else begin
                run_left <= 10'd0;
                underrun <= 1'b1;
            end
        end else if (line_end) begin
            // The host did not terminate this line: drop tokens until it does.
            if (!eol_seen) begin
                resync   <= 1'b1;
                run_left <= 10'd0;
            end
        end else if (pixel_evt) begin
            if (run_left != 10'd0)
                run_left <= run_left - 10'd1;
            else if (!eol_seen)
                underrun <= 1'b1;
        end else if (tok_rd) begin
            if (resync) begin
                if (is_eol || is_eof) begin
                    resync   <= 1'b0;
                    eol_seen <= 1'b1;
                end
            end else if (eol_seen) begin
                // Between lines: hold the first run of the next line.
                if (is_run) begin
                    next_run    <= {1'b0, run_len} + 10'd1;
                    next_colour <= run_col;
                    have_next   <= 1'b1;
                end
            end else begin
                // Filling the current line.
                if (is_run) begin
                    run_left   <= {1'b0, run_len} + 10'd1;
                    run_colour <= run_col;
                end else if (is_eol || is_eof) begin
                    eol_seen <= 1'b1;
                    run_left <= 10'd0;
                end
            end
        end
    end

endmodule
