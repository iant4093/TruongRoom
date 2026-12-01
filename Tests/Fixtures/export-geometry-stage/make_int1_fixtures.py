#!/usr/bin/env python3
"""Generates the golden vectors of INT-1 (the export output stage on the graph output after
geometry): Tests/Fixtures/export-geometry-stage/.

Run with numpy and Pillow (the test-only venv TestWork/S21b/experiments/venv; never needed by the
app or by `swift test`), from the repository root:

    <venv>/bin/python Tests/Fixtures/export-geometry-stage/make_int1_fixtures.py [--check]

`--check` regenerates everything in memory and compares it with the committed files (exit 1 on
any difference). Everything is synthetic and made here (deterministic), so the files are committed.

The expectations come from the composed independent reference
Tests/IndependentVerifier/export_geometry_stage_reference.py, which composes the S16 geometry
oracle (s16_oracle.py), the S21b output-stage reference (output_stage_reference.py) and the S21c
watermark reference (watermark_reference.py); none of them reads the Swift code.

  int1-source-128x96.bin   the stand-in for the provider surface: linear Rec. 2020 RGBA float32
                           (alpha 1), colors inside the sRGB gamut so the reference's clip is rare
  int1-<case>.bin          the expected 16-bit sRGB codes of one export of that surface
  manifest.json            per case: the crop and perspective (s16_oracle's params), the export
                           settings (schema-2 resize and sharpening), the watermark (an image mark
                           from Tests/Fixtures/watermark/images, its spec and placement), the
                           frame O, the output size, the operators, the tolerance, SHA-256 of
                           every file and the generator's versions

File layout (little-endian): "TRGI", u32 version 1, u32 width, height, channels, then float32
samples (source); "TRGE", u32 version 1, u32 width, height, then uint16 codes, 3 per pixel (expected).
"""

import argparse
import hashlib
import json
import os
import struct
import sys

import numpy as np
import PIL
from PIL import Image

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "Tests", "IndependentVerifier"))
import export_geometry_stage_reference as composed  # noqa: E402
import s16_oracle  # noqa: E402

WIDTH, HEIGHT = 128, 96
IMAGES = os.path.join(REPO, "Tests", "Fixtures", "watermark", "images")
# Predeclared (the lossless16 tolerance of V162, S21 brief 6.5): the GPU geometry (float32, S16's
# 2^-11 relative bound), the float32 stage and ColorSync's transform against the analytic one.
TOLERANCE = {"maxAbs": 64, "meanAbs": 8.0, "bias": 4.0}


def source():
    """Smooth gradients, a fine checker and a few saturated patches, in linear sRGB [0.02, 0.85],
    converted to linear Rec. 2020."""
    y, x = np.mgrid[0:HEIGHT, 0:WIDTH].astype(np.float64)
    red = 0.03 + 0.7 * x / WIDTH + 0.08 * ((x // 3 + y // 5) % 2)
    green = 0.3 + 0.18 * np.sin(x * 0.37) * np.cos(y * 0.23) + 0.3 * y / HEIGHT
    blue = 0.04 + 0.6 * ((x + 2 * y) % 17) / 17
    srgb = np.clip(np.stack([red, green, blue], axis=2), 0.02, 0.85)
    srgb[60:72, 20:34] = (0.80, 0.05, 0.05)
    srgb[10:18, 90:110] = (0.05, 0.05, 0.75)
    rec2020 = srgb @ composed.srgb_to_rec2020_matrix().T
    rgba = np.concatenate([rec2020, np.ones((HEIGHT, WIDTH, 1))], axis=2)
    return rgba.astype(np.float32)


def resize(mode, a=None, b=None, dont_enlarge=True):
    return {"mode": mode, "a": a, "b": b, "unit": "px", "dontEnlarge": dont_enlarge, "ppi": 240}


def sharpening(medium, amount="standard"):
    return {"medium": medium, "amount": amount}


def image_spec(file, width, height, size, opacity, anchor, rotation=0, inset=20):
    with open(os.path.join(IMAGES, file), "rb") as handle:
        digest = hashlib.sha256(handle.read()).hexdigest()
    return {"kind": "image", "image": {"sha256": digest, "width": width, "height": height, "format": "png"}, "sizePermille": size,
            "opacity": opacity, "anchor": anchor, "insetXPermille": inset, "insetYPermille": inset, "rotation": rotation}


CASES = [
    # Crop + straighten (opaque) + long edge + Screen sharpening + the opaque white mark.
    {"name": "crop-angle-longedge-screen-white",
     "crop": {"left": 0.12, "top": 0.14, "right": 0.88, "bottom": 0.86, "angle": 6.5},
     "settings": {"resize": resize("longEdge", 72), "sharpening": sharpening("screen")},
     "watermark": {"file": "white-100x100-opaque.png", "spec": image_spec("white-100x100-opaque.png", 100, 100, 250, 50, "bottomRight")},
     "tileInvariance": "anchor"},
    # A pure turn and flip of a crop on whole pixels (16..112 x 6..90: every sample lands on a texel
    # centre, so the geometry is bit-exact whatever the tile) + width & height + Matte, High.
    {"name": "turn-flip-widthheight-matte",
     "crop": {"left": 0.125, "top": 0.0625, "right": 0.875, "bottom": 0.9375, "quarterTurns": 1, "flipH": True},
     "settings": {"resize": resize("widthHeight", 40, 60), "sharpening": sharpening("matte", "high")},
     "watermark": None, "tileInvariance": "exact"},
    # A straighten without Constrain (white fill in the corners) + percentage + Glossy, Low + the
    # alpha-ramp logo rotated 90 degrees at the top left.
    {"name": "fill-angle-percent-glossy-logo90",
     "crop": {"angle": -11.0},
     "settings": {"resize": resize("percent", 60), "sharpening": sharpening("glossy", "low")},
     "watermark": {"file": "logo-400x120-alpha-ramp.png",
                   "spec": image_spec("logo-400x120-alpha-ramp.png", 400, 120, 250, 80, "topLeft", rotation=90)},
     "tileInvariance": "anchor"},
    # A perspective (S16b) with a crop + long edge + Screen, High; no mark.
    {"name": "perspective-crop-longedge-screenhigh",
     "crop": {"left": 0.08, "top": 0.1, "right": 0.92, "bottom": 0.9},
     "perspective": {"vertical": -30, "horizontal": 15, "scale": 105},
     "settings": {"resize": resize("longEdge", 64), "sharpening": sharpening("screen", "high")},
     "watermark": None, "tileInvariance": "anchor"},
    # Don't enlarge on a small crop: the frame keeps its size (the size rule is of the cropped
    # frame, not of the 128 x 96 source); sharpening and the mark still run.
    {"name": "small-crop-dontenlarge-screen-white",
     "crop": {"left": 0.3, "top": 0.25, "right": 0.75, "bottom": 0.8, "angle": 2.0},
     "settings": {"resize": resize("longEdge", 100), "sharpening": sharpening("screen")},
     "watermark": {"file": "white-100x100-opaque.png", "spec": image_spec("white-100x100-opaque.png", 100, 100, 200, 70, "center")},
     "tileInvariance": "anchor"},
]


def decode(file):
    image = Image.open(os.path.join(IMAGES, file))
    image.load()
    return np.asarray(image.convert("RGBA" if "A" in image.mode else "RGB"), dtype=np.float64), 255.0


def source_bytes(rgba):
    return struct.pack("<4sIIII", b"TRGI", 1, WIDTH, HEIGHT, 4) + np.ascontiguousarray(rgba, dtype="<f4").tobytes()


def expected_bytes(codes):
    height, width = codes.shape[0], codes.shape[1]
    return struct.pack("<4sIII", b"TRGE", 1, width, height) + np.ascontiguousarray(codes, dtype="<u2").tobytes()


def build():
    rgba = source()
    files = {"int1-source-128x96.bin": source_bytes(rgba)}
    cases = []
    linear2020 = rgba[..., :3].astype(np.float64)
    for case in CASES:
        crop = dict(s16_oracle.default_crop(), **case["crop"])
        perspective = dict(s16_oracle.PERSPECTIVE_DEFAULT, **case["perspective"]) if case.get("perspective") else None
        watermark = None
        if case["watermark"]:
            pixels, maximum = decode(case["watermark"]["file"])
            watermark = {"spec": case["watermark"]["spec"], "rgba": pixels, "alphaMax": maximum}
        codes, _, details = composed.compose(linear2020, crop, case["settings"], perspective, watermark)
        name = f"int1-{case['name']}.bin"
        files[name] = expected_bytes(codes)
        entry = {"name": case["name"], "file": name, "crop": crop, "perspective": perspective, "settings": case["settings"],
                 "watermark": None, "frame": details["frame"], "output": details["output"], "operators": details["operators"],
                 "tileInvariance": case["tileInvariance"], "opaque": s16_oracle.is_opaque(crop, WIDTH, HEIGHT, perspective)}
        if case["watermark"]:
            placement = details["placement"]
            entry["watermark"] = {"file": case["watermark"]["file"], "spec": case["watermark"]["spec"], "rect": placement["rect"],
                                  "markSize": placement["markSize"]}
        cases.append(entry)
    manifest = {
        "generator": "Tests/Fixtures/export-geometry-stage/make_int1_fixtures.py",
        "reference": "Tests/IndependentVerifier/export_geometry_stage_reference.py (s16_oracle + output_stage_reference + watermark_reference)",
        "source": {"file": "int1-source-128x96.bin", "width": WIDTH, "height": HEIGHT, "space": "linear Rec. 2020, RGBA float32"},
        "output": {"format": "16-bit sRGB codes (BT.709 primaries from the published chromaticities, sRGB curve, round half to even)"},
        "tolerance": TOLERANCE,
        "cases": cases,
        "sha256": {name: hashlib.sha256(data).hexdigest() for name, data in sorted(files.items())},
        "versions": {"numpy": np.__version__, "Pillow": PIL.__version__},
    }
    files["manifest.json"] = (json.dumps(manifest, indent=1, sort_keys=True) + "\n").encode()
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true", help="compare with the committed files instead of writing")
    args = parser.parse_args()
    files = build()
    if args.check:
        different = []
        for name, data in files.items():
            path = os.path.join(HERE, name)
            if not os.path.isfile(path) or open(path, "rb").read() != data:
                different.append(name)
        print(json.dumps({"tool": "make_int1_fixtures.py --check", "files": len(files), "different": different,
                          "result": "PASS" if not different else "FAIL"}))
        return 1 if different else 0
    for name, data in files.items():
        with open(os.path.join(HERE, name), "wb") as handle:
            handle.write(data)
    print(json.dumps({"written": sorted(files), "bytes": sum(len(d) for d in files.values())}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
