#!/usr/bin/env python3
"""Writes Tests/Fixtures/geometry/perspective-fixtures.json: the expectations of the S16b unit tests
(manual perspective, candidate OP-PERSPECTIVE-1), computed by the independent oracle's perspective
mode (Tests/IndependentVerifier/s16_oracle.py; standard library only; written from the S16 brief
section 7, not from the Swift code). Synthetic, project-made (MIT), no private bytes.

  points     output points through steps 1-4 on the R7 frame and on small frames: the source
             position (null where the output is fill), the coverage and the plan's opacity
  roundTrip  source points and the output point that shows them (uncropped, unturned frames):
             the app's forward map must reproduce them and its inverse map must return within 0.05 px
  keystone   the corrected top-edge / bottom-edge width ratio of the frame for Vertical -100...100
  constrain  the largest centered rectangle of aspect 3:2 inside the warped photo (the oracle's own
             bisection with the corner test, 80 iterations), as half heights in pixels
  resample   small rasters through the geometry node with a perspective: color, coverage, composed

Usage: python3 Tests/Fixtures/geometry/make_perspective_fixtures.py
"""
import json
import math
import os
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.abspath(os.path.join(HERE, "..", "..", "IndependentVerifier")))
import s16_oracle as oracle  # noqa: E402
from make_geometry_fixtures import crop, raster  # noqa: E402


def perspective(**changes):
    return dict(oracle.PERSPECTIVE_DEFAULT, **changes)


def point_cases():
    cases = [
        ("r7-vertical-minus-40", 6960, 4640, crop(), perspective(vertical=-40)),
        ("r7-vertical-plus-100", 6960, 4640, crop(constrain=False), perspective(vertical=100)),
        ("r7-horizontal-35", 6960, 4640, crop(), perspective(horizontal=35)),
        ("r7-everything", 6960, 4640, crop(angle=1.72, left=0.1, top=0.12, right=0.85, bottom=0.9, aspect="free", quarterTurns=1),
         perspective(vertical=-60, horizontal=35, rotate=2.5, aspect=20, scale=120, x=-12.5, y=8)),
        ("r7-rotate-only", 6960, 4640, crop(angle=-3), perspective(rotate=-7.5)),
        ("r7-extreme-fill", 6960, 4640, crop(constrain=False, flipH=True),
         perspective(vertical=100, horizontal=-100, aspect=-100, scale=50, x=100, y=-100)),
        ("small-turn-flip", 24, 16, crop(quarterTurns=3, flipH=True), perspective(vertical=25, scale=90)),
        # ADR-099.3: version 2 (OP-PERSPECTIVE-2, Lightroom's measured Rotate/Aspect/offsets; "version": 2 in the params).
        ("v2-r7-lightroom-rows", 6960, 4640, crop(constrain=False), perspective(rotate=5, aspect=-50, x=10, y=10, version=2)),
        ("v2-r7-everything", 6960, 4640, crop(angle=1.72, left=0.1, top=0.12, right=0.85, bottom=0.9, aspect="free", quarterTurns=1),
         perspective(vertical=-60, horizontal=35, rotate=2.5, aspect=20, scale=120, x=-12.5, y=8, version=2)),
        ("v2-r7-rotate-only", 6960, 4640, crop(angle=-3), perspective(rotate=-7.5, version=2)),
    ]
    out = []
    for name, width, height, crop_value, perspective_value in cases:
        w_o, h_o = oracle.output_size(crop_value, width, height)
        opaque = oracle.is_opaque(crop_value, width, height, perspective_value)
        points = []
        for gx in range(7):
            for gy in range(5):
                qx, qy = w_o * (gx + 0.25) / 7 + 0.5, h_o * (gy + 0.25) / 5 + 0.5
                source = oracle.source_point(crop_value, width, height, qx, qy, perspective_value)
                distance = oracle.coverage_distance(crop_value, width, height, qx, qy, perspective_value)
                points.append({"output": [qx, qy], "source": list(source) if source else None,
                               "coverage": 1.0 if opaque else min(max(0.5 + distance, 0.0), 1.0)})
        out.append({"name": name, "sourceWidth": width, "sourceHeight": height, "crop": crop_value, "perspective": perspective_value,
                    "outputSize": [w_o, h_o], "opaque": opaque, "points": points})
    return out


def round_trip():
    out = []
    width, height = 6960, 4640
    for value in (perspective(vertical=-40), perspective(horizontal=60, aspect=-30), perspective(vertical=30, horizontal=-20, scale=130, x=10, y=-5),
                  perspective(horizontal=60, aspect=-30, x=10, y=-5, version=2)):
        pairs = []
        for gx in range(5):
            for gy in range(4):
                px, py = width * (gx + 0.5) / 5, height * (gy + 0.5) / 4
                shown = oracle.corrected_point(value, width, height, px, py)
                if shown is not None:
                    pairs.append({"source": [px, py], "output": list(shown)})
        out.append({"sourceWidth": width, "sourceHeight": height, "perspective": value, "pairs": pairs})
    return out


def keystone():
    width, height = 6960, 4640
    rows = []
    for vertical in range(-100, 101, 25):
        top = [oracle.corrected_point({"vertical": vertical}, width, height, x, 0) for x in (0, width)]
        bottom = [oracle.corrected_point({"vertical": vertical}, width, height, x, height) for x in (0, width)]
        rows.append({"vertical": vertical, "ratio": (top[1][0] - top[0][0]) / (bottom[1][0] - bottom[0][0])})
    return rows


def largest_centered(value, width, height, aspect):
    """The oracle's own constrain: bisection on the half height k of a centered rectangle of pixel aspect
    `aspect`, valid when its four corners (T, through steps 3-4) are inside the source and in front."""
    cx, cy = width / 2, height / 2

    def valid(k):
        if aspect * k > cx or k > cy:
            return False
        for sx in (-1, 1):
            for sy in (-1, 1):
                # An uncropped, unturned output frame is T itself: output pixel = T pixel.
                point = oracle.source_point(crop(constrain=False), width, height, cx + sx * aspect * k, cy + sy * k, value)
                if point is None or not (-1e-7 <= point[0] <= width + 1e-7 and -1e-7 <= point[1] <= height + 1e-7):
                    return False
        return True

    low, high = 0.0, min(cx / aspect, cy)
    for _ in range(80):
        middle = (low + high) / 2
        if valid(middle):
            low = middle
        else:
            high = middle
    return low


def constrain():
    width, height = 6960, 4640
    out = []
    for value in (perspective(vertical=-40), perspective(horizontal=55), perspective(vertical=20, horizontal=-30, aspect=15),
                  perspective(scale=80), perspective(rotate=5, vertical=-10), perspective(rotate=5, vertical=-10, aspect=-40, x=3, version=2)):
        out.append({"sourceWidth": width, "sourceHeight": height, "perspective": value, "aspect": 1.5,
                    "halfHeight": largest_centered(value, width, height, 1.5)})
    return out


def resample():
    cases = [
        ("vertical-minus-60-fill", 12, 9, crop(constrain=False), perspective(vertical=-60)),
        ("horizontal-45-crop", 16, 12, crop(left=0.2, top=0.2, right=0.8, bottom=0.8, aspect="free"), perspective(horizontal=45)),
        ("scale-75-offset", 12, 9, crop(constrain=False, quarterTurns=1), perspective(scale=75, x=20, y=-10)),
        ("everything", 16, 12, crop(angle=1.72, constrain=False, flipH=True), perspective(vertical=30, horizontal=-25, rotate=1.5, aspect=-20)),
        ("rotate-only", 12, 9, crop(constrain=False), perspective(rotate=10)),
        ("extreme-behind", 12, 9, crop(constrain=False), perspective(vertical=100, horizontal=100, scale=50, x=-100, y=100)),
        ("v2-everything", 16, 12, crop(angle=1.72, constrain=False, flipH=True),
         perspective(vertical=30, horizontal=-25, rotate=1.5, aspect=-20, x=12, y=7, version=2)),
    ]
    out = []
    for name, width, height, crop_value, perspective_value in cases:
        pixels = raster(width, height)
        w_o, h_o, color, alpha = oracle.resample(pixels, width, height, 3, crop_value, perspective_value)
        out.append({"name": name, "crop": crop_value, "perspective": perspective_value, "sourceWidth": width, "sourceHeight": height,
                    "source": pixels, "width": w_o, "height": h_o, "opaque": oracle.is_opaque(crop_value, width, height, perspective_value),
                    "color": color, "alpha": alpha, "composed": oracle.compose(color, alpha, 3)})
    return out


def main():
    fixtures = {"tool": "Tests/Fixtures/geometry/make_perspective_fixtures.py", "oracle": "Tests/IndependentVerifier/s16_oracle.py (perspective mode)",
                "model": {"maximumTiltDegrees": oracle.MAX_TILT_DEGREES, "verticalSign": oracle.VERTICAL_SIGN,
                          "horizontalSign": oracle.HORIZONTAL_SIGN, "behindW": oracle.BEHIND_W, "focal": "half-diagonal"},
                "points": point_cases(), "roundTrip": round_trip(), "keystone": keystone(), "constrain": constrain(), "resample": resample()}
    path = os.path.join(HERE, "perspective-fixtures.json")
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(fixtures, handle, indent=1, sort_keys=True, allow_nan=False)
        handle.write("\n")
    fills = sum(1 for case in fixtures["points"] for point in case["points"] if point["source"] is None)
    print(f"wrote {len(fixtures['points'])} point cases ({fills} fill points), {len(fixtures['roundTrip'])} round-trip sets, "
          f"{len(fixtures['constrain'])} constrain cases, {len(fixtures['resample'])} resample cases to {os.path.relpath(path)}")


if __name__ == "__main__":
    main()
