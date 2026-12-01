#!/usr/bin/env python3
"""Writes Tests/Fixtures/resample/s09b-view-resample.json: independent reference vectors for the
refined fit frame's resampler (S09b; OP-RESIZE-1 as the S21 brief section 3.2 defines it).
Standard library only; synthetic, project-made (MIT), no private bytes.

Everything is computed here from the specification, independently of the Swift code:
  - taps: for each (input size, output size) the first source index, the tap count, the main-lobe
    run and the float32 weights of Lanczos-3 with the support scaled for a downscale (the tap set
    and weights of Pillow's precompute_coeffs for LANCZOS; reference study only);
  - images: small deterministic RGBA float32 images and their resized result: horizontal pass,
    then vertical pass, each accumulating in binary64 with the float32 weights, stored as float32,
    then raised to the minimum of the main-lobe taps (anti-ringing variant V1). Alpha is 1.

Usage: python3 Tests/Fixtures/resample/make_view_resample_fixtures.py
"""
import json
import math
import os
import struct

HERE = os.path.dirname(os.path.abspath(__file__))


def f32(value):
    """The binary32 value nearest to `value`, as a Python float."""
    return struct.unpack("<f", struct.pack("<f", value))[0]


def lanczos(x):
    if not -3.0 <= x < 3.0:
        return 0.0
    if x == 0:
        return 1.0
    a = x * math.pi
    b = x / 3.0 * math.pi
    return (math.sin(a) / a) * (math.sin(b) / b)


def axis(n, m):
    scale = n / m
    filter_scale = max(scale, 1.0)
    support = 3.0 * filter_scale
    step = 1.0 / filter_scale
    rows = []
    for index in range(m):
        center = (index + 0.5) * scale
        low = max(int(center - support + 0.5), 0)
        high = min(int(center + support + 0.5), n)
        values, total, main_first, main_count = [], 0.0, -1, 0
        for tap in range(high - low):
            argument = (tap + low - center + 0.5) * step
            weight = lanczos(argument)
            values.append(weight)
            total += weight  # sequential binary64 accumulation, like the C and Swift loops
            if abs(argument) < 1:
                if main_first < 0:
                    main_first = tap
                main_count += 1
        weights = [f32(v / total if total != 0 else v) for v in values]
        rows.append({"first": low, "count": high - low, "mainFirst": max(main_first, 0), "mainCount": main_count, "weights": weights})
    return {"inputSize": n, "outputSize": m, "tapCount": int(math.ceil(support)) * 2 + 1, "samples": rows}


def resample_line(line, plan):
    """One pass on one line of float32 values (as Python floats)."""
    if plan["inputSize"] == plan["outputSize"]:
        return list(line)
    out = []
    for sample in plan["samples"]:
        total = 0.0
        low = math.inf
        for tap in range(sample["count"]):
            value = line[sample["first"] + tap]
            total += value * sample["weights"][tap]
            if sample["mainFirst"] <= tap < sample["mainFirst"] + sample["mainCount"] and value < low:
                low = value
        out.append(max(f32(total), low))
    return out


def resize(pixels, width, height, to_width, to_height):
    """pixels: height × width × 4 floats (top-down). Returns to_height × to_width × 4."""
    horizontal, vertical = axis(width, to_width), axis(height, to_height)
    middle = []  # height rows of to_width × 3
    for y in range(height):
        row = pixels[y * width * 4:(y + 1) * width * 4]
        channels = [resample_line(row[c::4], horizontal) for c in range(3)]
        middle.append(channels)
    out = [0.0] * (to_width * to_height * 4)
    for x in range(to_width):
        for c in range(3):
            column = [middle[y][c][x] for y in range(height)]
            result = resample_line(column, vertical)
            for y in range(to_height):
                out[(y * to_width + x) * 4 + c] = result[y]
    for pixel in range(to_width * to_height):
        out[pixel * 4 + 3] = 1.0
    return out


def image(width, height, seed, kind):
    """A deterministic test image, RGBA float32 values in extended range (headroom and negatives)."""
    state = seed
    pixels = []
    for y in range(height):
        for x in range(width):
            values = []
            for c in range(3):
                state = (state * 6364136223846793005 + 1442695040888963407) % (1 << 64)
                noise = (state >> 40) / float(1 << 24)
                if kind == "noise":
                    value = noise * 1.6 - 0.1
                elif kind == "step":
                    value = (0.02 if x < width // 2 else 4.0) + 0.001 * c
                else:  # an asymmetric ramp: differs along x and along y, so a flip is visible
                    value = 0.05 + 0.9 * x / max(1, width - 1) + 0.37 * y / max(1, height - 1) * (c + 1) / 3
                values.append(f32(value))
            pixels.extend(values + [1.0])
    return pixels


def main():
    taps = [axis(n, m) for n, m in [(64, 23), (48, 48), (31, 30), (16, 64), (7, 3), (100, 1), (1, 1), (513, 128)]]
    images = []
    for name, width, height, to_width, to_height, kind, seed in [
        ("noise-37x29-to-11x9", 37, 29, 11, 9, "noise", 1),
        ("ramp-64x48-to-20x15", 64, 48, 20, 15, "ramp", 2),
        ("step-48x16-to-18x6", 48, 16, 18, 6, "step", 3),
        ("width-only-40x12-to-13x12", 40, 12, 13, 12, "noise", 4),
        ("height-only-12x40-to-12x13", 12, 40, 12, 13, "noise", 5),
        ("identity-9x7", 9, 7, 9, 7, "noise", 6),
        ("upscale-8x6-to-20x15", 8, 6, 20, 15, "ramp", 7),
    ]:
        source = image(width, height, seed, kind)
        images.append({"name": name, "width": width, "height": height, "toWidth": to_width, "toHeight": to_height,
                       "source": source, "expected": resize(source, width, height, to_width, to_height)})
    path = os.path.join(HERE, "s09b-view-resample.json")
    with open(path, "w", encoding="utf-8") as handle:
        json.dump({"operator": "OP-RESIZE-1", "antiRinging": "V1", "taps": taps, "images": images}, handle, sort_keys=True)
        handle.write("\n")
    print(f"wrote {len(taps)} tap tables and {len(images)} images to {os.path.relpath(path)}")


if __name__ == "__main__":
    main()
