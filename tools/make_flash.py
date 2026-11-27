#!/usr/bin/env python3
"""Build the SPI flash image of the Tang Nano 9K C64.

Layout (flash byte addresses; the boot loader copies 0x000000-0x004FFF to
the PSRAM at 0x010000, see src/board/flash_loader.vhd and c64_mem.vhd):

    0x000000  BASIC    8 KB  (e.g. basic-901226-01.bin)
    0x002000  KERNAL   8 KB  (e.g. kernal-901227-03.bin)
    0x004000  CHARGEN  4 KB  (e.g. chargen-901225-01.bin)

The ROMs are not part of the repository: use your own (VICE ships them in
its C64 data directory).

    python tools/make_flash.py --basic B --kernal K --chargen C -o build/flash/c64_flash.bin

Program the result with Gowin Programmer, External Flash Mode,
"exFlash C Bin Erase, Program", address 0x000000.
"""
import argparse
import os
import sys

SLOTS = [  # name, offset, size
    ("basic", 0x0000, 0x2000),
    ("kernal", 0x2000, 0x2000),
    ("chargen", 0x4000, 0x1000),
]


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--basic", required=True)
    ap.add_argument("--kernal", required=True)
    ap.add_argument("--chargen", required=True)
    ap.add_argument("-o", "--output", required=True)
    args = ap.parse_args()

    img = bytearray(b"\xff" * 0x5000)
    for name, off, size in SLOTS:
        path = getattr(args, name)
        data = open(path, "rb").read()
        if len(data) != size:
            sys.exit(f"{name}: {path} has {len(data)} bytes, expected {size}")
        img[off:off + size] = data

    k = img[0x2000:0x4000]
    reset = k[0x1FFC] | (k[0x1FFD] << 8)
    if reset != 0xFCE2:
        print(f"warning: KERNAL reset vector is ${reset:04X} (stock C64: $FCE2)")

    os.makedirs(os.path.dirname(os.path.abspath(args.output)), exist_ok=True)
    with open(args.output, "wb") as f:
        f.write(img)
    print(f"{args.output}: {len(img)} bytes")
    # what the UART debug report shows after the boot copy (FB / CK)
    print(f"UART report should show FB={img[0]:02X} CK={sum(img) & 0xFFFF:04X}")


if __name__ == "__main__":
    main()
