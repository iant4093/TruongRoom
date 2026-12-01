#!/usr/bin/env python3
"""Independent oracle for the SDR clipping diagnostic (document 28 DIAG-03; S04 brief 5.3).

  make_clip_fixtures.py write [--out FILE]   writes clip-fixtures.json (default: next to this file)
  make_clip_fixtures.py check [--out FILE]   verifies the committed file is what this script writes

The app's kernel (Packages/PhotoCore/Sources/PhotoImaging/Shaders/TRKernels.ci.metal) takes a
3x3 matrix and returns per-channel flags. This oracle is written separately:

- the linear BT.2020 -> linear BT.709/sRGB matrix is derived here from the published
  chromaticities (ITU-R BT.2020 and BT.709 primaries, D65 white), exactly, with fractions;
- the sRGB transfer (IEC 61966-2-1, extended: sign-symmetric) is applied, and the flags are
  taken on the transferred values: high = v >= 1, low = v <= 0 (document 28: after the sRGB
  output transform, before clamping). Because the transfer is monotonic with f(0)=0 and
  f(1)=1, the kernel may threshold the linear values; this oracle does not rely on that;
- display colors: highlight mode shows the flag vector (unclipped black, all white, R/G/B,
  RG yellow, RB magenta, GB cyan); shadow mode shows white when none, black when all,
  otherwise the flag vector.

Two case families:
- identity cases: the kernel runs with the identity matrix, so boundary values immediately
  below, at and above 1 and 0 are tested exactly, in float32 and in half precision (values
  are rounded here to the storage precision first), plus all eight flag combinations in both
  modes, negative and headroom values. Denormals are avoided (GPUs may flush them).
- matrix cases: BT.2020 working values whose sRGB values are at least 1e-3 away from every
  threshold, so float32 rounding in the kernel's matrix cannot change a flag.
"""

import argparse
import json
import os
import struct
import sys
from decimal import Decimal, localcontext
from fractions import Fraction as F

HERE = os.path.dirname(os.path.abspath(__file__))


def inverse(m):
    a, b, c = m[0]
    d, e, f = m[1]
    g, h, i = m[2]
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return [
        [(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
        [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
        [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det],
    ]


def multiply(a, b):
    return [[sum(a[r][k] * b[k][c] for k in range(3)) for c in range(3)] for r in range(3)]


def rgb_to_xyz(primaries, white):
    xyz = [[F(x) / F(y) for (x, y) in primaries], [F(1)] * 3, [(1 - F(x) - F(y)) / F(y) for (x, y) in primaries]]
    wx, wy = F(white[0]), F(white[1])
    w = [wx / wy, F(1), (1 - wx - wy) / wy]
    inv = inverse(xyz)
    s = [sum(inv[r][k] * w[k] for k in range(3)) for r in range(3)]
    return [[xyz[r][c] * s[c] for c in range(3)] for r in range(3)]


D65 = ("0.3127", "0.3290")
BT2020 = [("0.708", "0.292"), ("0.170", "0.797"), ("0.131", "0.046")]
BT709 = [("0.64", "0.33"), ("0.30", "0.60"), ("0.15", "0.06")]
MATRIX = multiply(inverse(rgb_to_xyz(BT709, D65)), rgb_to_xyz(BT2020, D65))


def f32(value):
    return struct.unpack("<f", struct.pack("<f", value))[0]


def f16(value):
    return struct.unpack("<e", struct.pack("<e", value))[0]


def srgb_transfer(v):
    """Extended (sign-symmetric) sRGB encoding, evaluated in 60-digit decimal arithmetic so
    that f(1) is exactly 1 (binary floating point gives 0.9999999999999999)."""
    with localcontext() as context:
        context.prec = 60
        x = Decimal(v)
        sign = -1 if x < 0 else 1
        a = abs(x)
        if a <= Decimal("0.0031308"):
            encoded = Decimal("12.92") * a
        else:
            encoded = Decimal("1.055") * (a.ln() / Decimal("2.4")).exp() - Decimal("0.055")
        return sign * encoded


def display(flags, shadow):
    if not shadow:
        return [1.0 if f else 0.0 for f in flags]
    count = sum(flags)
    if count == 0:
        return [1.0, 1.0, 1.0]
    if count == 3:
        return [0.0, 0.0, 0.0]
    return [1.0 if f else 0.0 for f in flags]


def expected(linear_srgb, shadow):
    encoded = [srgb_transfer(v) for v in linear_srgb]
    flags = [(v <= 0) if shadow else (v >= 1) for v in encoded]
    return display(flags, shadow), flags


def identity_cases():
    cases = []
    one_below_f = struct.unpack("<f", struct.pack("<I", 0x3F7FFFFF))[0]
    one_above_f = struct.unpack("<f", struct.pack("<I", 0x3F800001))[0]
    one_below_h = struct.unpack("<e", struct.pack("<H", 0x3BFF))[0]
    one_above_h = struct.unpack("<e", struct.pack("<H", 0x3C01))[0]
    min_normal_f = struct.unpack("<f", struct.pack("<I", 0x00800000))[0]
    min_normal_h = struct.unpack("<e", struct.pack("<H", 0x0400))[0]
    boundary = {
        "float": [one_below_f, 1.0, one_above_f, -min_normal_f, -0.0, 0.0, min_normal_f],
        "half": [one_below_h, 1.0, one_above_h, -min_normal_h, -0.0, 0.0, min_normal_h],
    }
    for precision, values in boundary.items():
        rounder = f32 if precision == "float" else f16
        for shadow in (False, True):
            for value in values:
                rgb = [rounder(value), rounder(0.5), rounder(0.5)]
                colors, flags = expected(rgb, shadow)
                cases.append({"name": f"boundary {precision} {'shadow' if shadow else 'highlight'} r={value!r}",
                              "precision": precision, "shadow": shadow, "rgb": rgb, "flags": flags, "expected": colors})
    # All eight flag combinations in both modes (high: 1.5 vs 0.5; low: -0.25 vs 0.5).
    for shadow in (False, True):
        for bits in range(8):
            on = [(bits >> k) & 1 == 1 for k in range(3)]
            rgb = [(-0.25 if shadow else 1.5) if flag else 0.5 for flag in on]
            colors, flags = expected(rgb, shadow)
            cases.append({"name": f"combination {'shadow' if shadow else 'highlight'} {bits:03b}",
                          "precision": "float", "shadow": shadow, "rgb": rgb, "flags": flags, "expected": colors})
    # Negative and headroom values keep their meaning (no clamp before the test).
    for rgb in ([-3.0, 0.2, 40.0], [2047.0, -0.001, 0.999], [-0.5, -0.5, -0.5], [8.0, 8.0, 8.0]):
        for shadow in (False, True):
            colors, flags = expected(rgb, shadow)
            cases.append({"name": f"extended {'shadow' if shadow else 'highlight'} {rgb}", "precision": "float",
                          "shadow": shadow, "rgb": rgb, "flags": flags, "expected": colors})
    return cases


def matrix_cases():
    matrix = [[float(v) for v in row] for row in MATRIX]
    candidates = [
        [0.18, 0.18, 0.18], [0.9, 0.9, 0.9], [1.2, 1.2, 1.2], [1.0, 0.1, 0.1], [0.1, 1.0, 0.1],
        [0.1, 0.1, 1.0], [0.95, 0.95, 0.2], [0.02, 0.5, 0.5], [0.6, 0.05, 0.6], [0.3, 0.3, 0.02],
        [2.0, 0.5, 0.3], [0.001, 0.001, 0.001], [-0.1, 0.4, 0.4], [0.8, 0.7, 1.3],
    ]
    cases = []
    for rgb in candidates:
        linear = [sum(matrix[r][c] * rgb[c] for c in range(3)) for r in range(3)]
        encoded = [srgb_transfer(v) for v in linear]
        margin = min(min(abs(v - 1), abs(v)) for v in encoded)
        if margin < 1e-3:
            continue
        for shadow in (False, True):
            colors, flags = expected(linear, shadow)
            cases.append({"name": f"rec2020 {'shadow' if shadow else 'highlight'} {rgb}", "precision": "float",
                          "shadow": shadow, "rgb": rgb, "linearSRGB": linear, "flags": flags, "expected": colors})
    return cases


def build():
    document = {
        "schemaVersion": 1,
        "tool": "Tests/Fixtures/diagnostics/make_clip_fixtures.py",
        "matrixRec2020ToLinearSRGB": [[float(v) for v in row] for row in MATRIX],
        "identityCases": identity_cases(),
        "matrixCases": matrix_cases(),
    }
    return (json.dumps(document, indent=1, sort_keys=True) + "\n").encode("utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["write", "check"])
    parser.add_argument("--out", default=os.path.join(HERE, "clip-fixtures.json"))
    args = parser.parse_args()
    data = build()
    if args.command == "write":
        with open(args.out, "wb") as handle:
            handle.write(data)
        print(json.dumps({"written": os.path.basename(args.out), "bytes": len(data)}))
        return 0
    try:
        with open(args.out, "rb") as handle:
            same = handle.read() == data
    except OSError:
        same = False
    print(json.dumps({"result": "PASS" if same else "FAIL"}))
    return 0 if same else 1


if __name__ == "__main__":
    sys.exit(main())
