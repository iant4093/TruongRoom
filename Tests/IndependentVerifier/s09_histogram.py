#!/usr/bin/env python3
"""Independent histogram binning for S09 (HIST; S08/S09 operator sheet section 4). Standard library only.

  s09_histogram.py bin <pixels.f32> <width> <height>
      Reads width*height RGBA Float32 little-endian samples (linear sRGB, extended range) and prints
      one JSON object: 256 bins per channel, clip counts and the sample count.
  s09_histogram.py check-ledger <frames.jsonl>
      Checks every `histogram` record of an app frame ledger for internal consistency and prints
      {"result": "PASS"|"FAIL", "histograms": n, "problems": [...]}.

Written from the sheet, not from the Swift code:
  e = sRGB_OETF(clamp(v, 0, 1)); bin = min(255, floor(256 * e)); 256 bins for R, G and B;
  highlight clip: v >= 1; shadow clip: v <= 0 (on the unclamped value), per channel and per pixel
  (any channel); a non-finite value is counted, binned as 0 and never counted as clipped.
The OETF is IEC 61966-2-1: 12.92 v for v <= 0.0031308, else 1.055 v^(1/2.4) - 0.055.
"""
import json
import math
import struct
import sys


def encode(v):
    return 12.92 * v if v <= 0.0031308 else 1.055 * math.pow(v, 1 / 2.4) - 0.055


def bin_of(v):
    clamped = min(max(v, 0.0), 1.0)
    return min(255, int(math.floor(256 * encode(clamped))))


def histogram(samples, width, height):
    bins = [[0] * 256 for _ in range(3)]
    high, low = [0, 0, 0], [0, 0, 0]
    high_pixels = low_pixels = non_finite = 0
    for pixel in range(width * height):
        any_high = any_low = False
        for channel in range(3):
            v = samples[pixel * 4 + channel]
            if not math.isfinite(v):
                non_finite += 1
                bins[channel][0] += 1
                continue
            bins[channel][bin_of(v)] += 1
            if v >= 1:
                high[channel] += 1
                any_high = True
            if v <= 0:
                low[channel] += 1
                any_low = True
        high_pixels += any_high
        low_pixels += any_low
    return {"red": bins[0], "green": bins[1], "blue": bins[2], "samples": width * height, "highlightClipped": high,
            "shadowClipped": low, "highlightPixels": high_pixels, "shadowPixels": low_pixels, "nonFinite": non_finite}


def check_record(record):
    """Internal consistency of one ledger `histogram` record (the readback itself is not in the ledger)."""
    problems = []
    samples = record.get("samples", -1)
    for name in ("red", "green", "blue"):
        bins = record.get(name)
        if not isinstance(bins, list) or len(bins) != 256 or any(type(c) is not int or c < 0 for c in bins):
            problems.append(f"{name}: not 256 non-negative integer bins")
        elif sum(bins) != samples:
            problems.append(f"{name}: bins sum to {sum(bins)}, samples {samples}")
    if record.get("width", 0) * record.get("height", 0) != samples or max(record.get("width", 0), record.get("height", 0)) > 512:
        problems.append("size: samples differ from width × height, or the long edge exceeds 512")
    high, low = record.get("highlightClipped", []), record.get("shadowClipped", [])
    if len(high) != 3 or len(low) != 3:
        problems.append("clip counts are not per channel")
    else:
        for index, name in enumerate(("red", "green", "blue")):
            bins = record.get(name) or [0] * 256
            # A clipped value lands in the end bin: v >= 1 in bin 255, v <= 0 in bin 0.
            if len(bins) == 256 and (high[index] > bins[255] or low[index] > bins[0]):
                problems.append(f"{name}: more clipped samples than the end bin holds")
        if not max(high) <= record.get("highlightPixels", -1) <= sum(high):
            problems.append("highlightPixels is outside [max per channel, sum per channel]")
        if not max(low) <= record.get("shadowPixels", -1) <= sum(low):
            problems.append("shadowPixels is outside [max per channel, sum per channel]")
    if record.get("nonFinite", 0) != 0:
        problems.append(f"{record.get('nonFinite')} non-finite samples")
    return problems


def main(argv):
    if len(argv) == 5 and argv[1] == "bin":
        width, height = int(argv[3]), int(argv[4])
        with open(argv[2], "rb") as handle:
            data = handle.read()
        if len(data) < width * height * 16:
            print("pixel file is shorter than width*height*16 bytes", file=sys.stderr)
            return 2
        samples = struct.unpack(f"<{width * height * 4}f", data[:width * height * 16])
        print(json.dumps(histogram(samples, width, height), sort_keys=True))
        return 0
    if len(argv) == 3 and argv[1] == "check-ledger":
        problems, count = [], 0
        with open(argv[2], encoding="utf-8") as handle:
            for number, line in enumerate(handle, 1):
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if record.get("kind") != "histogram":
                    continue
                count += 1
                for problem in check_record(record):
                    problems.append({"line": number, "request": record.get("request"), "problem": problem})
        print(json.dumps({"result": "PASS" if count and not problems else "FAIL", "histograms": count, "problems": problems[:20]}))
        return 0 if count and not problems else 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    sys.exit(main(sys.argv))
