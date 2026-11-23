#!/usr/bin/env python3
"""Convert Verilog $readmemh .hex files (with @address directives) to Intel Quartus .mif files."""

import argparse
import re
from pathlib import Path
from typing import List, Optional, Tuple


_COMMENT_BLOCK_RE = re.compile(r"/\*.*?\*/", re.DOTALL)
_COMMENT_LINE_RE = re.compile(r"//.*?$", re.MULTILINE)


def parse_readmemh(hex_path: Path, depth: int, width: int) -> Tuple[List[int], int, int]:
    """Parse a $readmemh hex file into a fixed-depth list of integer words."""
    text = hex_path.read_text(encoding="utf-8")
    text = _COMMENT_BLOCK_RE.sub(" ", text)
    text = _COMMENT_LINE_RE.sub(" ", text)

    max_val = (1 << width) - 1
    words = [0] * depth
    addr = 0
    loaded_count = 0

    for tok in text.split():
        if tok.startswith("@"):
            addr = int(tok[1:], 16)
            if not (0 <= addr <= depth):
                raise ValueError(f"{hex_path}: @address 0x{addr:X} out of range [0, 0x{depth - 1:X}]")
            continue

        clean = tok.replace("_", "")
        val = int(clean, 16)
        if not (0 <= addr < depth):
            raise ValueError(f"{hex_path}: word write at 0x{addr:X} exceeds depth {depth}")
        if not (0 <= val <= max_val):
            raise ValueError(f"{hex_path}: word 0x{val:X} at 0x{addr:X} exceeds {width}-bit width")

        words[addr] = val
        addr += 1
        loaded_count += 1

    nonzero_count = sum(1 for w in words if w != 0)
    return words, loaded_count, nonzero_count


def write_mif(words: List[int], mif_path: Path, width: int) -> None:
    """Write words as a run-length-compressed Intel Quartus .mif file."""
    depth = len(words)
    addr_digits = max(1, ((depth - 1).bit_length() + 3) // 4)
    data_digits = (width + 3) // 4

    lines = [
        f"WIDTH = {width};",
        f"DEPTH = {depth};",
        "",
        "ADDRESS_RADIX = HEX;",
        "DATA_RADIX = HEX;",
        "",
        "CONTENT",
        "BEGIN",
    ]

    idx = 0
    while idx < depth:
        val = words[idx]
        end = idx
        while end + 1 < depth and words[end + 1] == val:
            end += 1

        if end == idx:
            lines.append(f"    {idx:0{addr_digits}X} : {val:0{data_digits}X};")
        else:
            lines.append(f"    [{idx:0{addr_digits}X}..{end:0{addr_digits}X}] : {val:0{data_digits}X};")
        idx = end + 1

    lines.append("END;")
    lines.append("")
    mif_path.parent.mkdir(parents=True, exist_ok=True)
    mif_path.write_text("\n".join(lines), encoding="utf-8")


def write_flat_hex(words: List[int], hex_path: Path, width: int) -> None:
    """Write a dense zero-padded flat $readmemh file (no @address directives)."""
    data_digits = (width + 3) // 4
    hex_path.parent.mkdir(parents=True, exist_ok=True)
    with hex_path.open("w", encoding="utf-8") as f:
        for val in words:
            f.write(f"{val:0{data_digits}x}\n")


def convert_file(
    in_hex: Path,
    out_mif: Path,
    depth: int,
    width: int,
    flat_hex: Optional[Path] = None,
) -> None:
    words, loaded_count, nonzero_count = parse_readmemh(in_hex, depth, width)
    write_mif(words, out_mif, width)
    if flat_hex is not None:
        write_flat_hex(words, flat_hex, width)
    print(
        f"[OK] {in_hex} -> {out_mif} "
        f"(depth={depth}, width={width}, loaded={loaded_count}, nonzero={nonzero_count})"
    )


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Convert $readmemh .hex files to Intel Quartus .mif files."
    )
    parser.add_argument("input_hex", nargs="?", type=Path, help="Input Verilog $readmemh .hex file")
    parser.add_argument("output_mif", nargs="?", type=Path, help="Output Intel Quartus .mif file")
    parser.add_argument("--depth", type=int, help="Memory depth in words")
    parser.add_argument("--width", type=int, help="Word width in bits")
    parser.add_argument("--flat-hex", type=Path, help="Optional dense flat .hex output (no @ directives)")
    parser.add_argument(
        "--all",
        action="store_true",
        help="Convert project defaults (conv_rom.hex and sw_cnn_test/firmware.hex)",
    )

    args = parser.parse_args()

    if args.all:
        code_dir = Path(__file__).resolve().parent.parent
        defaults = [
            (
                code_dir / "cnn_datapath_code" / "conv_rom.hex",
                code_dir / "cnn_datapath_code" / "conv_rom.mif",
                512,
                64,
            ),
            (
                code_dir / "sw_cnn_test" / "firmware.hex",
                code_dir / "sw_cnn_test" / "firmware.mif",
                16384,
                32,
            ),
        ]
        for in_path, out_path, depth, width in defaults:
            convert_file(in_path, out_path, depth, width)
        return 0

    if not args.input_hex or not args.output_mif or not args.depth or not args.width:
        parser.error("Provide --all OR (input_hex output_mif --depth N --width W).")

    convert_file(args.input_hex, args.output_mif, args.depth, args.width, args.flat_hex)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
