#!/usr/bin/env python3
"""Writes llf3-vectors.json: prototype vectors of OP-DETAIL-BAND-2 (detailBand v2, ADR-095) for the app's
Float64 CPU reference (PhotoImagingTests `DetailBandV2Tests`, required agreement <= 1e-9 EV).

The vectors come from the E-DB card 2 prototype, the independent Float64 numpy oracle
`Photo Editor Feasibility Tests/2026-09-27/q06-e-db-card2-2026-10-17/proto/llf3.py` (lab code; read only, never
copied into the app), at the constants ADR-095.2 selected: texture g 0.8, sigma 0.25, tau 0.04 (T-g0.8-s0.25-t0.04)
and clarity g 0.4, sigma 0.4, gate 0 (C-g0.4-s0.4-t0). The lab folder is Git-ignored, so the vectors are committed.

Inputs are exact: L = k / 1024 EV with integer k (seeded numpy draws), so the Swift test rebuilds them bit for bit.
Two input sets: "wide" (uniform in [-6, 3] EV, the predeclared implementation check; most differences lie beyond
sigma) and "small" (uniform in [-0.25, 0.25] EV, every difference inside the remaps' support). Each image is its
own frame (pyramid anchored at its top-left, half-sample mirror at its borders); the render long edge sets the level
weights only.
  - rows: a 1D row of 400 samples (the 2D result of a y-constant image), long edges 6960 and 2560;
  - windows: a 32 x 24 2D window, long edges 2560 and 6960;
  each at (texture, clarity) in {(60, -40), (-80, 100), (100, 0)}.
Outputs are dL (EV) rounded to 1e-13 (far below the 1e-9 test line).

Usage (the S06 venv's numpy; isolated mode):
  TestWork/S06/venv/bin/python -I Tests/Fixtures/detailband-v2/make_llf3_vectors.py <dir holding llf3.py>
"""
import hashlib
import json
import os
import sys

import numpy as np


def main(argv):
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    proto = os.path.abspath(argv[1])
    source = os.path.join(proto, "llf3.py")
    with open(source, "rb") as handle:
        digest = hashlib.sha256(handle.read()).hexdigest()
    sys.path.insert(0, proto)
    import llf3  # noqa: E402  (the lab prototype, imported from its own folder)

    tarm = llf3.Arm("T", 0.8, 0.25, 0.04)
    carm = llf3.Arm("C", 0.4, 0.4, 0.0)
    settings = [(60, -40), (-80, 100), (100, 0)]
    rng = np.random.default_rng(20261017)
    inputs = {"wide": (rng.integers(-6144, 3073, size=400), rng.integers(-6144, 3073, size=(24, 32))),
              "small": (rng.integers(-256, 257, size=400), rng.integers(-256, 257, size=(24, 32)))}

    def rounded(values):
        return [float(f"{v:.13f}") for v in np.asarray(values).ravel()]

    cases = []
    for name, (row_k, window_k) in inputs.items():
        for long_edge in (6960, 2560):
            for texture, clarity in settings:
                dl = llf3.delta_l_1d(row_k / 1024.0, long_edge, texture, clarity, tarm, carm)
                cases.append({"input": name, "kind": "row", "longEdge": long_edge, "texture": texture, "clarity": clarity,
                              "deltaL": rounded(dl)})
        for long_edge in (2560, 6960):
            for texture, clarity in settings:
                dl = llf3.delta_l_2d(window_k / 1024.0, long_edge, texture, clarity, tarm, carm)
                cases.append({"input": name, "kind": "window", "longEdge": long_edge, "texture": texture, "clarity": clarity,
                              "deltaL": rounded(dl)})
    weights = {}
    for long_edge in (6960, 2560, 6961, 11648):
        wt, wc = llf3.level_weights(long_edge, lmax=8)
        weights[str(long_edge)] = {"texture": wt, "clarity": wc}
    out = {
        "source": "q06-e-db-card2-2026-10-17/proto/llf3.py",
        "sourceSHA256": digest,
        "constants": {"texture": {"g": 0.8, "sigma": 0.25, "tau": 0.04}, "clarity": {"g": 0.4, "sigma": 0.4, "tau": 0.0}},
        "scale": 1024,
        "inputs": {name: {"row": [int(v) for v in row_k], "window": [int(v) for v in window_k.ravel()]}
                   for name, (row_k, window_k) in inputs.items()},
        "rowWidth": 400, "windowWidth": 32, "windowHeight": 24,
        "levelWeights": weights,
        "cases": cases,
    }
    target = os.path.join(os.path.dirname(os.path.abspath(__file__)), "llf3-vectors.json")
    with open(target, "w", encoding="utf-8") as handle:
        json.dump(out, handle, separators=(",", ":"), sort_keys=True)
        handle.write("\n")
    print(f"wrote {len(cases)} cases to {target} (llf3.py sha256 {digest})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
