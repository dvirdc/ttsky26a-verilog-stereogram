# Cocotb regression for the Icepi Zero DVD player.
#
#   make            run every testbench
#   make usb_sie    USB serial interface engine only
#   make video      decoder / frame buffer / scan-out only

.PHONY: all usb_sie video clean

all: usb_sie video

usb_sie:
	$(MAKE) -f Makefile.tb TB=tb_usb_sie MODULE=test_usb_sie \
	        SOURCES="../rtl/usb/usb_fs_sie.v"

video:
	$(MAKE) -f Makefile.tb TB=tb_video MODULE=test_video \
	        SOURCES="../rtl/video/video_timing.v ../rtl/video/framebuffer.v \
	                 ../rtl/video/scanout.v ../rtl/video/rle_frame_decoder.v \
	                 ../rtl/video/osd.v ../rtl/video/dvd_logo.v \
	                 ../rtl/video/player_ctrl.v ../rtl/video/demo_source.v"

clean:
	rm -rf sim_build results_*.xml *.fst __pycache__
