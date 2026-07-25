`default_nettype none
`timescale 1ns / 1ps

// The video subsystem as wired in rtl/top_icepi_zero.v, minus the PLL and the
// TMDS serialiser (both need ECP5 primitives): token stream -> decoder ->
// frame buffer -> scan-out -> RGB888.

module tb_video ();

    initial begin
        $dumpfile("tb_video.fst");
        $dumpvars(0, tb_video);
        #1;
    end

    localparam FB_W = 320;
    localparam FB_H = 240;

    reg         clk;
    reg         rst_n;
    reg         tok_valid;
    reg  [15:0] tok_data;
    reg         media_ready;
    reg         btn_play;
    reg         btn_stop;

    wire        tok_ready;

    // ---- timing ----
    wire [9:0] hcount, vcount;
    wire       hsync_raw, vsync_raw, de_raw, vblank, frame_start;

    video_timing u_timing (
        .clk(clk), .rst_n(rst_n),
        .hcount(hcount), .vcount(vcount),
        .hsync(hsync_raw), .vsync(vsync_raw), .de(de_raw),
        .vblank(vblank), .frame_start(frame_start)
    );

    // ---- decode into the frame buffer ----
    wire        fb_we;
    wire [16:0] fb_waddr, fb_raddr;
    wire [7:0]  fb_wdata, fb_rdata;
    wire        reg_wr;
    wire [3:0]  reg_addr;
    wire [7:0]  reg_data;
    wire        frame_done;
    wire [7:0]  border_colour;

    rle_frame_decoder #(.FB_W(FB_W), .FB_H(FB_H)) u_decoder (
        .clk(clk), .rst_n(rst_n),
        .tok_valid(tok_valid), .tok_data(tok_data), .tok_ready(tok_ready),
        .fb_we(fb_we), .fb_addr(fb_waddr), .fb_data(fb_wdata),
        .border_colour(border_colour),
        .reg_wr(reg_wr), .reg_addr(reg_addr), .reg_data(reg_data),
        .frame_done(frame_done)
    );

    framebuffer #(.FB_W(FB_W), .FB_H(FB_H)) u_fb (
        .wclk(clk), .we(fb_we), .waddr(fb_waddr), .wdata(fb_wdata),
        .rclk(clk), .raddr(fb_raddr), .rdata(fb_rdata)
    );

    // ---- transport ----
    wire [1:0] state;
    wire [7:0] ctrl, progress;
    wire       osd_visible, next_req;

    player_ctrl u_ctrl (
        .clk(clk), .rst_n(rst_n),
        .btn_play(btn_play), .btn_stop(btn_stop),
        .btn_next(1'b0), .btn_osd(1'b0),
        .disc_present(media_ready),
        .frame_start(frame_start),
        .reg_wr(reg_wr), .reg_addr(reg_addr), .reg_data(reg_data),
        .state(state), .ctrl(ctrl), .border_colour(border_colour),
        .progress(progress), .osd_visible(osd_visible), .next_req(next_req)
    );

    // ---- scan-out ----
    wire [7:0] red, green, blue;
    wire       hsync, vsync, de;

    scanout #(.FB_W(FB_W), .FB_H(FB_H)) u_scanout (
        .clk(clk), .rst_n(rst_n),
        .hcount(hcount), .vcount(vcount),
        .hsync_in(hsync_raw), .vsync_in(vsync_raw), .de_in(de_raw),
        .fb_addr(fb_raddr), .fb_data(fb_rdata),
        .state(state), .ctrl(ctrl), .border_colour(border_colour),
        .progress(progress), .osd_visible(osd_visible),
        .frame_start(frame_start),
        .red(red), .green(green), .blue(blue),
        .hsync(hsync), .vsync(vsync), .de(de)
    );

endmodule
