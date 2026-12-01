#!/usr/bin/env python3
"""ADR-131 (OP-CA-AUTO-1 v2): writes Tests/Fixtures/s17c/autoca-v2-lab.json, the E-CA-3 lab estimator's own results on
the project-made synthetic charts that PhotoImagingTests/ADR131AutoCAV2Tests.swift regenerates in Swift.

The chart (identical formulas in the Swift test; all numbers synthetic, nothing from a photo):
- green: a field of discs and rotated squares, one per 48 px cell (cell hash -> centre, radius 6...28 px, value 0.05...0.90,
  shape, angle), composited in cell order over 0.5 with soft edges alpha = logistic(-signed distance / 0.7 px);
- red and blue: C(x) = base(x - D_c(x)) (the lab's forward model, D_c the known field (x - M)(c1 + c3 rho^2) + t), times
  gains 0.8 / 1.0 / 1.3;
- `halfflat`: the top half (source y < H/2) is a featureless sky gradient 0.6 + 0.1 y/H in every channel;
- noise: common 0.0104 u0 plus independent 0.0024 u_k per channel, u = an integer hash of (i, j, k) in [-0.5, 0.5]
  (sigma about 0.003 and 0.0007, the lab's demosaic-like model).
The lab code (`calib.py`, `candidates.py` of e-ca3-2026-11-07, Git-ignored) is imported read-only from the path given;
the estimator is Cv(Av+G1): `vguard(vector_radial_translation(..., gate=True, per_channel=True))` on the 12 x 8 grid.

Usage: make_autoca_v2_lab_fixture.py <e-ca3 tools dir>   (numpy, scipy; about 1 GB peak, a few minutes)"""
import json
import math
import os
import sys

import numpy as np

sys.path.insert(0, sys.argv[1])
import calib as C  # noqa: E402
import candidates as K  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
W, H = 6000, 4000
CELL, EDGE, RMIN, RMAX = 48.0, 0.7, 6.0, 28.0
GAINS = (0.8, 1.0, 1.3)
NOISE_COMMON, NOISE_CHANNEL = 0.0104, 0.0024
M32 = np.uint64(0xFFFFFFFF)


def logistic(z):
    return 0.5 * (1 + np.tanh(z / 2))


def cell_hash(cx, cy, k):
    """A 32-bit integer hash of (cell x, cell y, k), in [0, 1)."""
    a = (cx.astype(np.int64) + 100000).astype(np.uint64) * np.uint64(2654435761)
    b = (cy.astype(np.int64) + 100000).astype(np.uint64) * np.uint64(2246822519)
    v = (a ^ b ^ np.uint64(k * 3266489917 + 374761393)) & M32
    v = ((v ^ (v >> np.uint64(15))) * np.uint64(2246822519)) & M32
    v = ((v ^ (v >> np.uint64(13))) * np.uint64(3266489917)) & M32
    v = v ^ (v >> np.uint64(16))
    return v.astype(np.float64) / 4294967296.0


def pixel_noise(i, j, k):
    """A 32-bit integer hash of pixel (i, j) and channel k (0: common), in [-0.5, 0.5]."""
    v = (i.astype(np.uint64) * np.uint64(73856093)) ^ (j.astype(np.uint64) * np.uint64(19349663)) ^ np.uint64(k * 83492791 + 1)
    v = ((v ^ (v >> np.uint64(13))) * np.uint64(0x5BD1E995)) & M32
    v = v ^ (v >> np.uint64(15))
    return v.astype(np.float64) / 4294967295.0 - 0.5


def scene(x, y):
    val = np.full_like(x, 0.5)
    bx, by = np.floor(x / CELL), np.floor(y / CELL)
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            cx, cy = bx + dx, by + dy
            px, py = (cx + cell_hash(cx, cy, 1)) * CELL, (cy + cell_hash(cx, cy, 2)) * CELL
            r = RMIN + (RMAX - RMIN) * cell_hash(cx, cy, 3)
            v = 0.05 + 0.85 * cell_hash(cx, cy, 4)
            square = cell_hash(cx, cy, 5) < 0.5
            a = cell_hash(cx, cy, 6) * np.pi / 2
            ex, ey = x - px, y - py
            u, w = np.cos(a) * ex + np.sin(a) * ey, -np.sin(a) * ex + np.cos(a) * ey
            sd = np.where(square, np.maximum(np.abs(u), np.abs(w)) - r, np.hypot(ex, ey) - r)
            alpha = logistic(-sd / EDGE)
            val = val * (1 - alpha) + v * alpha
    return val


def field(p, x, y):
    c1, c3, tx, ty = p
    hd2 = (math.hypot(W, H) / 2) ** 2
    ex, ey = x - W / 2, y - H / 2
    s = c1 + c3 * (ex * ex + ey * ey) / hd2
    return ex * s + tx, ey * s + ty


class Chart:
    def __init__(self, red, blue, halfflat=False, content=True):
        self.w, self.h, self.red, self.blue, self.halfflat, self.content = W, H, red, blue, halfflat, content

    def region(self, x0, y0, w, h):
        jj, ii = np.mgrid[y0:y0 + h, x0:x0 + w]
        X, Y = ii + 0.5, jj + 0.5
        common = NOISE_COMMON * pixel_noise(ii, jj, 0)
        out = []
        for k, p in enumerate((self.red, None, self.blue)):
            if p is None:
                sx, sy = X, Y
            else:
                dx, dy = field(p, X, Y)
                sx, sy = X - dx, Y - dy
            v = scene(sx, sy) if self.content else np.zeros_like(X)
            if self.halfflat or not self.content:
                v = np.where((Y < H / 2) | (not self.content), 0.6 + 0.1 * Y / H, v)
            out.append(GAINS[k] * v + common + NOISE_CHANNEL * pixel_noise(ii, jj, k + 1))
        return np.stack(out)


CASES = {
    "none": dict(red=(0, 0, 0, 0), blue=(0, 0, 0, 0)),
    "radial": dict(red=(3e-4, 0, 0, 0), blue=(-3e-4, 0, 0, 0)),
    "translation": dict(red=(0, 0, 0, 0.6), blue=(0, 0, 0, -0.4)),
    "radialTranslation": dict(red=(2e-4, 1e-4, 0.3, -0.2), blue=(-2e-4, 0, -0.25, 0.35)),
    "halfFlat": dict(red=(3e-4, 0, 0, 0), blue=(-3e-4, 0, 0, 0), halfflat=True),
    "featureless": dict(red=(3e-4, 0, 0, 0), blue=(-3e-4, 0, 0, 0), content=False),
}


def truth_error(fields, spec, content_rows):
    worst = {}
    for c, p in (("R", spec["red"]), ("B", spec["blue"])):
        f = (fields or {}).get(c)
        e = 0.0
        for fy in C.GRID_FRACTIONS:
            for fx in C.GRID_FRACTIONS:
                if (fx == 0.5 and fy == 0.5) or fy not in content_rows:
                    continue
                x, y = np.array([fx * W]), np.array([fy * H])
                tdx, tdy = field(p, x, y)
                edx, edy = f(x, y) if f else (np.zeros(1), np.zeros(1))
                e = max(e, float(np.hypot(tdx - edx, tdy - edy)[0]))
        worst[c] = e
    return worst


def main():
    rects = C.grid_tile_rects(W, H)
    out = {"size": [W, H], "cell": CELL, "edge": EDGE, "radius": [RMIN, RMAX], "gains": list(GAINS),
           "noise": [NOISE_COMMON, NOISE_CHANNEL], "gridRects": {f"{W}x{H}": [list(r) for r in rects],
                                                               "6960x4640": [list(r) for r in C.grid_tile_rects(6960, 4640)]},
           "cases": {}}
    for name, spec in CASES.items():
        chart = Chart(spec["red"], spec["blue"], spec.get("halfflat", False), spec.get("content", True))
        vt = C.tile_measurements(chart, rects, vector=True)
        result = K.vguard(K.vector_radial_translation(vt, W, H, gate=True, per_channel=True), vt, W, H)
        info = result["info"]
        rows = (0.7, 0.9) if spec.get("halfflat") else C.GRID_FRACTIONS
        channels = {}
        for c in "RB":
            channels[c] = {k: info.get(f"{k}{c}") for k in ("c1", "c3", "tx", "ty", "rms", "n", "status")}
            channels[c]["corrects"] = bool(result["fields"] and c in result["fields"])
        out["cases"][name] = {
            "red": list(spec["red"]), "blue": list(spec["blue"]), "halfFlat": spec.get("halfflat", False), "content": spec.get("content", True),
            "gatedTiles": sum(1 for t in vt if t["s2"] >= C.GATE_S2), "s2": [t["s2"] for t in vt],
            "status": info.get("status"), "guardScale": info.get("guardScale"), "channels": channels,
            "truthError": truth_error(result["fields"], spec, rows),
            # The first tile's measurement, for a per-tile port check.
            "tile0": {"rect": list(rects[0]), "vR": {k: vt[0]["vR"][k] for k in ("dx", "dy", "x", "y", "confident")} if vt[0].get("vR") else None},
        }
        print(name, out["cases"][name]["status"], out["cases"][name]["truthError"], flush=True)
    # A fixed s2 case and a fixed Huber fit (port checks of the two numerical building blocks).
    jj, ii = np.mgrid[0:48, 0:48].astype(np.float64)
    plane = 0.5 + 0.3 * np.sin(0.37 * ii + 0.11 * jj * jj / 7) + 0.05 * np.cos(1.3 * ii * jj / 17)
    out["structureRatioCase"] = {"formula": "0.5 + 0.3 sin(0.37 i + 0.11 j^2 / 7) + 0.05 cos(1.3 i j / 17), 48 x 48, margin 8",
                                 "value": C.structure_ratio(plane, 8)}
    shifts = []
    for k in range(40):
        x = 300 + (k * 977) % 5400
        y = 250 + (k * 613) % 3500
        p = field((2.5e-4, -1e-4, 0.2, -0.1), np.array([x + 0.5]), np.array([y + 0.5]))
        dx, dy = float(p[0][0]), float(p[1][0])
        if k % 9 == 4:
            dx += 1.5  # outliers for the Huber weights
        dx += 0.01 * math.sin(k * 1.7)
        dy += 0.01 * math.cos(k * 2.3)
        shifts.append({"dx": dx, "dy": dy, "x": x + 0.5, "y": y + 0.5, "confident": True})
    fit = K.vector_radial_translation([{"vR": s, "vB": s, "s2": 1.0} for s in shifts], W, H, gate=True)
    out["fitCase"] = {"shifts": [[s["x"], s["y"], s["dx"], s["dy"]] for s in shifts],
                      "expected": {k: fit["info"][f"{k}R"] for k in ("c1", "c3", "tx", "ty", "rms", "status")}}
    with open(os.path.join(HERE, "autoca-v2-lab.json"), "w", encoding="utf-8") as handle:
        json.dump(out, handle, indent=1, sort_keys=True)
        handle.write("\n")


if __name__ == "__main__":
    main()
