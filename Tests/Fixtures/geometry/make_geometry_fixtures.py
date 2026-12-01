#!/usr/bin/env python3
"""Writes Tests/Fixtures/geometry/geometry-fixtures.json: the expectations of the S16 unit tests
(G-2...G-9, O-1, O-2), computed by the independent oracle Tests/IndependentVerifier/s16_oracle.py
(standard library only; written from the S16 brief, not from the Swift code). Synthetic,
project-made (MIT), no private bytes.

  analytic      F-ROT, the straighten fixtures, the inscribed rectangles, export sizes (G-2)
  weights       Catmull-Rom weights at a grid of fractions (G-3)
  dihedral      the eight elements on an asymmetric 5 x 3 grid (G-4)
  compositions  8 EXIF orientations x 8 user elements on a 5 x 3 stored grid (O-1, O-2)
  resample      small rasters through the geometry node: color, coverage and the composed result (G-5 CPU side, G-7)

Usage: python3 Tests/Fixtures/geometry/make_geometry_fixtures.py
"""
import json
import os
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.abspath(os.path.join(HERE, "..", "..", "IndependentVerifier")))
import s16_oracle as oracle  # noqa: E402


def crop(**changes):
    return dict(oracle.default_crop(), **changes)


def raster(width, height, channels=3):
    """A deterministic, asymmetric raster in extended range (values below 0 and above 1 occur)."""
    values = []
    for y in range(height):
        for x in range(width):
            for c in range(channels):
                values.append(round(((x * 37 + y * 101 + c * 53) % 211) / 150 - 0.2 + 0.013 * x * (c + 1) - 0.007 * y, 6))
    return values


def main():
    analytic = {
        "frot": {"crop": crop(angle=10, constrain=False), "width": 1000, "height": 500, "output": [999.5, 249.5],
                 "source": list(oracle.source_point(crop(angle=10, constrain=False), 1000, 500, 999.5, 249.5))},
        "straighten": [
            {"line": [0, 0, 1000, 30], "degrees": oracle.straighten_angle(0, 0, 1000, 30), "hundredths": 172},
            {"line": [0, 0, 20, 1000], "degrees": oracle.straighten_angle(0, 0, 20, 1000), "hundredths": -115},
            {"line": [0, 0, 1000, -30], "degrees": oracle.straighten_angle(0, 0, 1000, -30), "hundredths": -172},
            {"line": [1000, 30, 0, 0], "degrees": oracle.straighten_angle(1000, 30, 0, 0), "hundredths": 172},
            {"line": [0, 0, 500, 500], "degrees": oracle.straighten_angle(0, 0, 500, 500), "hundredths": 4500},
            {"line": [0, 0, 400, 500], "degrees": oracle.straighten_angle(0, 0, 400, 500), "hundredths": -3866},
        ],
        "inscribed": [],
        "sizes": [],
    }
    for aspect, angle in ((1.5, 1.72), (1.5, 10), (1.5, 45), (1.0, 45), (1.5, -13), (0.8, 0.5)):
        w, h = oracle.largest_centered(aspect, 6960, 4640, angle)
        analytic["inscribed"].append({"aspect": aspect, "angle": angle, "sourceWidth": 6960, "sourceHeight": 4640, "width": w, "height": h,
                                      "left": (6960 - w) / 2 / 6960, "top": (4640 - h) / 2 / 4640})
    for value, width, height in (
            (crop(aspect={"h": 5, "w": 4}, left=0.233333, right=0.766667), 6960, 4640),
            (crop(angle=1.72, aspect={"h": 4, "w": 5}, left=0.021335, top=0.021335, right=0.978665, bottom=0.978665, quarterTurns=1), 6960, 4640),
            (crop(left=0.1, top=0.2, right=0.6, bottom=0.9, aspect="free"), 1001, 667),
            (crop(left=0.25, right=0.75, aspect="free", quarterTurns=3, flipH=True), 5, 3),
            (crop(aspect="original", left=0.05, top=0.05, right=0.95, bottom=0.95), 6960, 4640),
            (crop(aspect={"h": 1, "w": 1}, left=0.1, top=0.0, right=0.6, bottom=0.749999), 6000, 4000),
            (crop(left=0.999999, top=0.999999), 10, 10)):
        analytic["sizes"].append({"crop": value, "sourceWidth": width, "sourceHeight": height,
                                  "cropSize": list(oracle.crop_size(value, width, height)),
                                  "outputSize": list(oracle.output_size(value, width, height))})

    weights = [{"f": index / 16, "weights": [oracle.catmull_rom(index / 16 + 1), oracle.catmull_rom(index / 16),
                                               oracle.catmull_rom(index / 16 - 1), oracle.catmull_rom(index / 16 - 2)]}
               for index in range(16)]

    grid = [[y * 5 + x for x in range(5)] for y in range(3)]
    dihedral = []
    for flip in (False, True):
        for turns in range(4):
            shown = oracle.apply_dihedral(grid, turns, flip)
            dihedral.append({"quarterTurns": turns, "flipH": flip, "width": len(shown[0]), "height": len(shown),
                             "cells": [cell for row in shown for cell in row]})
    compositions = []
    for orientation in range(1, 9):
        displayed = oracle.apply_exif(grid, orientation)
        for flip in (False, True):
            for turns in range(4):
                shown = oracle.apply_dihedral(displayed, turns, flip)
                compositions.append({"exif": orientation, "quarterTurns": turns, "flipH": flip, "width": len(shown[0]),
                                     "height": len(shown), "cells": [cell for row in shown for cell in row]})

    cases = [
        ("flip-only", 6, 4, crop(flipH=True)),
        ("turn-1", 6, 4, crop(quarterTurns=1)),
        ("turn-3-flip", 6, 4, crop(quarterTurns=3, flipH=True)),
        ("integer-crop", 12, 9, crop(left=0.25, top=0.333333, right=0.75, bottom=0.666667, aspect="free")),
        ("half-pixel-crop", 12, 9, crop(left=0.041667, top=0.0, right=0.958333, bottom=1.0, aspect="free")),
        ("rotate-0.5-fill", 12, 9, crop(angle=0.5, constrain=False)),
        ("rotate-1.72-fill", 12, 9, crop(angle=1.72, constrain=False)),
        ("rotate-minus-13-fill", 12, 9, crop(angle=-13, constrain=False, quarterTurns=2)),
        ("rotate-45-fill", 12, 9, crop(angle=45, constrain=False, flipH=True)),
        ("rotate-10-inside", 24, 16, crop(angle=10, left=0.25, top=0.25, right=0.75, bottom=0.75, aspect="free")),
        ("rotate-1.72-crop-turn", 24, 16, crop(angle=1.72, left=0.1, top=0.15, right=0.8, bottom=0.9, aspect="free", quarterTurns=1)),
    ]
    resample = []
    for name, width, height, value in cases:
        pixels = raster(width, height)
        w_o, h_o, color, alpha = oracle.resample(pixels, width, height, 3, value)
        resample.append({"name": name, "crop": value, "sourceWidth": width, "sourceHeight": height, "source": pixels,
                         "width": w_o, "height": h_o, "opaque": oracle.is_opaque(value, width, height), "color": color, "alpha": alpha,
                         "composed": oracle.compose(color, alpha, 3)})

    fixtures = {"tool": "Tests/Fixtures/geometry/make_geometry_fixtures.py", "oracle": "Tests/IndependentVerifier/s16_oracle.py",
                "analytic": analytic, "weights": weights, "dihedral": dihedral, "compositions": compositions, "resample": resample}
    path = os.path.join(HERE, "geometry-fixtures.json")
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(fixtures, handle, indent=1, sort_keys=True)
        handle.write("\n")
    print(f"wrote {len(analytic['inscribed'])} inscribed, {len(analytic['sizes'])} sizes, {len(dihedral)} elements, "
          f"{len(compositions)} compositions, {len(resample)} resample cases to {os.path.relpath(path)}")


if __name__ == "__main__":
    main()
