// SPDX-FileCopyrightText: 2025 dvirdc
// SPDX-License-Identifier: Apache-2.0

`default_nettype none

// Small synchronous FIFO that decouples the SPI byte rate from the pixel rate.
//
// The read data is combinational out of the register array, so the decoder can
// pop and use a token in the same system clock cycle.
//
// `flush` empties the FIFO in one cycle and is used at the start of vertical
// blanking so that every frame starts from a known, clean state: a host that
// sent too few or too many tokens for one frame cannot corrupt the next one.

module token_fifo #(
    parameter W  = 16,   // token width
    parameter AW = 3     // address width -> depth = 2**AW
) (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          flush,

    input  wire          wr_en,
    input  wire [W-1:0]  wr_data,

    input  wire          rd_en,
    output wire [W-1:0]  rd_data,

    output wire          empty,
    output wire          ready,      // room for at least 2 more tokens
    output reg           overflow    // sticky: a write was dropped
);
    localparam DEPTH = (1 << AW);

    reg [W-1:0]  mem [0:DEPTH-1];
    reg [AW-1:0] wr_ptr;
    reg [AW-1:0] rd_ptr;
    reg [AW:0]   count;

    assign rd_data = mem[rd_ptr];
    assign empty   = (count == 0);

    wire full      = (count == DEPTH[AW:0]);
    assign ready   = (count <= (DEPTH[AW:0] - 2));

    wire do_wr = wr_en && !full && !flush;
    wire do_rd = rd_en && !empty && !flush;

    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_ptr   <= {AW{1'b0}};
            rd_ptr   <= {AW{1'b0}};
            count    <= {(AW+1){1'b0}};
            overflow <= 1'b0;
            for (i = 0; i < DEPTH; i = i + 1)
                mem[i] <= {W{1'b0}};
        end else begin
            if (flush) begin
                wr_ptr <= {AW{1'b0}};
                rd_ptr <= {AW{1'b0}};
                count  <= {(AW+1){1'b0}};
            end else begin
                if (do_wr) begin
                    mem[wr_ptr] <= wr_data;
                    wr_ptr      <= wr_ptr + 1'b1;
                end
                if (do_rd)
                    rd_ptr <= rd_ptr + 1'b1;

                case ({do_wr, do_rd})
                    2'b10:   count <= count + 1'b1;
                    2'b01:   count <= count - 1'b1;
                    default: count <= count;
                endcase
            end

            // Sticky overflow flag, cleared by the per-frame flush.
            if (flush)
                overflow <= 1'b0;
            else if (wr_en && full)
                overflow <= 1'b1;
        end
    end

endmodule
