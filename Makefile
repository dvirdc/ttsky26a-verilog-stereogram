# DVD Video Player for the Icepi Zero (Lattice ECP5-25F, CABGA256)
#
#   make          synthesise + place & route + pack -> build/player.bit
#   make prog     load into SRAM (lost on power cycle)
#   make flash    write to the on-board QSPI flash
#   make lint     verilator lint of the whole design
#   make sim      cocotb regression
#
# Toolchain: yosys, nextpnr-ecp5, prjtrellis (ecppack), openFPGALoader.

TOP      := top
DEVICE   := 25k
PACKAGE  := CABGA256
LPF      := boards/icepi_zero/icepi_zero.lpf
BUILD    := build

RTL := \
	rtl/top_icepi_zero.v \
	rtl/hdmi/dvi_pll.v \
	rtl/hdmi/tmds_encoder.v \
	rtl/hdmi/hdmi_tx.v \
	rtl/video/video_timing.v \
	rtl/video/framebuffer.v \
	rtl/video/scanout.v \
	rtl/video/rle_frame_decoder.v \
	rtl/video/demo_source.v \
	rtl/video/osd.v \
	rtl/video/dvd_logo.v \
	rtl/video/player_ctrl.v

# Sources that are simulator-friendly (no vendor primitives).
SIM_RTL := $(filter-out rtl/hdmi/dvi_pll.v rtl/top_icepi_zero.v,$(RTL))

.PHONY: all prog flash lint sim clean

all: $(BUILD)/player.bit

$(BUILD)/player.json: $(RTL)
	@mkdir -p $(BUILD)
	yosys -p "read_verilog $(RTL); synth_ecp5 -top $(TOP) -json $@" > $(BUILD)/yosys.log
	@grep -A30 "Printing statistics" $(BUILD)/yosys.log | tail -25 || true

$(BUILD)/player.config: $(BUILD)/player.json $(LPF)
	nextpnr-ecp5 --$(DEVICE) --package $(PACKAGE) --lpf $(LPF) \
	             --json $< --textcfg $@ 2>&1 | tee $(BUILD)/nextpnr.log
	@grep -E "Max frequency|Info: Device utilisation|^Info:  *(TRELLIS_COMB|TRELLIS_FF|DP16KD|EHXPLLL)" \
	      $(BUILD)/nextpnr.log || true

$(BUILD)/player.bit: $(BUILD)/player.config
	ecppack --compress $< $@

prog: $(BUILD)/player.bit
	openFPGALoader -b icepi-zero $<

flash: $(BUILD)/player.bit
	openFPGALoader -b icepi-zero $< --write-flash

lint:
	verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
	          --top-module $(TOP) $(RTL) 2>&1 | head -60

sim:
	$(MAKE) -C test

clean:
	rm -rf $(BUILD)
	$(MAKE) -C test clean
