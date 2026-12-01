#!/usr/bin/env python3
"""The independent oracle of S17c (OP-CA-AUTO-1 v1, automatic lateral chromatic aberration).

Standard library only. Written from the S17c specification (the S17 brief sections 5-7 and 12, C17-8,
document 29 OP-CA-AUTO-1, and the interpretation choices the S17c phase-1 report records); it does NOT
read the Swift code. It shares only the specification:

  model     x_c = M + (x_G - M)(1 + c1_c + c3_c rho^2), rho = |x_G - M| / h, M = (W/2, H/2),
            h = hypot(W, H)/2, continuous pixels (pixel (m, n) centred at (m + 0.5, n + 0.5));
            the radial misregistration delta_c(rho) = h rho (c1_c + c3_c rho^2).
  chart     a project-made synthetic test chart (concentric logistic rings, whose edges are radial,
            plus logistic spokes, whose edges are tangential and must be ignored) with channel gains
            (white balance) and synthetic lateral CA of known c1, c3 (the brief's E-CA chart:
            c1 = 3e-4, c3 = 2e-4, a 2.09 px corner shift on a 6960 x 4640 R7 frame).
  fit       delta(rho) = h rho (c1 + c3 rho^2), least squares, Huber IRLS (3 iterations, k = 1.345 * MAD,
            MAD without the 1.4826 factor), accept with >= 12 tiles, residual RMS <= 0.3 px,
            |c1|, |c3| <= 0.002 (tune; E-CA decides).
  layout    arm B: 16 tiles on each ring rho in {0.45, 0.65, 0.85} (odd rings staggered half a step),
            each 192^2 plus an 8 px margin, clamped inside the frame.

Commands:
  s17c_ca_oracle.py selftest                       model, chart, fit, layout and a small tile estimate
  s17c_ca_oracle.py fixtures                       prints Tests/Fixtures/s17c/ca-oracle.json
  s17c_ca_oracle.py misregistration --image X.tif [--patch 256] [--rho 0.8]
        an independent edge-misregistration metric of a 16-bit TIFF export (oracle v2, ADR-131): for each of
        the four corner patches, in linear Rec.2020, the radial shift of R and B against G (brute-force
        search, px) and the E-CA-3 structure ratio s2
  s17c_ca_oracle.py compare-misregistration --off OFF.tif --on ON.tif [--patch 256] [--rho 0.8]
        RU-5's report (oracle v2, ADR-131; specification above compare_misregistration): content patches
        (s2 >= 0.25 on the off export) only, the same patches for off and on; NOT RUN with fewer than 2;
        else whether the on mean |shift| is below the off mean (CA-2) and within 0.5 px (report; unqualified)
Exit status: 0 PASS, 1 FAIL, 2 usage error.
"""

import argparse
import json
import math
import os
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

COEFFICIENT_BOUND = 0.002          # acceptance bound (tune)
STORAGE_BOUND = 0.01               # recipe storage bound
MIN_TILES = 12
MAX_RMS = 0.3
HUBER_K = 1.345
HUBER_ITERATIONS = 3
RING_RADII = (0.45, 0.65, 0.85)
TILES_PER_RING = 16
TILE = 192
MARGIN = 8
GATE = {"c1": 3e-4, "c3": 2e-4, "maxErrorPx": 0.1, "width": 6960, "height": 4640}


# ---------------------------------------------------------------------------------------------
# The model


def half_diagonal(w, h):
    return math.hypot(w, h) / 2.0


def channel_point(w, h, c1, c3, gx, gy):
    """x_c for the green position (gx, gy)."""
    mx, my = w / 2.0, h / 2.0
    dx, dy = gx - mx, gy - my
    hd = half_diagonal(w, h)
    rho2 = (dx * dx + dy * dy) / (hd * hd)
    f = 1.0 + c1 + c3 * rho2
    return mx + dx * f, my + dy * f


def radial_shift(c1, c3, rho, hd):
    return hd * rho * (c1 + c3 * rho * rho)


# ---------------------------------------------------------------------------------------------
# The synthetic chart (shared specification with the Swift test generator)

CHART = {"period": 22.0, "sharpness": 0.09, "spokes": 24, "spokeSharpness": 0.25, "base": 0.12, "ringAmplitude": 0.5,
         "spokeAmplitude": 0.25, "gains": [0.8, 1.0, 1.3]}


def logistic(z):
    if z >= 0:
        return 1.0 / (1.0 + math.exp(-z))
    e = math.exp(z)
    return e / (1.0 + e)


def scene(r, theta, spec=CHART):
    ring = logistic(math.cos(2.0 * math.pi * r / spec["period"]) / spec["sharpness"])
    spoke = logistic(math.cos(spec["spokes"] * theta) / spec["spokeSharpness"])
    return spec["base"] + spec["ringAmplitude"] * ring + spec["spokeAmplitude"] * spoke


def source_radius(r_observed, c1, c3, hd):
    """r_x with r_observed = r_x (1 + c1 + c3 r_x^2 / hd^2) (Newton from r_observed)."""
    r = r_observed
    for _ in range(12):
        f = r * (1.0 + c1 + c3 * r * r / (hd * hd)) - r_observed
        d = 1.0 + c1 + 3.0 * c3 * r * r / (hd * hd)
        r -= f / d
    return r


def chart_pixel(w, h, coefficients, i, j, spec=CHART):
    """Linear RGB of pixel (i, j) (its centre) of a chart with lateral CA `coefficients` = (c1R, c3R, c1B, c3B)."""
    mx, my = w / 2.0, h / 2.0
    x, y = i + 0.5 - mx, j + 0.5 - my
    r = math.hypot(x, y)
    theta = math.atan2(y, x)
    hd = half_diagonal(w, h)
    c1r, c3r, c1b, c3b = coefficients
    red = spec["gains"][0] * scene(source_radius(r, c1r, c3r, hd), theta, spec)
    green = spec["gains"][1] * scene(r, theta, spec)
    blue = spec["gains"][2] * scene(source_radius(r, c1b, c3b, hd), theta, spec)
    return red, green, blue


# ---------------------------------------------------------------------------------------------
# The fit (independent Huber IRLS)


def median(values):
    s = sorted(values)
    n = len(s)
    if n == 0:
        return 0.0
    return s[n // 2] if n % 2 else (s[n // 2 - 1] + s[n // 2]) / 2.0


def fit(shifts, hd):
    """shifts: [(rho, delta_px)]. Returns {c1, c3, rms, tiles, status}."""
    n = len(shifts)
    if n < MIN_TILES:
        return {"c1": 0.0, "c3": 0.0, "rms": 0.0, "tiles": n, "status": "skipped:lowEdges"}
    weights = [1.0] * n

    def solve():
        saa = sab = sbb = say = sby = 0.0
        for (rho, delta), wt in zip(shifts, weights):
            a, b = hd * rho, hd * rho ** 3
            saa += wt * a * a
            sab += wt * a * b
            sbb += wt * b * b
            say += wt * a * delta
            sby += wt * b * delta
        det = saa * sbb - sab * sab
        if abs(det) <= 1e-12 * max(1.0, saa * sbb):
            return None
        return (say * sbb - sby * sab) / det, (saa * sby - sab * say) / det

    solved = solve()
    if solved is None:
        return {"c1": 0.0, "c3": 0.0, "rms": 0.0, "tiles": n, "status": "skipped:lowEdges"}
    c1, c3 = solved
    for _ in range(HUBER_ITERATIONS):
        residuals = [delta - hd * rho * (c1 + c3 * rho * rho) for rho, delta in shifts]
        centre = median(residuals)
        mad = median([abs(r - centre) for r in residuals])
        k = HUBER_K * mad
        weights = [k / abs(r) if k > 0 and abs(r) > k else 1.0 for r in residuals]
        solved = solve()
        if solved is None:
            break
        c1, c3 = solved
    sse = sw = 0.0
    for (rho, delta), wt in zip(shifts, weights):
        r = delta - hd * rho * (c1 + c3 * rho * rho)
        sse += wt * r * r
        sw += wt
    rms = math.sqrt(sse / sw) if sw > 0 else 0.0
    if not (math.isfinite(c1) and math.isfinite(c3)) or abs(c1) > COEFFICIENT_BOUND or abs(c3) > COEFFICIENT_BOUND:
        status = "rejected:bounds"
    elif rms > MAX_RMS:
        status = "rejected:residual"
    else:
        status = "estimated"
    return {"c1": c1, "c3": c3, "rms": rms, "tiles": n, "status": status}


# ---------------------------------------------------------------------------------------------
# Arm B layout


def round_half_away(value):
    return math.floor(value + 0.5) if value >= 0 else -math.floor(-value + 0.5)


def ring_rects(w, h):
    side = TILE + 2 * MARGIN
    if w < side or h < side:
        return []
    hd = half_diagonal(w, h)
    rects = []
    for ring, rho in enumerate(RING_RADII):
        for k in range(TILES_PER_RING):
            angle = 2.0 * math.pi * (k + (0.0 if ring % 2 == 0 else 0.5)) / TILES_PER_RING
            cx, cy = w / 2.0 + rho * hd * math.cos(angle), h / 2.0 + rho * hd * math.sin(angle)
            x = min(max(int(round_half_away(cx - side / 2.0)), 0), w - side)
            y = min(max(int(round_half_away(cy - side / 2.0)), 0), h - side)
            rects.append([x, y, side, side])
    return rects


# ---------------------------------------------------------------------------------------------
# An independent radial-shift measurement (brute force; no Gauss-Newton)


def _normalized(plane, w, h, margin):
    vals = [plane[j * w + i] for j in range(margin, h - margin) for i in range(margin, w - margin)]
    mean = sum(vals) / len(vals)
    var = sum((v - mean) ** 2 for v in vals) / len(vals)
    if var <= 1e-12:
        return None
    s = 1.0 / math.sqrt(var)
    return [(v - mean) * s for v in plane]


def _bilinear(plane, w, h, x, y):
    x = min(max(x, 0.0), w - 1.0)
    y = min(max(y, 0.0), h - 1.0)
    x0 = min(int(math.floor(x)), w - 2)
    y0 = min(int(math.floor(y)), h - 2)
    fx, fy = x - x0, y - y0
    a, b = plane[y0 * w + x0], plane[y0 * w + x0 + 1]
    c, d = plane[(y0 + 1) * w + x0], plane[(y0 + 1) * w + x0 + 1]
    return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy


def patch_shift(red, green, blue, w, h, origin, centre, hd, margin=8, max_shift=6.0, step=0.05):
    """The radial shift (px) of R and B against G in one patch: pixels in the top 10 % of |grad G| whose
    gradient is within 30 degrees of the radial direction, a grid search of the w-weighted SSE over
    [-max_shift, max_shift], refined by a parabola through the best three. Returns (dR, dB, rho, n)."""
    g = _normalized(green, w, h, margin)
    if g is None:
        return None
    selected = []
    mags = []
    for j in range(margin, h - margin):
        for i in range(margin, w - margin):
            k = j * w + i
            gx = (g[k + 1] - g[k - 1]) / 2.0
            gy = (g[k + w] - g[k - w]) / 2.0
            mags.append((math.hypot(gx, gy), k, gx, gy))
    order = sorted(m[0] for m in mags)
    threshold = order[min(len(order) - 1, int(0.9 * len(order)))]
    cosine = math.cos(math.radians(30))
    for mag, k, gx, gy in mags:
        if mag < threshold or mag <= 1e-9:
            continue
        i, j = k % w, k // w
        px, py = origin[0] + i + 0.5 - centre[0], origin[1] + j + 0.5 - centre[1]
        r = math.hypot(px, py)
        if r < 1:
            continue
        tx, ty = px / r, py / r
        if abs(gx * tx + gy * ty) / mag < cosine:
            continue
        selected.append((k, mag, tx, ty, r / hd))
    if len(selected) < 10:
        return None
    rho = sum(s[1] * s[4] for s in selected) / sum(s[1] for s in selected)
    results = []
    for plane in (red, blue):
        c = _normalized(plane, w, h, margin)
        if c is None:
            return None
        steps = int(round(max_shift / step))
        costs = []
        for n in range(-steps, steps + 1):
            delta = n * step
            sse = 0.0
            for k, weight, tx, ty, _ in selected:
                i, j = k % w, k // w
                e = _bilinear(c, w, h, i + delta * tx, j + delta * ty) - g[k]
                sse += weight * e * e
            costs.append((sse, delta))
        best = min(range(len(costs)), key=lambda n: costs[n][0])
        delta = costs[best][1]
        if 0 < best < len(costs) - 1:
            y0, y1, y2 = costs[best - 1][0], costs[best][0], costs[best + 1][0]
            denominator = y0 - 2 * y1 + y2
            if denominator > 0:
                delta += 0.5 * step * (y0 - y2) / denominator
        results.append(delta)
    return results[0], results[1], rho, len(selected)


# ---------------------------------------------------------------------------------------------
# Exports (RU-5): misregistration oracle v2 (ADR-131)
#
# Independent specification of oracle v2 (ADR-131 item 2, a disclosed verifier alignment fixed before any v2 result was
# seen; its first use is the post-REBUILD-3 S17b rerun). Written from these sources, not from the lab's code:
#   - S17 brief section 6 (OP-CA-AUTO-1 v1 "Pass": "on real 12mm/17-40/RF100-400 corner crops the measured
#     misregistration drops (target <= 0.5 px, labeled unqualified until Q02)"), section 12 CA-2 ("real corners improve
#     (report)") and RU-5 ("Python edge-misregistration metric at 4 corners drops (report)").
#   - docs/29-operator-specifications.md "Shared definitions": "Working RGB is linear Rec.2020 (extended)".
#   - E-CA-3 (`Photo Editor Feasibility Tests/2026-09-27/e-ca3-2026-11-07/RUN-REPORT.md` section 3), the structure ratio:
#     "s2 is q90|grad G| after a sigma = 2 px blur divided by q90|grad G| unblurred"; a patch is content when s2 >= 0.25
#     (pixel noise ~0.10-0.12, real edges >= 0.3; the threshold was fixed from noise statistics, not from RU-5).
#
# Definition (v2):
#   space     each 16-bit sRGB export is decoded (sRGB EOTF) to linear sRGB (BT.709 primaries, D65) and converted to linear
#             Rec.2020 with the published BT.709 -> BT.2020 matrix (ITU-R BT.2087-0; BT709_TO_BT2020 below, our own
#             constants). v1 measured in linear sRGB primaries, which amplifies R-G shifts about 1.6-1.9x (E-CA-3 section 4).
#   patches   unchanged from v1: four corner patches (patch^2, default 256) centred along the frame diagonals at rho = 0.8
#             (in units of the half-width/half-height), clamped inside the frame.
#   shift     unchanged from v1: patch_shift (top 10 % of |grad G|, gradient within 30 degrees of radial, brute-force radial
#             search of R and B against G, parabola refinement), now on the Rec.2020 planes.
#   s2        on the patch's linear Rec.2020 G plane of the OFF export (the uncorrected image; E-CA-3 judges content on the
#             image before correction): the q90 of the central-difference gradient magnitude after a Gaussian blur
#             (sigma 2 px, truncated at 4 sigma, edges mirrored half-sample) over the q90 of the unblurred gradient
#             magnitude, both over the patch core (the patch without an 8 px margin); quantiles linearly interpolated;
#             0 when the unblurred q90 is 0. The ON export's s2 is reported for information only.
#   gate      a patch with s2 < 0.25 is "no content": it is reported, and excluded from BOTH the off mean and the on mean.
#             A content patch that could not be measured on either export is excluded from both as well, so the off and
#             on means always use the same patches.
#   mean      over the included patches, the mean of |shiftR| and |shiftB| (as v1, both channels).
#   verdict   fewer than 2 included content patches: NOT RUN on that sample with the reason, never PASS. Otherwise REPORT
#             with dropped = (on mean < off mean) (CA-2's rule, unchanged) and onWithinTarget = (on mean <= 0.5 px) (the
#             S17 brief's target, unchanged: reported, labelled unqualified until Q02).

ORACLE_VERSION = "v2 (ADR-131)"
STRUCTURE_GATE = 0.25              # E-CA-3 section 3 (fixed by the lab from noise statistics)
STRUCTURE_SIGMA = 2.0              # E-CA-3 section 3
STRUCTURE_MARGIN = 8               # the patch core, as patch_shift's margin
MIN_CONTENT_PATCHES = 2            # ADR-131 item 2
TARGET_PX = 0.5                    # S17 brief section 6 (report)
# Linear BT.709/sRGB (D65) -> linear BT.2020 (D65), ITU-R BT.2087-0; rows give R, G, B of Rec.2020.
BT709_TO_BT2020 = ((0.6274038959, 0.3292830384, 0.0433130657),
                   (0.0690972894, 0.9195403951, 0.0113623156),
                   (0.0163914389, 0.0880133079, 0.8955952532))


def srgb_eotf(e):
    """Encoded sRGB value (0...1) -> linear (IEC 61966-2-1)."""
    return e / 12.92 if e <= 0.04045 else ((e + 0.055) / 1.055) ** 2.4


def to_rec2020(r, g, b):
    m = BT709_TO_BT2020
    return (m[0][0] * r + m[0][1] * g + m[0][2] * b,
            m[1][0] * r + m[1][1] * g + m[1][2] * b,
            m[2][0] * r + m[2][1] * g + m[2][2] * b)


def _quantile(values, q):
    """The linearly interpolated q-quantile (position q (n - 1) in the sorted values)."""
    ordered = sorted(values)
    position = q * (len(ordered) - 1)
    low = int(math.floor(position))
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def _gaussian_blur(plane, w, h, sigma):
    """A separable Gaussian blur, truncated at 4 sigma, edges mirrored half-sample (d c b a | a b c d)."""
    radius = int(4.0 * sigma + 0.5)
    weights = [math.exp(-0.5 * (k / sigma) ** 2) for k in range(-radius, radius + 1)]
    total = sum(weights)
    weights = [x / total for x in weights]

    def mirror(i, n):
        while i < 0 or i >= n:
            i = -i - 1 if i < 0 else 2 * n - i - 1
        return i

    columns = [[mirror(i + k, w) for k in range(-radius, radius + 1)] for i in range(w)]
    rows = [[mirror(j + k, h) for k in range(-radius, radius + 1)] for j in range(h)]
    across = [0.0] * (w * h)
    for j in range(h):
        base = j * w
        for i in range(w):
            across[base + i] = sum(wt * plane[base + x] for wt, x in zip(weights, columns[i]))
    out = [0.0] * (w * h)
    for j in range(h):
        taps = rows[j]
        for i in range(w):
            out[j * w + i] = sum(wt * across[y * w + i] for wt, y in zip(weights, taps))
    return out


def _gradient_magnitudes(plane, w, h, margin):
    mags = []
    for j in range(margin, h - margin):
        for i in range(margin, w - margin):
            k = j * w + i
            mags.append(math.hypot((plane[k + 1] - plane[k - 1]) / 2.0, (plane[k + w] - plane[k - w]) / 2.0))
    return mags


def structure_ratio(green, w, h, margin=STRUCTURE_MARGIN, sigma=STRUCTURE_SIGMA):
    """E-CA-3's s2 of one plane: q90 |grad G| after a sigma px Gaussian blur over q90 |grad G| unblurred, on the core."""
    margin = max(1, margin)
    raw = _quantile(_gradient_magnitudes(green, w, h, margin), 0.9)
    if raw <= 0:
        return 0.0
    return _quantile(_gradient_magnitudes(_gaussian_blur(green, w, h, sigma), w, h, margin), 0.9) / raw


def corner_origins(w, h, patch, rho):
    """The four corner patches (unchanged from v1): along the diagonals at rho, clamped inside the frame."""
    out = []
    for sx, sy, name in ((-1, -1, "topLeft"), (1, -1, "topRight"), (-1, 1, "bottomLeft"), (1, 1, "bottomRight")):
        cx, cy = w / 2.0 + sx * rho * w / 2.0, h / 2.0 + sy * rho * h / 2.0
        out.append((name, int(min(max(cx - patch / 2, 0), w - patch)), int(min(max(cy - patch / 2, 0), h - patch))))
    return out


def read_patch_rec2020(tiff, x0, y0, patch):
    """One patch of a 16-bit sRGB export as linear Rec.2020 planes (R, G, B)."""
    red, green, blue = [], [], []
    for j in range(patch):
        for i in range(patch):
            r, g, b = tiff.texel(x0 + i, y0 + j)
            r2, g2, b2 = to_rec2020(srgb_eotf(r / 65535.0), srgb_eotf(g / 65535.0), srgb_eotf(b / 65535.0))
            red.append(r2)
            green.append(g2)
            blue.append(b2)
    return red, green, blue


def _measure(tiff, patch, rho):
    w, h = tiff.width, tiff.height
    if not 2 * STRUCTURE_MARGIN < patch <= min(w, h):
        raise ValueError("the patch (%d px) must be larger than %d px and fit the %d x %d frame" % (patch, 2 * STRUCTURE_MARGIN, w, h))
    hd = half_diagonal(w, h)
    centre = (w / 2.0, h / 2.0)
    corners = []
    for name, x0, y0 in corner_origins(w, h, patch, rho):
        red, green, blue = read_patch_rec2020(tiff, x0, y0, patch)
        result = patch_shift(red, green, blue, patch, patch, (x0, y0), centre, hd)
        corners.append({"corner": name, "origin": [x0, y0], "size": patch, "structureRatio": structure_ratio(green, patch, patch),
                        "shiftR": None if result is None else result[0], "shiftB": None if result is None else result[1],
                        "rho": None if result is None else result[2], "pixels": None if result is None else result[3]})
    return corners  # unrounded: the gate and the means use these; reports round to 4 decimals


def _rounded(corner):
    return {k: (round(v, 4) if isinstance(v, float) else v) for k, v in corner.items()}


def _open(path):
    import s16_oracle as s16  # noqa: E402 (the 16-bit TIFF reader only; the decode and matrix are this file's)
    return s16.Tiff16(path)


def _mean_abs(corners):
    shifts = [abs(c[k]) for c in corners for k in ("shiftR", "shiftB")]
    return sum(shifts) / len(shifts) if shifts else None


def misregistration(path, patch=256, rho=0.8):
    """One export (a report): the four corners in linear Rec.2020 with their s2; the mean over this image's content corners."""
    tiff = _open(path)
    try:
        corners = _measure(tiff, patch, rho)
        size = [tiff.width, tiff.height]
    finally:
        tiff.close()
    content = [c for c in corners if c["structureRatio"] >= STRUCTURE_GATE and c["shiftR"] is not None]
    mean = _mean_abs(content)
    return {"oracle": ORACLE_VERSION, "space": "linear Rec.2020", "image": os.path.basename(path), "size": size,
            "corners": [_rounded(c) for c in corners],
            "contentCorners": len(content), "meanAbsShift": None if mean is None else round(mean, 4)}


def compare_misregistration(off, on, patch=256, rho=0.8):
    """RU-5 (CA-2): oracle v2. Content is judged on the OFF export; off and on means use the same included patches."""
    report = {"oracle": ORACLE_VERSION, "space": "linear Rec.2020 (docs/29; BT.709 -> BT.2020, ITU-R BT.2087-0)",
              "gate": {"definition": "E-CA-3 s2 = q90|grad G| after a 2 px Gaussian blur / q90|grad G| unblurred, on the patch core",
                       "minimum": STRUCTURE_GATE, "judgedOn": "off export (Rec.2020 G)", "minimumContentPatches": MIN_CONTENT_PATCHES},
              "rule": "CA-2: the on mean must be below the off mean (unchanged)",
              "label": "unqualified (no controlled captures; ADR-054 item 5)", "target": "<= 0.5 px (report)",
              "off": os.path.basename(off), "on": os.path.basename(on)}
    tiffs = [_open(off), _open(on)]
    try:
        if (tiffs[0].width, tiffs[0].height) != (tiffs[1].width, tiffs[1].height):
            report["result"] = "ERROR"
            report["reason"] = "the off and on exports differ in size"
            return report
        report["size"] = [tiffs[0].width, tiffs[0].height]
        try:
            a, b = _measure(tiffs[0], patch, rho), _measure(tiffs[1], patch, rho)
        except ValueError as error:
            report["result"] = "ERROR"
            report["reason"] = str(error)
            return report
    finally:
        for t in tiffs:
            t.close()
    patches, included_off, included_on = [], [], []
    for x, y in zip(a, b):
        content = x["structureRatio"] >= STRUCTURE_GATE
        measured = x["shiftR"] is not None and y["shiftR"] is not None
        if not content:
            reason = "no content (s2 %.4f < %.2f on the off export)" % (x["structureRatio"], STRUCTURE_GATE)
        elif not measured:
            reason = "content, but too few radial edges to measure on the %s export" % ("off" if x["shiftR"] is None else "on")
        else:
            reason = None
            included_off.append(x)
            included_on.append(y)
        x, y = _rounded(x), _rounded(y)
        patches.append({"corner": x["corner"], "origin": x["origin"], "size": x["size"], "structureRatio": x["structureRatio"],
                        "structureRatioOn": y["structureRatio"], "content": content, "included": reason is None,
                        "exclusion": reason,
                        "off": {k: x[k] for k in ("shiftR", "shiftB", "rho", "pixels")},
                        "on": {k: y[k] for k in ("shiftR", "shiftB", "rho", "pixels")}})
    report["patches"] = patches
    report["contentPatches"] = len(included_off)
    if len(included_off) < MIN_CONTENT_PATCHES:
        report["result"] = "NOT RUN"
        report["reason"] = ("oracle %s: %d content patch(es) measurable on this sample, at least %d needed (excluded: %s)"
                            % (ORACLE_VERSION, len(included_off), MIN_CONTENT_PATCHES,
                               "; ".join("%s %s" % (p["corner"], p["exclusion"]) for p in patches if not p["included"]) or "none"))
        return report
    off_mean, on_mean = _mean_abs(included_off), _mean_abs(included_on)
    report["offMeanAbsShift"] = round(off_mean, 4)
    report["onMeanAbsShift"] = round(on_mean, 4)
    report["dropped"] = on_mean < off_mean
    report["onWithinTarget"] = on_mean <= TARGET_PX
    report["result"] = "REPORT"
    return report


# ---------------------------------------------------------------------------------------------
# Fixtures and selftest


class Lcg:
    """A deterministic generator (the same sequence on every Python)."""

    def __init__(self, seed):
        self.state = seed & 0xFFFFFFFFFFFFFFFF

    def next(self):
        self.state = (self.state * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF
        return (self.state >> 11) / float(1 << 53)

    def gauss(self):
        u1, u2 = max(self.next(), 1e-12), self.next()
        return math.sqrt(-2.0 * math.log(u1)) * math.cos(2.0 * math.pi * u2)


def model_cases():
    cases = []
    rng = Lcg(0x5173C)
    for (w, h) in ((6960, 4640), (4640, 6960), (2560, 1707), (97, 61)):
        for coefficients in ((3e-4, 2e-4, -3e-4, -2e-4), (-0.0018, 0.0011, 0.00025, -0.0004), (0.002, -0.002, -0.002, 0.002)):
            points = [(0.5, 0.5), (w - 0.5, h - 0.5), (w / 2.0, h / 2.0), (w / 2.0 + 0.25, h / 2.0 - 0.75)]
            points += [(rng.next() * w, rng.next() * h) for _ in range(6)]
            for gx, gy in points:
                rx, ry = channel_point(w, h, coefficients[0], coefficients[1], gx, gy)
                bx, by = channel_point(w, h, coefficients[2], coefficients[3], gx, gy)
                cases.append({"width": w, "height": h, "c1R": coefficients[0], "c3R": coefficients[1], "c1B": coefficients[2],
                              "c3B": coefficients[3], "green": [gx, gy], "red": [rx, ry], "blue": [bx, by]})
    return cases


def chart_samples():
    w, h = GATE["width"], GATE["height"]
    coefficients = (GATE["c1"], GATE["c3"], -GATE["c1"], -GATE["c3"])
    rng = Lcg(0xC4A7)
    pixels = [(0, 0), (w - 1, h - 1), (w // 2, h // 2), (3000, 2000), (6000, 4000)]
    pixels += [(int(rng.next() * w), int(rng.next() * h)) for _ in range(60)]
    samples = []
    for i, j in pixels:
        r, g, b = chart_pixel(w, h, coefficients, i, j)
        samples.append({"i": i, "j": j, "rgb": [r, g, b]})
    return {"width": w, "height": h, "coefficients": list(coefficients), "spec": CHART, "samples": samples}


def fit_cases():
    w, h = GATE["width"], GATE["height"]
    hd = half_diagonal(w, h)
    rng = Lcg(0xF17)
    rhos = []
    for rect in ring_rects(w, h):
        cx, cy = rect[0] + rect[2] / 2.0, rect[1] + rect[3] / 2.0
        rhos.append(math.hypot(cx - w / 2.0, cy - h / 2.0) / hd)
    cases = []

    def case(name, c1, c3, noise=0.0, outliers=0, count=None):
        shifts = []
        for index, rho in enumerate(rhos[:count] if count else rhos):
            delta = radial_shift(c1, c3, rho, hd) + noise * rng.gauss()
            if index < outliers:
                delta += 3.0 if index % 2 == 0 else -2.5
            shifts.append([rho, delta])
        result = fit([tuple(s) for s in shifts], hd)
        cases.append({"name": name, "halfDiagonal": hd, "shifts": shifts, "expected": result, "truth": [c1, c3]})

    case("exact-gate", GATE["c1"], GATE["c3"])
    case("noisy-gate", GATE["c1"], GATE["c3"], noise=0.04)
    case("outliers", -0.0005, 0.0003, noise=0.03, outliers=5)
    case("too-few-tiles", GATE["c1"], GATE["c3"], count=11)
    case("out-of-bounds", 0.0030, 0.0, noise=0.0)
    case("residual-too-large", 0.0002, 0.0001, noise=0.9)
    case("zero-ca", 0.0, 0.0, noise=0.01)
    return cases


def fixture_document():
    return {
        "tool": "Tests/IndependentVerifier/s17c_ca_oracle.py fixtures",
        "spec": "S17 brief section 6 (OP-CA-AUTO-1 v1), C17-8; constants tune (E-CA not run)",
        "gate": {"quote": "synthetic radial CA (c1 = 3e-4, c3 = 2e-4, a 2.09 px corner shift) recovered within 0.1 px",
                 "c1": GATE["c1"], "c3": GATE["c3"], "maxErrorPx": GATE["maxErrorPx"], "width": GATE["width"], "height": GATE["height"],
                 "cornerShiftPx": radial_shift(GATE["c1"], GATE["c3"], 1.0, half_diagonal(GATE["width"], GATE["height"]))},
        "constants": {"coefficientBound": COEFFICIENT_BOUND, "storageBound": STORAGE_BOUND, "minimumTiles": MIN_TILES, "maximumRMS": MAX_RMS,
                      "huberK": HUBER_K, "huberIterations": HUBER_ITERATIONS, "ringRadii": list(RING_RADII), "tilesPerRing": TILES_PER_RING,
                      "tile": TILE, "margin": MARGIN},
        "model": model_cases(),
        "ringRects": {"6960x4640": ring_rects(6960, 4640), "4640x6960": ring_rects(4640, 6960), "200x200": ring_rects(200, 200)},
        "chart": chart_samples(),
        "fit": fit_cases(),
    }


def fixture_text():
    return json.dumps(fixture_document(), indent=1, sort_keys=True) + "\n"


def selftest():
    results = []

    def record(identifier, ok, detail=None):
        results.append({"id": identifier, "result": "PASS" if ok else "FAIL", "detail": detail})

    w, h = GATE["width"], GATE["height"]
    hd = half_diagonal(w, h)
    corner = radial_shift(GATE["c1"], GATE["c3"], 1.0, hd)
    record("gate-corner-shift", abs(corner - 2.0912) < 1e-3, corner)
    # The model at the centre moves nothing (CA-3: no hue shift at the centre).
    x, y = channel_point(w, h, 0.002, 0.002, w / 2.0, h / 2.0)
    record("centre-identity", x == w / 2.0 and y == h / 2.0)
    # Inversion of the chart's channel synthesis.
    r = source_radius(4000.0, GATE["c1"], GATE["c3"], hd)
    record("chart-inverse", abs(r * (1 + GATE["c1"] + GATE["c3"] * r * r / (hd * hd)) - 4000.0) < 1e-9)
    # The fit recovers exact data and classifies the failure cases.
    statuses = {c["name"]: c["expected"]["status"] for c in fit_cases()}
    exact = next(c for c in fit_cases() if c["name"] == "exact-gate")
    record("fit-exact", abs(exact["expected"]["c1"] - GATE["c1"]) < 1e-10 and abs(exact["expected"]["c3"] - GATE["c3"]) < 1e-10, exact["expected"])
    record("fit-statuses", statuses == {"exact-gate": "estimated", "noisy-gate": "estimated", "outliers": "estimated",
                                        "too-few-tiles": "skipped:lowEdges", "out-of-bounds": "rejected:bounds",
                                        "residual-too-large": "rejected:residual", "zero-ca": "estimated"}, statuses)
    rects = ring_rects(w, h)
    record("layout", len(rects) == 48 and all(0 <= x and 0 <= y and x + s <= w and y + t <= h for x, y, s, t in rects), len(rects))
    # A small brute-force measurement on one synthetic patch near the corner (independent of Swift).
    size = 96
    origin = (w - 600, h - 420)
    planes = ([], [], [])
    for j in range(size):
        for i in range(size):
            px = chart_pixel(w, h, (GATE["c1"], GATE["c3"], -GATE["c1"], -GATE["c3"]), origin[0] + i, origin[1] + j)
            for c in range(3):
                planes[c].append(px[c])
    measured = patch_shift(planes[0], planes[1], planes[2], size, size, origin, (w / 2.0, h / 2.0), hd, margin=8)
    if measured is None:
        record("patch-shift", False, "nothing selected")
    else:
        expected = radial_shift(GATE["c1"], GATE["c3"], measured[2], hd)
        record("patch-shift", abs(measured[0] - expected) < 0.15 and abs(measured[1] + expected) < 0.15,
               {"red": measured[0], "blue": measured[1], "expected": expected, "rho": measured[2], "pixels": measured[3]})
    # Oracle v2 (ADR-131): the matrix keeps D65 white; pixel noise gates out and an edge gates in (E-CA-3 s2).
    record("v2-matrix-white", all(abs(sum(row) - 1.0) < 1e-9 for row in BT709_TO_BT2020))
    rng = Lcg(0x2020)
    side = 48
    noise = [0.4 + 0.003 * rng.gauss() for _ in range(side * side)]
    edge = [0.3 + 0.2 * logistic((i - side / 2.0) / 0.7) + 0.003 * rng.gauss() for j in range(side) for i in range(side)]
    s_noise, s_edge = structure_ratio(noise, side, side), structure_ratio(edge, side, side)
    record("v2-structure-gate", s_noise < STRUCTURE_GATE <= s_edge, {"noise": s_noise, "edge": s_edge})
    failed = [r for r in results if r["result"] != "PASS"]
    return {"tool": "s17c_ca_oracle.py selftest", "assertions": results, "result": "FAIL" if failed else "PASS"}, (1 if failed else 0)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("selftest")
    sub.add_parser("fixtures")
    one = sub.add_parser("misregistration")
    one.add_argument("--image", required=True)
    one.add_argument("--patch", type=int, default=256)
    one.add_argument("--rho", type=float, default=0.8)
    two = sub.add_parser("compare-misregistration")
    two.add_argument("--off", required=True)
    two.add_argument("--on", required=True)
    two.add_argument("--patch", type=int, default=256)
    two.add_argument("--rho", type=float, default=0.8)
    try:
        args = parser.parse_args(argv)
    except SystemExit:
        return 2
    if args.command == "selftest":
        report, code = selftest()
        print(json.dumps(report, indent=1, sort_keys=True))
        return code
    if args.command == "fixtures":
        sys.stdout.write(fixture_text())
        return 0
    if args.command == "misregistration":
        print(json.dumps(misregistration(args.image, args.patch, args.rho), indent=1, sort_keys=True))
        return 0
    report = compare_misregistration(args.off, args.on, args.patch, args.rho)
    print(json.dumps(report, indent=1, sort_keys=True))
    return 0 if report["result"] in ("REPORT", "NOT RUN") else 1


if __name__ == "__main__":
    sys.exit(main())
