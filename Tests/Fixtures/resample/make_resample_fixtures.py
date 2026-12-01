#!/usr/bin/env python3
"""Generates the golden vectors of the S21b output stage (T21-5, T21-6, T21-7).

Run once with numpy and Pillow 12.3.0 (the test-only venv; never needed by the app or by
`swift test`), from the repository root:

    <venv>/bin/python Tests/Fixtures/resample/make_resample_fixtures.py

Everything is synthetic and made here (seeded), so the files are committed.

  resize-*.bin    input plane; Pillow `Image.resize(LANCZOS)` in float mode "F" (the independent
                  oracle of the plain Lanczos sum); and the numpy reference with the V1
                  anti-ringing clamp (Tests/IndependentVerifier/output_stage_reference.py)
  sharpen-*.bin   input RGB; the numpy reference of OP-OUTPUT-SHARPEN-1
  target-sizes.json  resize settings x source sizes with the output size of the Python rule
  manifest.json   names, shapes, SHA-256 and the generator's versions

File layout (little-endian): "TRRS", u32 version 1, u32 kind (1 resize, 2 sharpen), u32 input
width, height, channels, u32 output width, height, f64 sigma, f64 amount, u32 array count, then the
arrays as float32 (input; then Pillow and V1 for resize, or the expected output for sharpen).
"""

import hashlib
import json
import os
import struct
import sys

import numpy as np
import PIL
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "IndependentVerifier"))
import output_stage_reference as ref  # noqa: E402


def write(name, kind, source, out_size, arrays, sigma=0.0, amount=0.0):
    height, width = source.shape[0], source.shape[1]
    channels = 1 if source.ndim == 2 else source.shape[2]
    payload = struct.pack("<4sIIIIIIIddI", b"TRRS", 1, kind, width, height, channels, out_size[0], out_size[1], sigma, amount,
                          1 + len(arrays))
    for array in [source] + arrays:
        payload += np.ascontiguousarray(array, dtype="<f4").tobytes()
    with open(os.path.join(HERE, name), "wb") as handle:
        handle.write(payload)
    return {"file": name, "kind": "resize" if kind == 1 else "sharpen", "input": [width, height, channels], "output": list(out_size),
            "sigma": sigma, "amount": amount, "bytes": len(payload), "sha256": hashlib.sha256(payload).hexdigest()}


def plane(rng, width, height, low=0.0, high=1.0):
    x = np.linspace(0.0, 1.0, width, dtype=np.float64)[None, :]
    y = np.linspace(0.0, 1.0, height, dtype=np.float64)[:, None]
    ramp = low + (high - low) * (0.6 * x + 0.4 * y)
    noise = rng.uniform(-0.15, 0.15, size=(height, width)) * (high - low)
    return np.clip(ramp + noise, low, high).astype(np.float32)


def step(size, dark, bright, slope=1.0 / 8.0):
    centre = size / 2.0
    x = np.arange(size, dtype=np.float64)[None, :]
    y = np.arange(size, dtype=np.float64)[:, None] + 0.5
    edge = centre + (y - centre) * slope
    coverage = np.clip(x + 1.0 - edge, 0.0, 1.0)
    return (dark + (bright - dark) * coverage).astype(np.float32)


def pillow(source, width, height):
    image = Image.fromarray(np.ascontiguousarray(source, dtype=np.float32), mode="F")
    return np.asarray(image.resize((width, height), Image.LANCZOS), dtype=np.float32)


def main():
    if PIL.__version__ != "12.3.0":
        sys.stderr.write(f"warning: the oracle is defined for Pillow 12.3.0, this is {PIL.__version__}\n")
    rng = np.random.default_rng(2026_10_02)
    rows = []
    resize_cases = [
        ("resize-down-64x48-to-23x17.bin", plane(rng, 64, 48), (23, 17)),
        ("resize-quarter-64x48-to-16x12.bin", plane(rng, 64, 48), (16, 12)),
        ("resize-up-37x29-to-64x50.bin", plane(rng, 37, 29), (64, 50)),
        ("resize-row-100x1-to-37x1.bin", plane(rng, 100, 1), (37, 1)),
        ("resize-hdr-step-48x48-to-18x18.bin", step(48, 0.02, 16.0), (18, 18)),
        ("resize-vertical-only-48x32-to-48x16.bin", plane(rng, 48, 32), (48, 16)),
        ("resize-near-identity-31x31-to-30x30.bin", plane(rng, 31, 31), (30, 30)),
        ("resize-negative-40x30-to-13x10.bin", plane(rng, 40, 30, -0.5, 2.0), (13, 10)),
    ]
    for name, source, (width, height) in resize_cases:
        plain = pillow(source, width, height)
        ours = ref.resize(source, width, height, None)
        peak = max(1.0, float(np.abs(source).max()))
        if float(np.abs(ours.astype(np.float64) - plain.astype(np.float64)).max()) > 1e-5 * peak:
            raise SystemExit(f"{name}: the numpy reference and Pillow disagree")
        rows.append(write(name, 1, source, (width, height), [plain, ref.resize(source, width, height, "V1")]))

    def rgb(width, height, low=0.0, high=1.2):
        return np.stack([plane(rng, width, height, low, high) for _ in range(3)], axis=2)

    edge = np.full((24, 32, 3), 0.05, dtype=np.float32)
    edge[:, 16:, :] = 0.8
    edge *= np.array([1.0, 0.8, 0.6], dtype=np.float32)
    # Exact zeros, very large values and clearly negative pixels. No pixel has a luminance near the
    # 1e-4 threshold. Since ADR-086.6 the gain below the threshold is evaluated at Y' = 1e-4 (rule G):
    # the zero rows stay 0 and the negative rows 6-7 (gain 0 next to the 1e4 rows) became -0.0.
    # Since ADR-090.1 (rule A', rho = 16) those rows are out of band (m = 0.19 > 16 F at Y < 0): with
    # gain 0 they keep (1 - beta) of their chroma at luminance 0 instead of turning black.
    patho = rng.uniform(0.05, 2.0, size=(16, 16, 3)).astype(np.float32)
    patho[0:4] = 0.0
    patho[4:6] = np.array([1e4, 5e3, 1e4], dtype=np.float32)
    patho[6:8] = np.array([-0.5, -0.25, -0.1], dtype=np.float32)
    sharpen_cases = [
        ("sharpen-screen-standard-32x24.bin", rgb(32, 24), "screen", "standard"),
        ("sharpen-matte-high-edge-32x24.bin", edge, "matte", "high"),
        ("sharpen-glossy-low-17x5.bin", rgb(17, 5), "glossy", "low"),
        ("sharpen-matte-high-3x2.bin", rgb(3, 2), "matte", "high"),
        ("sharpen-screen-high-extremes-16x16.bin", patho, "screen", "high"),
    ]
    for name, source, medium, amount in sharpen_cases:
        sigma, strength = ref.MEDIUM_SIGMA[medium], ref.AMOUNT[amount]
        expected = ref.output_sharpen(source, sigma, strength)
        banded = ref.output_sharpen(source, sigma, strength, band_rows=3)
        if not np.array_equal(expected, banded):
            raise SystemExit(f"{name}: banded and whole-frame references differ")
        rows.append(write(name, 2, source, (source.shape[1], source.shape[0]), [expected], sigma, strength))

    # T21-5: the target-size table.
    sizes = [(6960, 4640), (4640, 6960), (6000, 4000), (4000, 4000), (8256, 5504), (1620, 1080), (100, 3), (3, 100), (1, 1), (7, 5)]
    settings = [
        {"mode": "none", "a": None, "b": None, "unit": "px"},
        {"mode": "longEdge", "a": "2048", "b": None, "unit": "px"},
        {"mode": "longEdge", "a": "1", "b": None, "unit": "px"},
        {"mode": "longEdge", "a": "8000", "b": None, "unit": "px"},
        {"mode": "longEdge", "a": "10", "b": None, "unit": "in"},
        {"mode": "longEdge", "a": "20.5", "b": None, "unit": "cm"},
        {"mode": "shortEdge", "a": "1080", "b": None, "unit": "px"},
        {"mode": "shortEdge", "a": "6000", "b": None, "unit": "px"},
        {"mode": "widthHeight", "a": "1920", "b": "1080", "unit": "px"},
        {"mode": "widthHeight", "a": "1080", "b": "1920", "unit": "px"},
        {"mode": "widthHeight", "a": "8", "b": "10", "unit": "in"},
        {"mode": "dimensions", "a": "3000", "b": "2000", "unit": "px"},
        {"mode": "dimensions", "a": "2000", "b": "3000", "unit": "px"},
        {"mode": "dimensions", "a": "1000", "b": "1000", "unit": "px"},
        {"mode": "megapixels", "a": "8", "b": None, "unit": "px"},
        {"mode": "megapixels", "a": "0.3", "b": None, "unit": "px"},
        {"mode": "megapixels", "a": "62", "b": None, "unit": "px"},
        {"mode": "percent", "a": "50", "b": None, "unit": "px"},
        {"mode": "percent", "a": "37", "b": None, "unit": "px"},
        {"mode": "percent", "a": "33.3333", "b": None, "unit": "px"},
        {"mode": "percent", "a": "200", "b": None, "unit": "px"},
        {"mode": "percent", "a": "400", "b": None, "unit": "px"},
    ]
    table = []
    for width, height in sizes:
        for base in settings:
            for dont_enlarge in (True, False):
                for ppi in ((240, 300) if base["unit"] != "px" else (240,)):
                    resize = dict(base, dontEnlarge=dont_enlarge, ppi=ppi)
                    try:
                        w, h = ref.target_size(width, height, resize)
                        expected = {"width": w, "height": h}
                    except ref.ResizeRefused as refusal:
                        expected = {"refused": str(refusal)}
                    table.append({"source": [width, height], "resize": resize, "expected": expected})
    with open(os.path.join(HERE, "target-sizes.json"), "w") as handle:
        json.dump({"cases": table}, handle, indent=1, sort_keys=True)
        handle.write("\n")

    manifest = {"generator": "make_resample_fixtures.py", "numpy": np.__version__, "pillow": PIL.__version__,
                "resizeOperator": ref.RESIZE_OPERATOR + "/V1", "sharpenOperator": ref.SHARPEN_OPERATOR, "files": rows,
                "targetSizeCases": len(table)}
    with open(os.path.join(HERE, "manifest.json"), "w") as handle:
        json.dump(manifest, handle, indent=1, sort_keys=True)
        handle.write("\n")
    print(json.dumps({"files": len(rows), "targetSizeCases": len(table), "bytes": sum(r["bytes"] for r in rows)}))


if __name__ == "__main__":
    main()
