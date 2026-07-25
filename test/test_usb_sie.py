# SPDX-FileCopyrightText: 2025 dvirdc
# SPDX-License-Identifier: Apache-2.0
"""USB full-speed serial interface engine tests.

Two SIEs share a modelled USB bus.  A transmits, B receives, and every test
asserts that the bytes B recovers are exactly the bytes A was given - which
only holds if NRZI encoding, bit stuffing, SYNC framing and EOP detection all
agree between the two halves.
"""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

CLK_NS = 16.666         # 60 MHz (cocotb needs an even number of ps)
BIT_CLKS = 5             # 12 Mbit/s full speed
BYTE_NS = 8 * BIT_CLKS * CLK_NS

# USB PIDs (with their complement in the high nibble)
PID_SETUP = 0x2D
PID_IN    = 0x69
PID_OUT   = 0xE1
PID_DATA0 = 0xC3
PID_ACK   = 0xD2


async def reset(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns", impl="gpi").start())
    dut.rst_n.value = 0
    for sig in ("a_tx_start", "a_tx_valid", "a_tx_last", "a_tx_se0",
                "b_tx_start", "b_tx_valid", "b_tx_last", "b_tx_se0"):
        getattr(dut, sig).value = 0
    dut.a_tx_data.value = 0
    dut.b_tx_data.value = 0
    await Timer(20 * CLK_NS, "ns")
    dut.rst_n.value = 1
    await Timer(20 * CLK_NS, "ns")


async def send(dut, payload):
    """Drive `payload` out of SIE A, honouring its byte handshake."""
    assert payload, "a packet needs at least a PID"

    dut.a_tx_data.value = payload[0]
    dut.a_tx_valid.value = 1
    dut.a_tx_last.value = 1 if len(payload) == 1 else 0
    dut.a_tx_start.value = 1
    await Timer(2 * CLK_NS, "ns")      # a couple of clocks, no edge race
    dut.a_tx_start.value = 0

    index = 0
    # SYNC plus the payload, with generous slack for stuffed bits.
    for _ in range(int((len(payload) + 4) * 8 * BIT_CLKS * 3)):
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        if dut.a_tx_take.value == 1:
            index += 1
            if index < len(payload):
                dut.a_tx_data.value = payload[index]
                dut.a_tx_last.value = 1 if index == len(payload) - 1 else 0
            else:
                dut.a_tx_valid.value = 0
        if index >= len(payload) and dut.a_tx_busy.value == 0:
            return
    raise AssertionError("transmitter never finished the packet")


async def receive(dut, timeout_bytes=64):
    """Collect bytes from SIE B until it reports EOP."""
    got = bytearray()
    errors = 0
    for _ in range(int(timeout_bytes * 8 * BIT_CLKS * 4)):
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        if dut.b_rx_error.value == 1:
            errors += 1
        if dut.b_rx_valid.value == 1:
            got.append(int(dut.b_rx_data.value))
        if dut.b_rx_eop.value == 1:
            return bytes(got), errors
    raise AssertionError(f"no EOP; collected {got.hex()}")


async def roundtrip(dut, payload):
    rx = cocotb.start_soon(receive(dut))
    await send(dut, payload)
    got, errors = await rx
    assert errors == 0, f"receiver flagged {errors} line errors"
    assert got == bytes(payload), \
        f"sent {bytes(payload).hex()}, received {got.hex()}"
    return got


# ===========================================================================
@cocotb.test()
async def test_handshake_packet(dut):
    """A PID-only packet (ACK) survives the wire."""
    await reset(dut)
    await roundtrip(dut, [PID_ACK])


@cocotb.test()
async def test_token_packet(dut):
    """A SETUP token for address 0, endpoint 0: the canonical 2D 00 10."""
    await reset(dut)
    await roundtrip(dut, [PID_SETUP, 0x00, 0x10])


@cocotb.test()
async def test_data_packet(dut):
    """A DATA0 packet carrying a GET_DESCRIPTOR setup request."""
    await reset(dut)
    setup = [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x40, 0x00]
    await roundtrip(dut, [PID_DATA0] + setup + [0x00, 0x00])


@cocotb.test()
async def test_bit_stuffing(dut):
    """All-ones bytes force a stuffed zero after every six ones.

    0xFF runs are the case that breaks a transmitter without stuffing and a
    receiver without un-stuffing; if either side is wrong the byte stream
    comes back shifted.
    """
    await reset(dut)
    await roundtrip(dut, [PID_DATA0] + [0xFF] * 8 + [0x00, 0x00])


@cocotb.test()
async def test_mixed_run_lengths(dut):
    """Patterns that straddle the stuffing boundary in both directions."""
    await reset(dut)
    payload = [PID_DATA0, 0x7F, 0xFE, 0x3F, 0xC0, 0x00, 0xFF, 0x01, 0x80,
               0x55, 0xAA, 0xF0, 0x0F]
    await roundtrip(dut, payload)


@cocotb.test()
async def test_long_packet(dut):
    """A full 64-byte bulk payload, the largest a full-speed endpoint sends."""
    await reset(dut)
    payload = [PID_DATA0] + [(i * 37) & 0xFF for i in range(64)] + [0x12, 0x34]
    await roundtrip(dut, payload)


@cocotb.test()
async def test_back_to_back_packets(dut):
    """The receiver re-arms after EOP and catches the next packet."""
    await reset(dut)
    await roundtrip(dut, [PID_IN, 0x01, 0xE8])
    await Timer(2 * BYTE_NS, "ns")
    await roundtrip(dut, [PID_ACK])
    await Timer(2 * BYTE_NS, "ns")
    await roundtrip(dut, [PID_DATA0, 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x00])


@cocotb.test()
async def test_bus_idles_j(dut):
    """With nobody driving, the bus sits in J and neither SIE sees a packet."""
    await reset(dut)
    await Timer(20 * BYTE_NS, "ns")
    assert dut.a_bus_j.value == 1, "bus is not idling in J"
    assert dut.a_bus_se0.value == 0, "bus is in SE0 while idle"
    assert dut.b_rx_active.value == 0, "receiver triggered on an idle bus"


@cocotb.test()
async def test_se0_drive(dut):
    """tx_se0 forces SE0, which is how the host signals a bus reset."""
    await reset(dut)
    dut.a_tx_se0.value = 1
    await Timer(10 * CLK_NS, "ns")
    assert dut.a_oe.value == 1, "SE0 request did not enable the driver"
    assert dut.b_bus_se0.value == 1, "bus is not in SE0"
    dut.a_tx_se0.value = 0
    await Timer(10 * CLK_NS, "ns")
    assert dut.b_bus_j.value == 1, "bus did not return to idle J"
