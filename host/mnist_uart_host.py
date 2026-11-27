#!/usr/bin/env python3
"""Host serial client and accuracy benchmark tool for the RISC-V + CNN UART SoC."""

from __future__ import annotations

import argparse
import csv
import gzip
import socket
import struct
import tempfile
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Protocol, Sequence, Tuple

# -----------------------------------------------------------------------------
# Protocol Constants (must match code/sw_prod/uart_proto.h)
# -----------------------------------------------------------------------------
PROTO_VERSION = 1
SOF_HOST = 0xAA
SOF_DEV = 0x55
RESP_LEN = 11

WEIGHT_WORDS = 3380
IMG_WORDS = 196
IMG_BYTES = 784
MAX_WBLK_WORDS = 256

CMD_PING = 0x01
CMD_WEIGHT_BEGIN = 0x02
CMD_WEIGHT_BLOCK = 0x03
CMD_INFER_IMAGE = 0x04
CMD_RESET_CNN = 0x05

STATUS_ACK_OK = 0x00
STATUS_NACK_CRC = 0x01
STATUS_NACK_RX_ERR = 0x02
STATUS_NACK_TIMEOUT = 0x03
STATUS_NACK_BAD_CMD = 0x04
STATUS_NACK_BAD_LEN = 0x05
STATUS_NACK_NO_WGHT = 0x06
STATUS_NACK_BAD_OFF = 0x07
STATUS_NACK_CNN_TO = 0x08

STATUS_NAMES: Dict[int, str] = {
    STATUS_ACK_OK: "ACK_OK",
    STATUS_NACK_CRC: "NACK_CRC",
    STATUS_NACK_RX_ERR: "NACK_RX_ERR",
    STATUS_NACK_TIMEOUT: "NACK_TIMEOUT",
    STATUS_NACK_BAD_CMD: "NACK_BAD_CMD",
    STATUS_NACK_BAD_LEN: "NACK_BAD_LEN",
    STATUS_NACK_NO_WGHT: "NACK_NO_WGHT",
    STATUS_NACK_BAD_OFF: "NACK_BAD_OFF",
    STATUS_NACK_CNN_TO: "NACK_CNN_TO",
}

RETRIABLE_STATUSES = {STATUS_NACK_CRC, STATUS_NACK_RX_ERR, STATUS_NACK_TIMEOUT}

FLAG_WEIGHTS_LOADED = 1 << 0
FLAG_WEIGHTS_REUSED = 1 << 1
FLAG_CNN_DONE = 1 << 2
FLAG_VERSION_SHIFT = 4

CRC8_NIB = (
    0x00, 0x07, 0x0E, 0x09, 0x1C, 0x1B, 0x12, 0x15,
    0x38, 0x3F, 0x36, 0x31, 0x24, 0x23, 0x2A, 0x2D,
)

HOST_DIR = Path(__file__).resolve().parent
DEFAULT_WEIGHTS_HEX = HOST_DIR / "fc_weights_32b.hex"
DEFAULT_TEST_IMAGES_HEX = HOST_DIR / "test_images_32b.hex"
DEFAULT_TEST_EXPECTED_HEX = HOST_DIR / "test_expected.hex"


# -----------------------------------------------------------------------------
# CRC-8 & Framing Codec
# -----------------------------------------------------------------------------
def crc8_bytes(data: bytes, init: int = 0) -> int:
    """Bitwise CRC-8 (poly 0x07, MSB-first)."""
    crc = init & 0xFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            if crc & 0x80:
                crc = ((crc << 1) ^ 0x07) & 0xFF
            else:
                crc = (crc << 1) & 0xFF
    return crc


def crc8_bytes_nib(data: bytes, init: int = 0) -> int:
    """16-entry nibble-table CRC-8 matching C firmware implementation."""
    crc = init & 0xFF
    for byte in data:
        crc ^= byte
        crc = ((crc << 4) & 0xFF) ^ CRC8_NIB[crc >> 4]
        crc = ((crc << 4) & 0xFF) ^ CRC8_NIB[crc >> 4]
    return crc


@dataclass(frozen=True)
class Telemetry:
    status: int
    cmd_echo: int
    seq_echo: int
    flags: int
    pred: int
    value: int

    @property
    def version(self) -> int:
        return (self.flags >> FLAG_VERSION_SHIFT) & 0x0F

    @property
    def weights_loaded(self) -> bool:
        return bool(self.flags & FLAG_WEIGHTS_LOADED)

    @property
    def weights_reused(self) -> bool:
        return bool(self.flags & FLAG_WEIGHTS_REUSED)

    @property
    def cnn_done(self) -> bool:
        return bool(self.flags & FLAG_CNN_DONE)

    @property
    def status_name(self) -> str:
        return STATUS_NAMES.get(self.status, f"UNKNOWN(0x{self.status:02X})")


def build_frame(cmd: int, seq: int, payload: bytes = b"") -> bytes:
    header = struct.pack("<BBBH", SOF_HOST, cmd & 0xFF, seq & 0xFF, len(payload))
    crc = crc8_bytes(header[1:] + payload)
    return header + payload + bytes((crc,))


def parse_telemetry(pkt: bytes) -> Telemetry:
    if len(pkt) != RESP_LEN:
        raise ValueError(f"Expected {RESP_LEN}-byte telemetry packet, got {len(pkt)}")
    if pkt[0] != SOF_DEV:
        raise ValueError(f"Invalid telemetry SOF: 0x{pkt[0]:02X}")
    calc = crc8_bytes(pkt[1:10])
    if pkt[10] != calc:
        raise ValueError(f"Telemetry CRC mismatch: got 0x{pkt[10]:02X}, expected 0x{calc:02X}")
    status, cmd_echo, seq_echo, flags, pred, value = struct.unpack("<BBBBBI", pkt[1:10])
    return Telemetry(
        status=status,
        cmd_echo=cmd_echo,
        seq_echo=seq_echo,
        flags=flags,
        pred=pred,
        value=value,
    )


# -----------------------------------------------------------------------------
# Transport Layer & Client
# -----------------------------------------------------------------------------
class ByteTransport(Protocol):
    def write(self, data: bytes) -> int: ...
    def read(self, size: int = 1) -> bytes: ...
    def flush(self) -> None: ...
    def reset_input_buffer(self) -> None: ...
    def close(self) -> None: ...


class SerialTransport:
    """pyserial wrapper loaded lazily so offline --self-test needs no external deps."""

    def __init__(self, port: str, baud: int = 115200, timeout: float = 1.0) -> None:
        try:
            import serial  # type: ignore[import-not-found]
        except ImportError as exc:
            raise RuntimeError(
                "pyserial is required for hardware serial access. "
                "Install it with: pip install pyserial"
            ) from exc

        self._ser = serial.Serial(
            port=port,
            baudrate=baud,
            bytesize=serial.EIGHTBITS,
            parity=serial.PARITY_NONE,
            stopbits=serial.STOPBITS_ONE,
            timeout=timeout,
            write_timeout=timeout,
        )
        self._ser.reset_input_buffer()
        self._ser.reset_output_buffer()

    def write(self, data: bytes) -> int:
        return int(self._ser.write(data))

    def read(self, size: int = 1) -> bytes:
        return bytes(self._ser.read(size))

    def flush(self) -> None:
        self._ser.flush()

    def reset_input_buffer(self) -> None:
        self._ser.reset_input_buffer()

    def close(self) -> None:
        self._ser.close()


class TcpTransport:
    """TCP byte-stream transport for System Console JTAG bridge (--jtag / --tcp)."""

    def __init__(self, host: str = "127.0.0.1", port: int = 5555, timeout: float = 3.0) -> None:
        self._timeout = timeout
        try:
            self._sock = socket.create_connection((host, port), timeout=timeout)
        except OSError as exc:
            raise RuntimeError(
                f"Could not connect to TCP JTAG bridge at {host}:{port}: {exc}\n"
                "Start it first with System Console running code/host/jtag_tcp_bridge.tcl."
            ) from exc
        self._sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self._sock.settimeout(timeout)
        self._buf = bytearray()

    def write(self, data: bytes) -> int:
        self._sock.sendall(data)
        return len(data)

    def read(self, size: int = 1) -> bytes:
        if size <= 0:
            return b""
        deadline = time.monotonic() + self._timeout
        while len(self._buf) < size:
            rem = deadline - time.monotonic()
            if rem <= 0.0:
                break
            self._sock.settimeout(rem)
            try:
                chunk = self._sock.recv(max(4096, size - len(self._buf)))
            except socket.timeout:
                break
            if not chunk:
                break
            self._buf.extend(chunk)
        out = bytes(self._buf[:size])
        del self._buf[:size]
        return out

    def flush(self) -> None:
        pass

    def reset_input_buffer(self) -> None:
        self._buf.clear()
        self._sock.settimeout(0.0)
        try:
            while True:
                chunk = self._sock.recv(4096)
                if not chunk:
                    break
        except (BlockingIOError, socket.timeout):
            pass
        finally:
            self._sock.settimeout(self._timeout)

    def close(self) -> None:
        self._sock.close()


class ProtocolError(RuntimeError):
    """Raised on unrecoverable UART protocol failure or non-ACK device status."""

    def __init__(self, message: str, telemetry: Optional[Telemetry] = None) -> None:
        super().__init__(message)
        self.telemetry = telemetry


class MnistUartClient:
    """Framed Stop-and-Wait UART client for the SCR1 + CNN SoC."""

    def __init__(
        self,
        transport: ByteTransport,
        max_retries: int = 5,
        retry_delay_s: float = 0.01,
    ) -> None:
        self.transport = transport
        self.max_retries = max_retries
        self.retry_delay_s = retry_delay_s
        self._seq = 0
        self.total_retries = 0

    def _next_seq(self) -> int:
        self._seq = (self._seq % 255) + 1
        return self._seq

    def _read_telemetry(self) -> Telemetry:
        for _ in range(256):
            b = self.transport.read(1)
            if not b:
                raise TimeoutError("Timed out waiting for telemetry SOF (0x55)")
            if b[0] == SOF_DEV:
                rest = self.transport.read(RESP_LEN - 1)
                if len(rest) != (RESP_LEN - 1):
                    raise TimeoutError(
                        f"Timed out mid-telemetry packet ({len(rest)}/{RESP_LEN - 1} bytes)"
                    )
                return parse_telemetry(b + rest)
        raise ProtocolError("Exceeded 256 junk bytes waiting for telemetry SOF")

    def exchange(
        self,
        cmd: int,
        payload: bytes = b"",
        retry_on_nack: bool = True,
    ) -> Telemetry:
        seq = self._next_seq()
        frame = build_frame(cmd, seq, payload)
        attempts = (self.max_retries + 1) if retry_on_nack else 1
        last_err: Optional[Exception] = None

        for attempt in range(attempts):
            if attempt > 0:
                self.total_retries += 1
                self.transport.reset_input_buffer()
                if self.retry_delay_s > 0.0:
                    time.sleep(self.retry_delay_s)

            self.transport.write(frame)
            self.transport.flush()

            try:
                tel = self._read_telemetry()
            except (TimeoutError, ValueError) as exc:
                last_err = exc
                continue

            if (tel.cmd_echo not in (cmd, 0)) or (tel.seq_echo not in (seq, 0)):
                last_err = ProtocolError(
                    f"Echo mismatch: got cmd=0x{tel.cmd_echo:02X} seq={tel.seq_echo}, "
                    f"expected cmd=0x{cmd:02X} seq={seq}",
                    tel,
                )
                continue

            if retry_on_nack and (tel.status in RETRIABLE_STATUSES):
                last_err = ProtocolError(f"Transient device NACK: {tel.status_name}", tel)
                continue

            return tel

        raise ProtocolError(
            f"Command 0x{cmd:02X} (seq={seq}) failed after {attempts} attempt(s): {last_err}"
        )

    def ping(self) -> Telemetry:
        tel = self.exchange(CMD_PING)
        if tel.status != STATUS_ACK_OK:
            raise ProtocolError(f"PING failed: {tel.status_name}", tel)
        return tel

    def reset_cnn(self) -> Telemetry:
        tel = self.exchange(CMD_RESET_CNN)
        if tel.status != STATUS_ACK_OK:
            raise ProtocolError(f"RESET_CNN failed: {tel.status_name}", tel)
        return tel

    def load_weights(self, weight_words: Sequence[int], progress: bool = True) -> Telemetry:
        if len(weight_words) != WEIGHT_WORDS:
            raise ValueError(f"Expected {WEIGHT_WORDS} weight words, got {len(weight_words)}")

        tel = self.exchange(CMD_WEIGHT_BEGIN)
        if tel.status != STATUS_ACK_OK:
            raise ProtocolError(f"WEIGHT_BEGIN failed: {tel.status_name}", tel)

        total_blocks = (WEIGHT_WORDS + MAX_WBLK_WORDS - 1) // MAX_WBLK_WORDS
        offset = 0
        block_idx = 0
        last_tel = tel

        while offset < WEIGHT_WORDS:
            n_words = min(MAX_WBLK_WORDS, WEIGHT_WORDS - offset)
            chunk = weight_words[offset : offset + n_words]
            payload = struct.pack(f"<H{n_words}I", offset, *chunk)
            last_tel = self.exchange(CMD_WEIGHT_BLOCK, payload)
            if last_tel.status != STATUS_ACK_OK:
                raise ProtocolError(
                    f"WEIGHT_BLOCK@{offset} failed: {last_tel.status_name}", last_tel
                )
            offset += n_words
            block_idx += 1
            if progress:
                print(
                    f"\r  Uploading weights: {block_idx}/{total_blocks} blocks ({offset}/{WEIGHT_WORDS} words)",
                    end="",
                    flush=True,
                )

        if progress:
            print()

        if (last_tel.value != WEIGHT_WORDS) or (not last_tel.weights_loaded):
            raise ProtocolError(
                f"Weight upload incomplete: value={last_tel.value}, loaded={last_tel.weights_loaded}",
                last_tel,
            )
        return last_tel

    def infer_image(self, img_bytes: bytes) -> Telemetry:
        if len(img_bytes) != IMG_BYTES:
            raise ValueError(f"Expected {IMG_BYTES} image bytes, got {len(img_bytes)}")
        tel = self.exchange(CMD_INFER_IMAGE, img_bytes)
        if tel.status != STATUS_ACK_OK:
            raise ProtocolError(f"INFER_IMAGE failed: {tel.status_name}", tel)
        return tel


# -----------------------------------------------------------------------------
# Dataset Loaders
# -----------------------------------------------------------------------------
def load_hex_words(path: Path) -> List[int]:
    words: List[int] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        tok = raw.strip()
        if not tok or tok.startswith("@") or tok.startswith("//"):
            continue
        words.append(int(tok.replace("_", ""), 16))
    return words


def load_golden_hex(
    images_hex: Path, expected_hex: Path
) -> Tuple[List[bytes], List[int], List[int]]:
    img_words = load_hex_words(images_hex)
    exp_words = load_hex_words(expected_hex)
    if (len(img_words) % IMG_WORDS) != 0:
        raise ValueError(f"{images_hex}: word count {len(img_words)} not multiple of {IMG_WORDS}")
    n_imgs = len(img_words) // IMG_WORDS
    if len(exp_words) < (n_imgs * 12):
        raise ValueError(f"{expected_hex}: expected at least {n_imgs * 12} words, got {len(exp_words)}")

    images: List[bytes] = []
    golden_preds: List[int] = []
    true_labels: List[int] = []

    for idx in range(n_imgs):
        w_slice = img_words[idx * IMG_WORDS : (idx + 1) * IMG_WORDS]
        images.append(struct.pack(f"<{IMG_WORDS}I", *w_slice))
        golden_preds.append(exp_words[idx * 12 + 10] & 0xF)
        true_labels.append(exp_words[idx * 12 + 11] & 0xF)

    return images, golden_preds, true_labels


def _read_maybe_gzip(path: Path) -> bytes:
    raw = path.read_bytes()
    if raw[:2] == b"\x1f\x8b":
        return gzip.decompress(raw)
    return raw


def load_mnist_idx(
    images_path: Path,
    labels_path: Path,
    offset: int = 0,
    count: Optional[int] = None,
) -> Tuple[List[bytes], List[int]]:
    img_buf = _read_maybe_gzip(images_path)
    lbl_buf = _read_maybe_gzip(labels_path)

    magic_i, num_i, rows, cols = struct.unpack(">IIII", img_buf[:16])
    if (magic_i != 2051) or (rows != 28) or (cols != 28):
        raise ValueError(f"{images_path}: invalid IDX3 image header {(magic_i, num_i, rows, cols)}")

    magic_l, num_l = struct.unpack(">II", lbl_buf[:8])
    if magic_l != 2049:
        raise ValueError(f"{labels_path}: invalid IDX1 label header {(magic_l, num_l)}")

    total = min(num_i, num_l)
    if offset < 0 or offset >= total:
        raise ValueError(f"Offset {offset} out of range [0, {total - 1}]")
    end = total if count is None else min(total, offset + max(0, count))

    images: List[bytes] = []
    labels: List[int] = []
    for idx in range(offset, end):
        start_b = 16 + idx * IMG_BYTES
        img = img_buf[start_b : start_b + IMG_BYTES]
        if len(img) != IMG_BYTES:
            raise ValueError(f"{images_path}: truncated record {idx}")
        images.append(img)
        labels.append(lbl_buf[8 + idx])

    return images, labels


# -----------------------------------------------------------------------------
# Offline Reference Emulator & Self-Test
# -----------------------------------------------------------------------------
class MockFpgaTransport:
    """Reference emulator of code/sw_prod/main.c for offline host self-testing."""

    def __init__(
        self,
        oracle_preds: Dict[bytes, int],
        inject_rx_crc_nack_cmds: Optional[set] = None,
        drop_reply_on_calls: Optional[set] = None,
        corrupt_reply_crc_calls: Optional[set] = None,
    ) -> None:
        self.oracle_preds = oracle_preds
        self.inject_rx_crc_nack_cmds = inject_rx_crc_nack_cmds or set()
        self.drop_reply_on_calls = drop_reply_on_calls or set()
        self.corrupt_reply_crc_calls = corrupt_reply_crc_calls or set()

        self.weights_mem: List[int] = [0] * WEIGHT_WORDS
        self.w_cur_words = 0
        self.w_prev_off = 0
        self.w_prev_len = 0
        self.has_prev_block = False
        self.weights_loaded = False
        self.cnn_weights_primed = False
        self._rx_buf = bytearray()
        self._call_num = 0

    def _pack_reply(
        self, status: int, cmd: int, seq: int, flags: int, pred: int, value: int
    ) -> bytes:
        body = struct.pack("<BBBBBI", status, cmd, seq, flags, pred, value)
        crc = crc8_bytes_nib(body)
        if self._call_num in self.corrupt_reply_crc_calls:
            crc ^= 0xFF
        return bytes((SOF_DEV,)) + body + bytes((crc,))

    def _flags(self, reused: bool = False, done: bool = False) -> int:
        f = PROTO_VERSION << FLAG_VERSION_SHIFT
        if self.weights_loaded:
            f |= FLAG_WEIGHTS_LOADED
        if reused:
            f |= FLAG_WEIGHTS_REUSED
        if done:
            f |= FLAG_CNN_DONE
        return f

    def write(self, data: bytes) -> int:
        self._call_num += 1
        if len(data) < 6 or data[0] != SOF_HOST:
            raise AssertionError("Malformed frame sent to MockFpgaTransport")

        cmd, seq, length = struct.unpack("<BBH", data[1:5])
        payload = data[5 : 5 + length]
        rx_crc = data[5 + length]
        calc_crc = crc8_bytes_nib(data[1 : 5 + length])

        if self._call_num in self.drop_reply_on_calls:
            # Simulates ACK lost on return path after device processed frame normally
            pass

        if cmd in self.inject_rx_crc_nack_cmds:
            self.inject_rx_crc_nack_cmds.remove(cmd)
            reply = self._pack_reply(STATUS_NACK_CRC, cmd, seq, self._flags(), 0xFF, self.w_cur_words)
        elif rx_crc != calc_crc:
            reply = self._pack_reply(STATUS_NACK_CRC, cmd, seq, self._flags(), 0xFF, self.w_cur_words)
        elif cmd == CMD_PING and length == 0:
            reply = self._pack_reply(STATUS_ACK_OK, cmd, seq, self._flags(), 0xFF, self.w_cur_words)
        elif cmd == CMD_WEIGHT_BEGIN and length == 0:
            self.w_cur_words = 0
            self.w_prev_off = 0
            self.w_prev_len = 0
            self.has_prev_block = False
            self.weights_loaded = False
            self.cnn_weights_primed = False
            reply = self._pack_reply(STATUS_ACK_OK, cmd, seq, self._flags(), 0xFF, 0)
        elif cmd == CMD_WEIGHT_BLOCK and 6 <= length <= (2 + 4 * MAX_WBLK_WORDS):
            (word_off,) = struct.unpack("<H", payload[:2])
            n_words = (length - 2) // 4
            words = struct.unpack(f"<{n_words}I", payload[2:])
            in_bounds = (word_off + n_words) <= WEIGHT_WORDS
            is_next = word_off == self.w_cur_words
            is_retry = self.has_prev_block and (word_off == self.w_prev_off) and (n_words == self.w_prev_len)
            if not (in_bounds and (is_next or is_retry)):
                reply = self._pack_reply(STATUS_NACK_BAD_OFF, cmd, seq, self._flags(), 0xFF, self.w_cur_words)
            else:
                self.weights_mem[word_off : word_off + n_words] = words
                if is_next:
                    self.w_prev_off = word_off
                    self.w_prev_len = n_words
                    self.has_prev_block = True
                    self.w_cur_words = word_off + n_words
                    if self.w_cur_words == WEIGHT_WORDS:
                        self.weights_loaded = True
                reply = self._pack_reply(STATUS_ACK_OK, cmd, seq, self._flags(), 0xFF, self.w_cur_words)
        elif cmd == CMD_INFER_IMAGE and length == IMG_BYTES:
            if not self.weights_loaded:
                reply = self._pack_reply(STATUS_NACK_NO_WGHT, cmd, seq, self._flags(), 0xFF, self.w_cur_words)
            else:
                reused = self.cnn_weights_primed
                self.cnn_weights_primed = True
                cycles = 824 if reused else 7585
                pred = self.oracle_preds.get(payload, 0)
                reply = self._pack_reply(STATUS_ACK_OK, cmd, seq, self._flags(reused, True), pred, cycles)
        elif cmd == CMD_RESET_CNN and length == 0:
            self.cnn_weights_primed = False
            reply = self._pack_reply(STATUS_ACK_OK, cmd, seq, self._flags(), 0xFF, self.w_cur_words)
        else:
            reply = self._pack_reply(STATUS_NACK_BAD_CMD, cmd, seq, self._flags(), 0xFF, self.w_cur_words)

        if self._call_num not in self.drop_reply_on_calls:
            self._rx_buf.extend(reply)
        else:
            self.drop_reply_on_calls.remove(self._call_num)
        return len(data)

    def read(self, size: int = 1) -> bytes:
        chunk = bytes(self._rx_buf[:size])
        del self._rx_buf[:size]
        return chunk

    def flush(self) -> None:
        return

    def reset_input_buffer(self) -> None:
        self._rx_buf.clear()

    def close(self) -> None:
        self._rx_buf.clear()


def run_self_test() -> int:
    print("=== Running Offline Host Protocol & Codec Self-Test ===")

    # 1. Cross-check bitwise CRC-8 vs firmware 16-entry nibble table
    for b in range(256):
        assert crc8_bytes(bytes((b,))) == crc8_bytes_nib(bytes((b,))), f"CRC8 mismatch @ 0x{b:02X}"
    vec = b"\x01\x02\x10\x03" + bytes(range(64))
    assert crc8_bytes(vec) == crc8_bytes_nib(vec)
    print("  [PASS] CRC-8 bitwise vs C-nibble table exact across all 256 byte values + vector")

    # 2. Verify telemetry pack/parse round-trip
    body = struct.pack("<BBBBBI", STATUS_ACK_OK, CMD_INFER_IMAGE, 7, 0x17, 2, 824)
    pkt = bytes((SOF_DEV,)) + body + bytes((crc8_bytes(body),))
    tel = parse_telemetry(pkt)
    assert tel.version == 1 and tel.weights_loaded and tel.weights_reused and tel.cnn_done
    assert tel.pred == 2 and tel.value == 824
    print("  [PASS] 11-byte Telemetry codec round-trip exact")

    # 3. Verify repo golden weights and images loaders
    weights = load_hex_words(DEFAULT_WEIGHTS_HEX)
    assert len(weights) == WEIGHT_WORDS
    images, g_preds, t_labels = load_golden_hex(DEFAULT_TEST_IMAGES_HEX, DEFAULT_TEST_EXPECTED_HEX)
    assert len(images) == 5 and all(len(im) == IMG_BYTES for im in images)
    print(f"  [PASS] Loaded {len(weights)} FC weights and {len(images)} golden images from repo")

    # 4. Synthetic IDX3/IDX1 + gzip round-trip test
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)
        idx_img_p = tmp / "t-images-idx3-ubyte.gz"
        idx_lbl_p = tmp / "t-labels-idx1-ubyte"
        hdr_i = struct.pack(">IIII", 2051, 2, 28, 28)
        hdr_l = struct.pack(">II", 2049, 2)
        idx_img_p.write_bytes(gzip.compress(hdr_i + images[0] + images[1]))
        idx_lbl_p.write_bytes(hdr_l + bytes((t_labels[0], t_labels[1])))
        l_imgs, l_lbls = load_mnist_idx(idx_img_p, idx_lbl_p, offset=1, count=1)
        assert l_imgs == [images[1]] and l_lbls == [t_labels[1]]
    print("  [PASS] MNIST IDX3/IDX1 + gzip loader verified")

    # 5. MockFpgaTransport client protocol flow with injected CRC NACK, corrupted reply CRC, & dropped ACK
    oracle = {im: pred for im, pred in zip(images, g_preds)}
    mock = MockFpgaTransport(
        oracle_preds=oracle,
        inject_rx_crc_nack_cmds={CMD_WEIGHT_BLOCK},
        drop_reply_on_calls={5},       # Drops ACK on block 0 retry -> tests idempotent duplicate upload
        corrupt_reply_crc_calls={10},  # Corrupts telemetry CRC mid-upload -> tests host retry
    )
    client = MnistUartClient(mock, max_retries=5, retry_delay_s=0.0)

    p0 = client.ping()
    assert not p0.weights_loaded and p0.value == 0

    nack = client.exchange(CMD_INFER_IMAGE, images[0], retry_on_nack=False)
    assert nack.status == STATUS_NACK_NO_WGHT

    w_tel = client.load_weights(weights, progress=False)
    assert w_tel.weights_loaded and w_tel.value == WEIGHT_WORDS
    assert mock.weights_mem == weights
    assert client.total_retries == 3

    for idx, (im, g_pred) in enumerate(zip(images, g_preds)):
        res = client.infer_image(im)
        assert res.pred == g_pred and res.cnn_done
        assert res.weights_reused == (idx > 0)
        assert res.value == (7585 if idx == 0 else 824)

    r_tel = client.reset_cnn()
    assert r_tel.weights_loaded and r_tel.value == WEIGHT_WORDS
    after_rst = client.infer_image(images[0])
    assert (not after_rst.weights_reused) and after_rst.value == 7585 and after_rst.pred == g_preds[0]

    print(
        f"  [PASS] MockFPGA full protocol flow (retries={client.total_retries}, "
        "3380 weights exact, 5/5 images exact, RESET_CNN verified)"
    )

    # 6. TcpTransport localhost loopback sanity check (no hardware required)
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as srv:
        srv.bind(("127.0.0.1", 0))
        srv.listen(1)
        srv_port = srv.getsockname()[1]

        def _echo_once() -> None:
            conn, _ = srv.accept()
            with conn:
                conn.sendall(b"\xAA\x55" + conn.recv(64))

        t = threading.Thread(target=_echo_once, daemon=True)
        t.start()
        tcp = TcpTransport("127.0.0.1", srv_port, timeout=1.0)
        try:
            tcp.write(b"ZDJT")
            assert tcp.read(6) == b"\xAA\x55ZDJT"
        finally:
            tcp.close()
            t.join(timeout=1.0)
    print("  [PASS] TcpTransport localhost socket round-trip verified")

    print("=== ALL HOST SELF-TESTS PASSED ===")
    return 0


# -----------------------------------------------------------------------------
# Interactive / CLI Actions
# -----------------------------------------------------------------------------
def print_confusion_matrix(cm: List[List[int]]) -> None:
    print("\nConfusion Matrix (rows = true label, cols = predicted):")
    header = "     " + " ".join(f"{c:>4d}" for c in range(10))
    print(header)
    for r in range(10):
        row_str = " ".join(f"{cm[r][c]:>4d}" for c in range(10))
        print(f"  {r}: {row_str}")


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="MNIST FPGA CNN UART Host Tool (SCR1 + AHB UART + Binarized CNN SoC)"
    )
    parser.add_argument("--port", help="Serial port (e.g. COM3 or /dev/ttyUSB0)")
    parser.add_argument(
        "--tcp",
        metavar="HOST:PORT",
        help="TCP socket UART bridge endpoint (e.g. 127.0.0.1:5555)",
    )
    parser.add_argument(
        "--jtag",
        action="store_true",
        help="Connect via System Console JTAG TCP bridge on 127.0.0.1:5555",
    )
    parser.add_argument("--baud", type=int, default=115200, help="UART baud rate (default: 115200)")
    parser.add_argument(
        "--timeout",
        type=float,
        default=None,
        help="Read timeout in seconds (default: 1.0 serial, 3.0 TCP/JTAG)",
    )
    parser.add_argument("--fclk-mhz", type=float, default=50.0, help="FPGA clock frequency in MHz")
    parser.add_argument("--retries", type=int, default=5, help="Max retries per frame on NACK/timeout")

    parser.add_argument("--ping", action="store_true", help="Send CMD_PING and display device state")
    parser.add_argument("--reset-cnn", action="store_true", help="Send CMD_RESET_CNN (keep SRAM weights)")
    parser.add_argument("--load-weights", action="store_true", help="Upload 3,380 FC weights over UART")
    parser.add_argument(
        "--weights-hex",
        type=Path,
        default=DEFAULT_WEIGHTS_HEX,
        help="Path to 32-bit hex FC weights file",
    )
    parser.add_argument(
        "--test-hex",
        action="store_true",
        help="Stream 5 golden vectors from test_images_32b.hex / test_expected.hex",
    )
    parser.add_argument(
        "--images-hex",
        type=Path,
        default=DEFAULT_TEST_IMAGES_HEX,
        help="Path to 32-bit hex test images",
    )
    parser.add_argument(
        "--expected-hex",
        type=Path,
        default=DEFAULT_TEST_EXPECTED_HEX,
        help="Path to 32-bit hex golden expected file",
    )
    parser.add_argument(
        "--mnist-idx",
        nargs=2,
        metavar=("IMAGES_IDX", "LABELS_IDX"),
        help="Stream MNIST IDX3 images + IDX1 labels (raw or .gz) and measure accuracy",
    )
    parser.add_argument("--offset", type=int, default=0, help="Start index in MNIST dataset")
    parser.add_argument("--count", type=int, default=None, help="Number of MNIST images to run")
    parser.add_argument("--confusion", action="store_true", help="Print 10x10 confusion matrix")
    parser.add_argument("--self-test", action="store_true", help="Run offline codec/emulator self-tests")
    parser.add_argument("--csv", type=Path, help="Write per-image hardware cycles and host round-trip times to CSV")

    args = parser.parse_args(argv)

    if args.self_test:
        return run_self_test()

    if args.fclk_mhz <= 0:
        parser.error("--fclk-mhz must be positive")

    if not (args.ping or args.reset_cnn or args.load_weights or args.test_hex or args.mnist_idx):
        parser.error("Specify --self-test or at least one action (--ping, --load-weights, --test-hex, --mnist-idx, --reset-cnn).")

    if args.port and (args.tcp or args.jtag):
        parser.error("Specify either --port OR --tcp/--jtag, not both.")

    tcp_endpoint: Optional[str] = args.tcp or ("127.0.0.1:5555" if args.jtag else None)
    if tcp_endpoint:
        if ":" not in tcp_endpoint:
            parser.error("--tcp must be in HOST:PORT format (e.g. 127.0.0.1:5555).")
        tcp_host, tcp_port_str = tcp_endpoint.rsplit(":", 1)
        tcp_port = int(tcp_port_str)
        timeout = 3.0 if args.timeout is None else args.timeout
        transport: ByteTransport = TcpTransport(host=tcp_host, port=tcp_port, timeout=timeout)
    elif args.port:
        timeout = 1.0 if args.timeout is None else args.timeout
        transport = SerialTransport(port=args.port, baud=args.baud, timeout=timeout)
    else:
        parser.error("Specify --port COMx, --jtag, or --tcp HOST:PORT (or pass --self-test).")

    client = MnistUartClient(transport=transport, max_retries=args.retries)
    csv_file = None
    csv_writer = None

    def record_result(dataset, index, label, golden, tel, wall_ms):
        if csv_writer is not None:
            csv_writer.writerow([
                dataset, index, label, golden, tel.pred, int(tel.pred == label),
                int(tel.weights_reused), tel.value, args.fclk_mhz,
                tel.value / args.fclk_mhz, wall_ms, client.total_retries,
            ])
            csv_file.flush()

    try:
        if args.csv:
            args.csv.parent.mkdir(parents=True, exist_ok=True)
            csv_file = args.csv.open("w", newline="", encoding="utf-8")
            csv_writer = csv.writer(csv_file)
            csv_writer.writerow([
                "dataset", "image_index", "true_label", "golden_prediction",
                "prediction", "correct", "weights_reused", "hardware_cycles",
                "clock_mhz", "hardware_us", "host_round_trip_ms", "cumulative_retries",
            ])
        if args.ping:
            tel = client.ping()
            print(
                f"[PING] proto=v{tel.version} weights_loaded={int(tel.weights_loaded)} "
                f"loaded_words={tel.value}/{WEIGHT_WORDS}"
            )

        if args.load_weights:
            weights = load_hex_words(args.weights_hex)
            t0 = time.perf_counter()
            tel = client.load_weights(weights, progress=True)
            dt = time.perf_counter() - t0
            kb_s = (WEIGHT_WORDS * 4 / 1024.0) / max(dt, 1e-9)
            print(
                f"[WEIGHTS] Loaded {tel.value} words in {dt:.3f} s ({kb_s:.2f} KB/s, "
                f"retries={client.total_retries})"
            )

        if args.reset_cnn:
            tel = client.reset_cnn()
            print(
                f"[RESET_CNN] OK (weights_loaded={int(tel.weights_loaded)}, "
                f"loaded_words={tel.value}/{WEIGHT_WORDS})"
            )

        if args.test_hex:
            images, g_preds, t_labels = load_golden_hex(args.images_hex, args.expected_hex)
            rtl_matches = 0
            label_matches = 0
            print(f"[TEST-HEX] Streaming {len(images)} golden MNIST vectors...")
            for idx, (im, g_pred, t_lbl) in enumerate(zip(images, g_preds, t_labels)):
                t0 = time.perf_counter()
                tel = client.infer_image(im)
                ms = (time.perf_counter() - t0) * 1000.0
                us_hw = tel.value / args.fclk_mhz
                record_result("golden", idx, t_lbl, g_pred, tel, ms)
                rtl_ok = tel.pred == g_pred
                lbl_ok = tel.pred == t_lbl
                rtl_matches += int(rtl_ok)
                label_matches += int(lbl_ok)
                tag = "PASS" if rtl_ok else "FAIL"
                print(
                    f"  [{tag}] Img {idx}: pred={tel.pred} golden={g_pred} true={t_lbl} "
                    f"reused={int(tel.weights_reused)} hw={tel.value} cyc ({us_hw:.1f} us) "
                    f"wall={ms:.1f} ms"
                )
            print(
                f"[TEST-HEX SUMMARY] RTL exact match: {rtl_matches}/{len(images)}, "
                f"True label accuracy: {label_matches}/{len(images)}, retries={client.total_retries}"
            )
            if rtl_matches != len(images):
                return 1

        if args.mnist_idx:
            img_path = Path(args.mnist_idx[0])
            lbl_path = Path(args.mnist_idx[1])
            images, labels = load_mnist_idx(img_path, lbl_path, offset=args.offset, count=args.count)
            total = len(images)
            correct = 0
            total_hw_cycles = 0
            cm = [[0 for _ in range(10)] for _ in range(10)]

            print(f"[MNIST] Streaming {total} images from index {args.offset}...")
            t_start = time.perf_counter()
            for idx, (im, lbl) in enumerate(zip(images, labels), start=1):
                t0 = time.perf_counter()
                tel = client.infer_image(im)
                wall_ms = (time.perf_counter() - t0) * 1000.0
                record_result("mnist", args.offset + idx - 1, lbl, "", tel, wall_ms)
                if tel.pred == lbl:
                    correct += 1
                if 0 <= lbl < 10 and 0 <= tel.pred < 10:
                    cm[lbl][tel.pred] += 1
                total_hw_cycles += tel.value

                if (idx % 100 == 0) or (idx == total):
                    acc = (100.0 * correct) / idx
                    rate = idx / max(time.perf_counter() - t_start, 1e-9)
                    print(
                        f"\r  Progress: {idx}/{total} | Acc={acc:.2f}% | "
                        f"Rate={rate:.2f} img/s | Retries={client.total_retries}",
                        end="",
                        flush=True,
                    )
            print()

            elapsed = time.perf_counter() - t_start
            avg_cyc = total_hw_cycles / max(total, 1)
            print(
                f"[MNIST RESULT] Accuracy: {correct}/{total} ({100.0 * correct / max(total, 1):.2f}%), "
                f"Elapsed={elapsed:.2f} s ({total / max(elapsed, 1e-9):.2f} img/s), "
                f"Avg CNN={avg_cyc:.1f} cyc ({avg_cyc / args.fclk_mhz:.1f} us), "
                f"Total retries={client.total_retries}"
            )
            if args.confusion:
                print_confusion_matrix(cm)

        return 0
    finally:
        if csv_file is not None:
            csv_file.close()
        transport.close()


if __name__ == "__main__":
    raise SystemExit(main())
