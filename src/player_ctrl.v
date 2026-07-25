// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// Transport control: front-panel buttons, playback state machine and the
// control registers written by the host through the video stream.
//
// Buttons are synchronised and debounced by sampling them on a ~1.3 ms tick
// (50 MHz / 2^16) and edge-detecting the sampled value.
//
// ---- Control registers (written with the REGWR token) ----------------------
//
//   0  CTRL      [0] video_en    show decoded video while playing   (1)
//                [1] letterbox   16:9 anamorphic -> letterboxed     (0)
//                [2] osd_force   keep the OSD on permanently        (0)
//                [3] osd_off     never show the OSD                 (0)
//                [4] test_pat    force the colour-bar test pattern  (0)
//                [5] saver_en    bouncing logo while stopped        (1)
//                [6] host_disc   host reports media loaded          (0)
//   1  BORDER    [5:0] background colour for undescribed pixels     (0)
//   2  PROGRESS  [7:0] position through the title, 0..255           (0)
//   3  STATE     [1:0] force the transport state (host-driven play) (-)
//   4  OSD_HOLD  [7:0] frames the OSD stays up after an event     (120)

module player_ctrl (
    input  wire       clk,
    input  wire       rst_n,

    // Raw (asynchronous) front-panel inputs
    input  wire       btn_play,
    input  wire       btn_stop,
    input  wire       btn_next,
    input  wire       btn_osd,
    input  wire       disc_present,

    input  wire       frame_start,

    // Register writes arriving in the video stream
    input  wire       reg_wr,
    input  wire [3:0] reg_addr,
    input  wire [7:0] reg_data,

    output reg  [1:0] state,          // 0=no disc, 1=stopped, 2=playing, 3=paused
    output reg  [7:0] ctrl,
    output reg  [5:0] border_colour,
    output reg  [7:0] progress,
    output wire       osd_visible,
    output wire       next_req
);
    localparam [1:0] ST_NO_DISC = 2'd0;
    localparam [1:0] ST_STOPPED = 2'd1;
    localparam [1:0] ST_PLAYING = 2'd2;
    localparam [1:0] ST_PAUSED  = 2'd3;

    // ---------------------------------------------------------------
    // Synchronise + debounce
    // ---------------------------------------------------------------
    reg [1:0] sync_play, sync_stop, sync_next, sync_osd, sync_disc;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sync_play <= 2'b00;
            sync_stop <= 2'b00;
            sync_next <= 2'b00;
            sync_osd  <= 2'b00;
            sync_disc <= 2'b00;
        end else begin
            sync_play <= {sync_play[0], btn_play};
            sync_stop <= {sync_stop[0], btn_stop};
            sync_next <= {sync_next[0], btn_next};
            sync_osd  <= {sync_osd[0],  btn_osd};
            sync_disc <= {sync_disc[0], disc_present};
        end
    end

    reg [15:0] presc;
    wire tick = (presc == 16'hFFFF);

    reg [3:0] db, db_prev;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            presc   <= 16'd0;
            db      <= 4'd0;
            db_prev <= 4'd0;
        end else begin
            presc <= presc + 16'd1;
            if (tick) begin
                db      <= {sync_osd[1], sync_next[1], sync_stop[1], sync_play[1]};
                db_prev <= db;
            end
        end
    end

    wire [3:0] edges   = tick ? (db & ~db_prev) : 4'd0;
    wire ev_play = edges[0];
    wire ev_stop = edges[1];
    wire ev_next = edges[2];
    wire ev_osd  = edges[3];
    wire any_ev  = |edges;

    wire disc_in = sync_disc[1] || ctrl[6];

    // ---------------------------------------------------------------
    // Control registers
    // ---------------------------------------------------------------
    reg [7:0] osd_hold;
    reg       host_state_wr;
    reg [1:0] host_state;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ctrl          <= 8'h21;    // video_en + saver_en
            border_colour <= 6'd0;
            progress      <= 8'd0;
            osd_hold      <= 8'd120;
            host_state_wr <= 1'b0;
            host_state    <= ST_STOPPED;
        end else begin
            host_state_wr <= 1'b0;
            if (ev_osd) begin
                // Front-panel OSD button toggles the "always on" mode.
                ctrl[2] <= ~ctrl[2];
            end
            if (reg_wr) begin
                case (reg_addr)
                    4'd0: ctrl          <= reg_data;
                    4'd1: border_colour <= reg_data[5:0];
                    4'd2: progress      <= reg_data;
                    4'd3: begin
                              host_state    <= reg_data[1:0];
                              host_state_wr <= 1'b1;
                          end
                    4'd4: osd_hold      <= reg_data;
                    default: ;
                endcase
            end
        end
    end

    // ---------------------------------------------------------------
    // Transport state machine
    // ---------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= ST_NO_DISC;
        end else if (!disc_in) begin
            state <= ST_NO_DISC;
        end else if (host_state_wr) begin
            state <= host_state;
        end else if (state == ST_NO_DISC) begin
            state <= ST_STOPPED;               // media appeared
        end else if (ev_stop) begin
            state <= ST_STOPPED;
        end else if (ev_play) begin
            case (state)
                ST_PLAYING: state <= ST_PAUSED;
                default:    state <= ST_PLAYING;
            endcase
        end
    end

    // ---------------------------------------------------------------
    // "Next chapter" request, stretched so a polling host cannot miss it
    // ---------------------------------------------------------------
    reg [2:0] next_cnt;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            next_cnt <= 3'd0;
        else if (ev_next)
            next_cnt <= 3'd4;
        else if (frame_start && next_cnt != 3'd0)
            next_cnt <= next_cnt - 3'd1;
    end
    assign next_req = (next_cnt != 3'd0);

    // ---------------------------------------------------------------
    // OSD auto-hide timer
    // ---------------------------------------------------------------
    reg [1:0] state_prev;
    reg [7:0] osd_timer;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            osd_timer  <= 8'd120;
            state_prev <= ST_NO_DISC;
        end else begin
            state_prev <= state;
            if (any_ev || (state != state_prev))
                osd_timer <= osd_hold;
            else if (frame_start && osd_timer != 8'd0)
                osd_timer <= osd_timer - 8'd1;
        end
    end

    assign osd_visible = !ctrl[3] && (ctrl[2] || (osd_timer != 8'd0));

endmodule
