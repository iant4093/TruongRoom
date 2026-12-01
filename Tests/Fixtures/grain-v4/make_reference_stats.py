#!/usr/bin/env python3
"""Reference statistics of grain v4 (ADR-103) from the E-FX card 3 Float64 reference, for the app's unit test
`ADR103GrainV4Tests` ("v4 against the card's reference: sigma and PSD centroid within 2 %").

The card's reference is `s/fx3_grain.py` (`field4`, `blur1`, `G_of`) with card 2's `laws` (`s/fx2_grain.py`),
frozen state `frozen.json` sha256 ae6bc45c8d1b95e069f71c009b9f3b0ff8760ac7c5ddc399ec3d08be6ed2cc08 (lab folder
`Photo Editor Feasibility Tests/2026-09-27/e-fx-card3-2026-10-24/`, Git-ignored). The functions below are those
definitions written out again (numpy, Float64, circular FFT convolution of i.i.d. uniform noise, empirical
normalisation) with the frozen parameters typed in, so the fixture can be regenerated without the lab. The metrics
are the card's (`s2_grain.metrics`, `elrp_core.radial_psd`): sigma = std(G) and the Hann-windowed radial PSD
centroid of G, with G = log2(Y') - log2(Y) on a flat base Y = 0.18.

Each row is averaged over four independent seed pairs (the reference's own sampling spread is recorded too).

usage: make_reference_stats.py [--check-frozen <frozen.json>] > reference-stats.json   (needs numpy)
"""
import hashlib
import json
import sys

import numpy as np

FROZEN_SHA256 = "ae6bc45c8d1b95e069f71c009b9f3b0ff8760ac7c5ddc399ec3d08be6ed2cc08"
P = {"s0": 0.2731, "ds10": 0.009483, "ds25": 0.3161, "ds50": 0.2913, "ds75": 0.2916, "ds100": 0.1548,
     "ms0": 2.976, "ms10": 1.703, "ms50": 0.8842, "ms75": 0.86, "ms100": 1.016,
     "mr0": 1.53, "mr25": 1.146, "mr75": 1.129, "mr100": 1.34,
     "c_r": 1.786, "k_a": 0.06165, "eta_a": 0.9759, "gamma_g": 2.271, "h0": 0.8948, "h10": 0.0, "h25": 0.6687}
SK = [0, 10, 25, 50, 75, 100]
RK = [0, 25, 50, 75, 100]
LOG_FLOOR = 2.0 ** -12
N = 1024
BASE_Y = 0.18
SEED_PAIRS = [(11, 22), (33, 44), (55, 66), (77, 88)]
# The card's development rows (amount, size, roughness), plus the base setting.
ROWS = [(10, 25, 50), (25, 25, 50), (50, 25, 50), (75, 25, 50), (100, 25, 50),
        (50, 0, 50), (50, 10, 50), (50, 50, 50), (50, 75, 50), (50, 100, 50),
        (50, 25, 0), (50, 25, 25), (50, 25, 75), (50, 25, 100),
        (100, 100, 100), (25, 0, 0)]


def laws(size, rough):
    s0 = np.cumsum([P["s0"]] + [P["ds%d" % k] for k in SK[1:]])
    ms = [P.get("ms%d" % k, 1.0) for k in SK]
    mr = [P.get("mr%d" % k, 1.0) for k in RK]
    return float(np.interp(size, SK, s0)), float(np.interp(size, SK, ms)), float(np.interp(rough, RK, mr))


def field4(n, sigma, seed):
    rng = np.random.default_rng(seed)
    w = rng.uniform(-1, 1, (n, n))
    r = int(np.ceil(3 * sigma)) + 1
    j = np.arange(-r, r + 1)
    h = np.exp(-(j ** 2) / (2 * sigma ** 2))
    h /= h.sum()
    k1 = np.zeros(n)
    k1[j % n] = h
    big = np.fft.fft(k1)
    a = np.real(np.fft.ifft2(np.fft.fft2(w) * big[:, None] * big[None, :]))
    return a / a.std()


def blur1(f):
    k = np.array([0.25, 0.5, 0.25])
    f = k[0] * np.roll(f, 1, 0) + k[1] * f + k[2] * np.roll(f, -1, 0)
    return k[0] * np.roll(f, 1, 1) + k[1] * f + k[2] * np.roll(f, -1, 1)


def g_of(setting, seeds):
    amount, size, rough = setting
    s0, ms, mr = laws(size, rough)
    th = np.pi / 2 * rough / 100
    fv = np.cos(th) * field4(N, s0, seeds[0]) + np.sin(th) * field4(N, P["c_r"] * s0, seeds[1])
    h = float(np.interp(size, [0, 10, 25, 100], [P["h0"], P["h10"], P["h25"], 0.0])) if size < 25 else 0.0
    if h > 0:
        fv = fv - h * blur1(fv)
        fv = fv / fv.std()
    fc = 4 * np.tanh(fv / 4)
    a = P["k_a"] * (amount / 100) ** P["eta_a"] * ms * mr
    g = P["gamma_g"]
    y = np.full((N, N), BASE_Y)
    yn = np.maximum(y ** (1 / g) + a * fc, 0) ** g
    return np.log2(np.maximum(yn, LOG_FLOOR)) - np.log2(np.maximum(y, LOG_FLOOR))


def metrics(grain):
    a = grain.astype(np.float32)
    n = a.shape[0]
    w = np.hanning(n).astype(np.float32)
    spectrum = np.fft.fft2((a - a.mean()) * np.outer(w, w))
    power = np.abs(spectrum) ** 2
    f = np.hypot(np.fft.fftfreq(n)[:, None], np.fft.fftfreq(a.shape[1])[None, :])
    sel = f > 0
    return float(grain.std()), float((f[sel] * power[sel]).sum() / power[sel].sum())


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--check-frozen":
        data = open(sys.argv[2], "rb").read()
        if hashlib.sha256(data).hexdigest() != FROZEN_SHA256:
            sys.exit("frozen.json is not the card's frozen state")
        frozen = json.loads(data)["grain_v4"]["params"]
        if any(abs(frozen[k] - v) > 0 for k, v in P.items()):
            sys.exit("typed parameters differ from frozen.json")
    rows = []
    for setting in ROWS:
        values = [metrics(g_of(setting, pair)) for pair in SEED_PAIRS]
        sig = [v[0] for v in values]
        cen = [v[1] for v in values]
        rows.append({"amount": setting[0], "size": setting[1], "roughness": setting[2],
                     "sigma": float(np.mean(sig)), "centroid": float(np.mean(cen)),
                     "sigmaSpread": float(np.std(sig) / np.mean(sig)), "centroidSpread": float(np.std(cen) / np.mean(cen))})
    print(json.dumps({"source": "E-FX card 3 grain v4 reference (fx3_grain.py field4/blur1/G_of), frozen " + FROZEN_SHA256,
                      "base": {"Y": BASE_Y, "n": N, "seedPairs": SEED_PAIRS, "logFloor": LOG_FLOOR},
                      "metric": "sigma = std(G); centroid = Hann-windowed radial PSD centroid (cycles/pixel), G = log2(Y'/Y)",
                      "rows": rows}, indent=1, sort_keys=True))


if __name__ == "__main__":
    main()
