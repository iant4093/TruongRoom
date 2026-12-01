#!/usr/bin/env python3
"""Independent Float64 oracle of S14 (Clarity and Texture): OP-DETAIL-BAND-1 v1 with the analysis node's
clarity coefficients, and OP-DETAIL-BAND-2 (detailBand v2, ADR-095: the local-Laplacian pyramid; see the v2 section). Standard library only; it shares no code with the app (written from the operator
sheet, TestWork/S10-S15-prep/operator-sheets.md sections 0.2, 0.3, 0.8, 0.9 and 5.1).

  Y      = 0.2627 R + 0.6780 G + 0.0593 B;  F = 2^-20;  L = log2(max(Y, F) / 0.18)
  S(t)   = t^2 (3 - 2t), t clamped to [0, 1];  bump(x; 0, w) = 1 - S(|x| / w)
  box_r  = the mean over the in-image pixels of the (2r+1)x(2r+1) window (the window shrinks at the
           image border; the divisor is in-image columns x in-image rows)
  GF     = guided filter with itself as the guide: mu = box(I), m2 = box(I^2), var = m2 - mu^2,
           a = var / (var + eps), b = mu (1 - a);  GF = box(a) I + box(b)
  analysis: on the analysis plane L0 (float32), r_c = max(1, round(0.006 * long edge)), eps_c = 0.01:
           (a_c, b_c) = (box(a), box(b)), each STORED AS FLOAT32 (as the app stores them)
  upsample: render pixel (x, y) of a W x H frame -> u = (x + 0.5) Wa / W - 0.5, v = (y + 0.5) Ha / H - 0.5,
           bilinear between the four neighbouring analysis pixels, indices clamped to the edge
  B_c    = a_c(L - E) + b_c + E                      (E = exposure EV before this stage)
  r_m    = max(2, round(0.0012 * render long edge));  B_mc = GF(L, r_m, eps_c);  B_m = GF(L, r_m, 0.02)
  M      = B_mc - B_c;  T = L - B_m;  gamma = S((|T| - tau) / tau) for texture > 0 else 1, tau = 0.02
  dL     = 0.6 clarity/100 * bump(B_c; 0, 3) * M + 0.8 texture/100 * gamma * T
  RGB'   = RGB 2^dL for Y > F;  RGB + F (2^dL - 1) for Y <= F

Usage:
  s14_detailband.py selfcheck          the sheet's fixtures and internal properties; exit 0 or 1
  s14_detailband.py fixtures           the fixture values as JSON (the Swift tests compare)
  s14_detailband.py case <spec.json>   one image through the operator; prints JSON
     spec: {"width", "height", "rgb": [3 per pixel, row-major top-down], "texture", "clarity",
            "exposureEV" (0), "analysis": {"width", "height", "logLuminance": [...]} (required when
            clarity != 0), "frame": {"width", "height", "originX", "originY"} (default: the image),
            "rows": [first, end] (default: all; the image rows to report, computed from the whole image),
            "renderLongEdge" (default: the frame's long edge), "version": 1 (default) | 2 (OP-DETAIL-BAND-2: no
            "analysis", "exposureEV" unused; the image's own edges are mirrored; also prints "delta")}
"""
import json
import math
import random
import struct
import sys

WEIGHTS = (0.2627, 0.6780, 0.0593)
FLOOR = 2.0 ** -20
RHO = 16.0                    # ADR-090.1: the chroma-gain bound (PixelChromaBound.rho)
GRAY = 0.18
CONSTANTS = {"clarityRadiusFraction": 0.006, "clarityEpsilon": 0.01, "midRadiusFraction": 0.0012, "midRadiusMinimum": 2,
             "textureEpsilon": 0.02, "noiseGate": 0.02, "clarityGain": 0.6, "textureGain": 0.8, "midtoneWidth": 3.0}


def f32(value):
    return struct.unpack("<f", struct.pack("<f", value))[0]


def round_half_away(value):
    return int(math.floor(abs(value) + 0.5)) * (1 if value >= 0 else -1)


def smooth(t):
    t = 0.0 if t < 0 else (1.0 if t > 1 else t)
    return t * t * (3.0 - 2.0 * t)


def bump(x, width):
    return 1.0 - smooth(abs(x) / width)


def log_luminance(r, g, b):
    y = WEIGHTS[0] * r + WEIGHTS[1] * g + WEIGHTS[2] * b
    return math.log2(max(y, FLOOR) / GRAY)


def box(plane, width, height, radius):
    """Box mean with the in-image divisor (a window that shrinks at the border)."""
    horizontal = [0.0] * (width * height)
    for y in range(height):
        row = y * width
        for x in range(width):
            lo, hi = max(0, x - radius), min(width - 1, x + radius)
            horizontal[row + x] = sum(plane[row + lo: row + hi + 1])
    out = [0.0] * (width * height)
    for y in range(height):
        lo, hi = max(0, y - radius), min(height - 1, y + radius)
        for x in range(width):
            total = 0.0
            for yy in range(lo, hi + 1):
                total += horizontal[yy * width + x]
            columns = min(width - 1, x + radius) - max(0, x - radius) + 1
            out[y * width + x] = total / (columns * (hi - lo + 1))
    return out


def guided_coefficients(plane, width, height, radius, epsilon):
    mu = box(plane, width, height, radius)
    m2 = box([v * v for v in plane], width, height, radius)
    a = []
    b = []
    for mean, square in zip(mu, m2):
        variance = square - mean * mean
        aa = variance / (variance + epsilon)
        a.append(aa)
        b.append(mean * (1.0 - aa))
    return box(a, width, height, radius), box(b, width, height, radius)


def guided(plane, width, height, radius, epsilon):
    abar, bbar = guided_coefficients(plane, width, height, radius, epsilon)
    return [abar[i] * plane[i] + bbar[i] for i in range(len(plane))]


def clarity_radius(long_edge, constants=None):
    constants = constants or CONSTANTS
    return max(1, round_half_away(constants["clarityRadiusFraction"] * long_edge))


def mid_radius(long_edge, constants=None):
    constants = constants or CONSTANTS
    return max(constants["midRadiusMinimum"], round_half_away(constants["midRadiusFraction"] * long_edge))


def clarity_analysis(log0, width, height, constants=None, store=f32):
    """The analysis node's clarity coefficients of an L0 plane (float32 input), stored as float32 (as the app
    stores them; `store=float` keeps Float64, as the sheet's own check did)."""
    constants = constants or CONSTANTS
    plane = [f32(v) for v in log0] if store is f32 else list(log0)
    radius = clarity_radius(max(width, height), constants)
    abar, bbar = guided_coefficients(plane, width, height, radius, constants["clarityEpsilon"])
    return {"width": width, "height": height, "radius": radius, "a": [store(v) for v in abar], "b": [store(v) for v in bbar]}


def sample(analysis, x, y, frame_width, frame_height):
    wa, ha = analysis["width"], analysis["height"]
    u = (x + 0.5) * wa / frame_width - 0.5
    v = (y + 0.5) * ha / frame_height - 0.5
    i, j = math.floor(u), math.floor(v)
    fx, fy = u - i, v - j
    i0, i1 = min(max(i, 0), wa - 1), min(max(i + 1, 0), wa - 1)
    j0, j1 = min(max(j, 0), ha - 1), min(max(j + 1, 0), ha - 1)

    def value(plane):
        top = plane[j0 * wa + i0] * (1 - fx) + plane[j0 * wa + i1] * fx
        bottom = plane[j1 * wa + i0] * (1 - fx) + plane[j1 * wa + i1] * fx
        return top * (1 - fy) + bottom * fy
    return value(analysis["a"]), value(analysis["b"])


def changed_pixel(r, g, b, delta):
    """One output pixel for dL = delta (sheet 0.3 with the floor rule of ADR-086, rule G; written from the ADR's
    text): Y_c = max(Y, F); t = Lambda(Y_c) = Y_c 2^dL (dL was computed from L of Y_c); RGB' = RGB max(t, 0) / Y_c
    + min(t, 0). A pixel at or below the floor takes the gain of the floor; nothing is added.
    The chroma-gain bound (ADR-090.1, rule A', rho = 16; written from the gain-bound design section 4): with
    c = RGB - Y and m = max |c_i|, a pixel with m > 16 Y_c keeps the luminance Y' = 2^dL Y and takes the chroma
    gain 1 + beta (2^dL - 1), beta = 16 Y_c / m: RGB' = Y' + (1 + beta (2^dL - 1)) c."""
    y = WEIGHTS[0] * r + WEIGHTS[1] * g + WEIGHTS[2] * b
    floored = max(y, FLOOR)
    m = max(abs(r - y), abs(g - y), abs(b - y))
    if m > RHO * floored:
        gain = 2.0 ** delta
        blended = 1 + RHO * floored / m * (gain - 1)
        return gain * y + blended * (r - y), gain * y + blended * (g - y), gain * y + blended * (b - y)
    t = floored * 2.0 ** delta
    gain, neutral = max(t, 0.0) / floored, min(t, 0.0)
    return r * gain + neutral, g * gain + neutral, b * gain + neutral


def operator(rgb, width, height, texture, clarity, exposure=0.0, analysis=None, frame=None, render_long_edge=None, constants=None):
    """The whole image through OP-DETAIL-BAND-1 v1. Returns a dict of planes."""
    constants = constants or CONSTANTS
    frame = frame or {"width": width, "height": height, "originX": 0, "originY": 0}
    long_edge = render_long_edge or max(frame["width"], frame["height"])
    radius = mid_radius(long_edge, constants)
    count = width * height
    log = [log_luminance(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2]) for i in range(count)]
    kc = constants["clarityGain"] * clarity / 100.0
    kt = constants["textureGain"] * texture / 100.0
    tau = constants["noiseGate"]
    mid_base = guided(log, width, height, radius, constants["clarityEpsilon"]) if clarity != 0 else None
    texture_base = guided(log, width, height, radius, constants["textureEpsilon"]) if texture != 0 else None
    if clarity != 0 and analysis is None:
        raise ValueError("clarity needs the analysis coefficients")
    out = [0.0] * (3 * count)
    log_out = [0.0] * count
    clarity_base = [0.0] * count
    for y in range(height):
        for x in range(width):
            i = y * width + x
            delta = 0.0
            if mid_base is not None:
                a, b = sample(analysis, frame["originX"] + x, frame["originY"] + y, frame["width"], frame["height"])
                base = a * (log[i] - exposure) + b + exposure
                clarity_base[i] = base
                delta += kc * bump(base, constants["midtoneWidth"]) * (mid_base[i] - base)
            if texture_base is not None:
                band = log[i] - texture_base[i]
                gamma = smooth((abs(band) - tau) / tau) if texture > 0 else 1.0
                delta += kt * gamma * band
            log_out[i] = log[i] + delta
            out[3 * i], out[3 * i + 1], out[3 * i + 2] = changed_pixel(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2], delta)
    return {"rgb": out, "L": log, "Lout": log_out, "clarityBase": clarity_base, "radius": radius}


# ---------------------------------------------------------------------------------------------
# detailBand version 2 (ADR-095): OP-DETAIL-BAND-2, a local-Laplacian pyramid in log luminance, written
# from ADR-095 and the E-DB card-2 predeclared definition (q06-e-db-card2-2026-10-17/predeclared.md,
# sha256 ccdb0187...af22). Its own route: the level kernels are the impulse responses of literal REDUCE and
# EXPAND passes on 1D rows; L is mirrored once at level 0 (half-sample, repeated) at the image's edges;
# samples sit at frame positions 2^l p anchored at the frame's top-left; each D_l(p) is the exact
# per-sample sum; the collapse is literal EXPAND passes.
#   level weights: s_l = 2^l / long edge, a = log2(s_l / (4/6960)), b = log2(s_l / (32/6960)),
#                  w_t = 1 - S(a), w_c = S(a) (1 - S(b))
#   remap c(d) = psi_sigma(d) gamma_tau(|d|): psi = d (1 - (d/sigma)^2)^2 for |d| < sigma else 0,
#                  gamma = S((a - tau)/tau) for tau > 0 (positive settings only), else 1
#   D_l(p) = k_t w_t Lap_l[c_t(L - g)](p) + k_c w_c bump(g; 0, 3) Lap_l[c_c(L - g)](p), g = G_l[L](p)
#   k_t = 0.8 texture/100 (sigma 0.25, tau 0.04), k_c = 0.4 clarity/100 (sigma 0.4, tau 0)
#   dL = R_0 with R_top = D_top, R_l = D_l + EXPAND(R_{l+1});  output by changed_pixel (rules G and A').
V2 = {"textureGain": 0.8, "textureSigma": 0.25, "textureGate": 0.04, "clarityGain": 0.4, "claritySigma": 0.4, "clarityGate": 0.0,
      "referenceLongEdge": 6960.0, "texturePixels": 4.0, "clarityPixels": 32.0, "midtoneWidth": 3.0}
V2_TAPS = (1.0 / 16, 4.0 / 16, 6.0 / 16, 4.0 / 16, 1.0 / 16)
V2_LEVELS = 12


def v2_level_weights(long_edge, constants=None):
    constants = constants or V2
    ts = constants["texturePixels"] / constants["referenceLongEdge"]
    cs = constants["clarityPixels"] / constants["referenceLongEdge"]
    weights = []
    for level in range(V2_LEVELS):
        scale = (2.0 ** level) / long_edge
        a, b = smooth(math.log2(scale / ts)), smooth(math.log2(scale / cs))
        weights.append((1.0 - a, a * (1.0 - b)))
    return weights


def v2_dependency_radius(long_edge, constants=None):
    """R_dep: the reach 8 * 2^lmax - 4 of the deepest level with a weight, rounded up to 64."""
    weights = v2_level_weights(long_edge, constants)
    top = max(level for level, (t, c) in enumerate(weights) if t > 0 or c > 0)
    reach = 8 * 2 ** top - 4
    return -(-reach // 64) * 64


def _v2_reduce(row):
    out = []
    for p in range(len(row) // 2):
        total = 0.0
        for m in range(-2, 3):
            index = 2 * p + m
            if 0 <= index < len(row):
                total += V2_TAPS[m + 2] * row[index]
        out.append(total)
    return out


def _v2_expand(row, count):
    out = []
    for q in range(count):
        total = 0.0
        for m in range(-2, 3):
            if (q - m) % 2 == 0 and 0 <= (q - m) // 2 < len(row):
                total += V2_TAPS[m + 2] * row[(q - m) // 2]
        out.append(2.0 * total)
    return out


_V2_KERNELS = {}


def v2_kernels(level):
    """(R, K, E): the level's equivalent kernels as dicts offset -> weight, measured as the impulse responses of
    literal REDUCE (l times; once more for E) and EXPAND passes; E[phase] for samples p with p % 2 == phase."""
    if level in _V2_KERNELS:
        return _V2_KERNELS[level]
    step = 2 ** level
    radius = 6 * step - 2
    size = 2 ** (level + 1) * 16
    centre = size // 2
    gaussian, expand = {}, ({}, {})
    for shift in range(2 ** (level + 1)):
        row = [0.0] * size
        row[centre + shift] = 1.0
        for _ in range(level):
            row = _v2_reduce(row)
        expanded = _v2_expand(_v2_reduce(row), len(row))
        for p in range(len(row)):
            u = centre + shift - step * p
            if abs(u) <= radius:
                if row[p]:
                    gaussian[u] = row[p]
                if expanded[p]:
                    expand[p % 2][u] = expanded[p]
    _V2_KERNELS[level] = (radius, gaussian, expand)
    return _V2_KERNELS[level]


def _v2_mirror(index, count):
    period = 2 * count
    m = index % period
    return m if m < count else period - 1 - m


def _v2_remap(d, sigma, tau):
    x = d / sigma
    if abs(x) >= 1.0:
        return 0.0
    t = 1.0 - x * x
    value = d * t * t
    return value * smooth((abs(d) - tau) / tau) if tau > 0 else value


def v2_delta(log, width, height, texture, clarity, frame=None, render_long_edge=None, rows=None, constants=None):
    """dL of OP-DETAIL-BAND-2 at the image rows `rows` (default all; every column) of a plane of L whose top-left
    sits at frame["originX"], frame["originY"] in its frame. The image's own edges are mirrored."""
    constants = constants or V2
    frame = frame or {"width": width, "height": height, "originX": 0, "originY": 0}
    long_edge = render_long_edge or max(frame["width"], frame["height"])
    first, end = rows or (0, height)
    weights = v2_level_weights(long_edge, constants)
    levels = [lv for lv, (t, c) in enumerate(weights) if (texture and t > 0) or (clarity and c > 0)]
    if not levels or end <= first:
        return [0.0] * ((end - first) * width)
    top = max(levels)
    ox, oy = frame["originX"], frame["originY"]

    def spans(lo, hi):
        out = [(lo, hi)]
        for _ in range(top):
            lo, hi = -((2 - lo) // 2), (hi + 2) // 2          # ceil((lo - 2)/2), floor((hi + 2)/2)
            out.append((lo, hi))
        return out

    xs, ys = spans(ox, ox + width - 1), spans(oy + first, oy + end - 1)
    kt, kc = constants["textureGain"] * texture / 100.0, constants["clarityGain"] * clarity / 100.0
    tau_t = constants["textureGate"] if texture > 0 else 0.0
    tau_c = constants["clarityGate"] if clarity > 0 else 0.0

    def at(x, y):
        return log[_v2_mirror(y - oy, height) * width + _v2_mirror(x - ox, width)]

    details = {}
    for level in levels:
        radius, gaussian, expand = v2_kernels(level)
        step = 2 ** level
        k_list = sorted(gaussian.items())
        offsets = range(-radius, radius + 1)
        k_full = [gaussian.get(u, 0.0) for u in offsets]
        e_full = ([expand[0].get(u, 0.0) for u in offsets], [expand[1].get(u, 0.0) for u in offsets])
        a_t, a_c = kt * weights[level][0], kc * weights[level][1]
        grid = {}
        for py in range(ys[level][0], ys[level][1] + 1):
            for px in range(xs[level][0], xs[level][1] + 1):
                g = 0.0
                for a, ka in k_list:
                    inner = 0.0
                    for b, kb in k_list:
                        inner += kb * at(step * px + b, step * py + a)
                    g += ka * inner
                ex, ey = e_full[px % 2], e_full[py % 2]
                sum_t = sum_c = 0.0
                for i, u in enumerate(offsets):
                    if k_full[i] == 0.0 and ey[i] == 0.0:
                        continue
                    kt_row = et_row = kc_row = ec_row = 0.0
                    for j, v in enumerate(offsets):
                        if k_full[j] == 0.0 and ex[j] == 0.0:
                            continue
                        d = at(step * px + v, step * py + u) - g
                        if a_t:
                            c = _v2_remap(d, constants["textureSigma"], tau_t)
                            kt_row += k_full[j] * c
                            et_row += ex[j] * c
                        if a_c:
                            c = _v2_remap(d, constants["claritySigma"], tau_c)
                            kc_row += k_full[j] * c
                            ec_row += ex[j] * c
                    sum_t += k_full[i] * kt_row - ey[i] * et_row
                    sum_c += k_full[i] * kc_row - ey[i] * ec_row
                grid[(py, px)] = a_t * sum_t + a_c * bump(g, constants["midtoneWidth"]) * sum_c
        details[level] = grid
    residual = details[top]
    for level in range(top - 1, -1, -1):
        (x0, x1), (y0, y1) = xs[level], ys[level]
        (cy0, cy1) = ys[level + 1]
        along_x = {}
        for py in range(cy0, cy1 + 1):
            for q in range(x0, x1 + 1):
                total = 0.0
                for m in range(-2, 3):
                    if (q - m) % 2 == 0:
                        total += 2.0 * V2_TAPS[m + 2] * residual[(py, (q - m) // 2)]
                along_x[(py, q)] = total
        own = details.get(level, {})
        nxt = {}
        for q in range(y0, y1 + 1):
            for px in range(x0, x1 + 1):
                total = 0.0
                for m in range(-2, 3):
                    if (q - m) % 2 == 0:
                        total += 2.0 * V2_TAPS[m + 2] * along_x[((q - m) // 2, px)]
                nxt[(q, px)] = own.get((q, px), 0.0) + total
        residual = nxt
    return [residual[(oy + y, ox + x)] for y in range(first, end) for x in range(width)]


def operator_v2(rgb, width, height, texture, clarity, frame=None, render_long_edge=None, rows=None, constants=None):
    """An image through OP-DETAIL-BAND-2 (rows `rows`, default all). Returns a dict of planes for those rows."""
    count = width * height
    log = [log_luminance(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2]) for i in range(count)]
    first, end = rows or (0, height)
    delta = v2_delta(log, width, height, texture, clarity, frame, render_long_edge, (first, end), constants)
    out, log_out = [], []
    for index, d in enumerate(delta):
        i = first * width + index
        log_out.append(log[i] + d)
        out.extend(changed_pixel(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2], d))
    return {"rgb": out, "L": log[first * width:end * width], "Lout": log_out, "delta": delta,
            "dependencyRadius": v2_dependency_radius(render_long_edge or max((frame or {"width": width, "height": height})["width"],
                                                                             (frame or {"width": width, "height": height})["height"]))}


def v2_selfcheck(failures):
    """OP-DETAIL-BAND-2's checks: the E-DB card-2 prototype vectors (Tests/Fixtures/detailband-v2/llf3-vectors.json;
    six rows and one 2560 window, which keeps it under ~20 s) to 1e-9 EV, R_dep, a flat field, the slope bound on a step, and a 64-aligned band with
    its R_dep halo against the whole image (exact equality; Texture, so the check stays fast)."""
    import os
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Fixtures", "detailband-v2", "llf3-vectors.json")
    with open(path, encoding="utf-8") as handle:
        vectors = json.load(handle)
    scale = vectors["scale"]
    worst = 0.0
    for case in vectors["cases"]:
        source = vectors["inputs"][case["input"]]
        chosen_rows = case["texture"] == 100 or (case["input"], case["longEdge"], case["texture"]) in (("small", 6960, -80), ("wide", 2560, 60))
        if case["kind"] == "row" and chosen_rows:
            plane, width, height = [k / scale for k in source["row"]], vectors["rowWidth"], 1
        elif case["kind"] == "window" and case["input"] == "small" and case["longEdge"] == 2560 and case["texture"] == -80:
            plane, width, height = [k / scale for k in source["window"]], vectors["windowWidth"], vectors["windowHeight"]
        else:
            continue
        got = v2_delta(plane, width, height, case["texture"], case["clarity"], render_long_edge=case["longEdge"])
        worst = max(worst, max(abs(a - b) for a, b in zip(got, case["deltaL"])))
    check(worst <= 1e-9, f"v2: the card-2 prototype vectors differ by {worst} EV", failures)
    check((v2_dependency_radius(6960), v2_dependency_radius(6961), v2_dependency_radius(2560)) == (256, 512, 128), "v2: R_dep", failures)
    flat = v2_delta([0.37] * 300, 300, 1, 100, 100, render_long_edge=6960)
    check(max(abs(v) for v in flat) <= 1e-14, f"v2: a flat field moved by {max(abs(v) for v in flat)}", failures)
    step = [-0.5 if i < 150 else 0.5 for i in range(300)]
    for texture, clarity in ((100, 100), (-100, -100)):
        moved = [a + b for a, b in zip(step, v2_delta(step, 300, 1, texture, clarity, render_long_edge=6960))]
        check(moved[150] - moved[149] >= 0.2, f"v2: the step edge is not kept at {texture}/{clarity}", failures)
    rng = random.Random(95)
    width, height = 4, 400
    plane = [rng.uniform(-0.3, 0.3) + 0.2 * math.sin(i // width / 11.0) for i in range(width * height)]
    whole = v2_delta(plane, width, height, 70, 0, render_long_edge=2560)
    radius = v2_dependency_radius(2560)
    band_first, band_end = 192, 256
    w0, w1 = max(0, band_first - radius), min(height, band_end + radius)
    band = v2_delta(plane[w0 * width:w1 * width], width, w1 - w0, 70, 0,
                    {"width": width, "height": height, "originX": 0, "originY": w0}, 2560, (band_first - w0, band_end - w0))
    check(band == whole[band_first * width:band_end * width], "v2: a 64-aligned band with its R_dep halo differs from the whole image",
          failures)


# ---------------------------------------------------------------------------------------------
# The sheet's 1D fixtures (operator sheet 5.1, measured row): 1024 wide, so r_c = 6 and r_m = 2; the
# analysis IS the signal (analysis size = render size, so the upsampling is exact). The operator
# is fed a gray image whose L equals the signal (Y = 0.18 * 2^L on every channel).

def gray_rgb(levels):
    out = []
    for level in levels:
        y = GRAY * 2.0 ** level
        out.extend((y, y, y))
    return out


def sheet_constants(length):
    """The sheet's check fixed r_c = 6 and r_m = 2 whatever the signal length (it was written for 1024 px);
    for a longer signal (the 4096-sample noise) the radius fractions are scaled so the radii stay 6 and 2."""
    return {**CONSTANTS, "clarityRadiusFraction": 6.0 / length, "midRadiusFraction": 2.0 / length}


def signal_band(levels, clarity, texture, store=f32):
    width = len(levels)
    constants = sheet_constants(width)
    analysis = clarity_analysis(levels, width, 1, constants, store) if clarity != 0 else None
    return operator(gray_rgb(levels), width, 1, texture, clarity, analysis=analysis, constants=constants)["Lout"]


def amplitude(values):
    return (max(values) - min(values)) / 2.0


def sd(values):
    mean = sum(values) / len(values)
    return math.sqrt(sum((v - mean) ** 2 for v in values) / len(values))


def fixtures():
    width = 1024
    step = [-0.5 if i < 512 else 0.5 for i in range(width)]
    clarity_step = signal_band(step, 100, 0)
    flat = signal_band([0.7] * width, 100, 100)
    flat64 = signal_band([0.7] * width, 100, 100, store=float)
    sine12 = [0.1 * math.sin(2 * math.pi * i / 12) for i in range(width)]
    sine40 = [0.1 * math.sin(2 * math.pi * i / 40) for i in range(width)]
    rng = random.Random(3)
    noise = [rng.gauss(0, 0.02) for _ in range(4096)]
    overshoots = []
    for height in (0.5, 1.0, 2.0, 4.5):
        levels = [-height / 2 if i < 512 else height / 2 for i in range(width)]
        for clarity, texture in ((100, 0), (0, 100), (100, 100)):
            out = signal_band(levels, clarity, texture)
            overshoot = max(max(out) - height / 2, -height / 2 - min(out))
            overshoots.append({"step": height, "clarity": clarity, "texture": texture, "overshoot": overshoot,
                               "fraction": overshoot / height})
    return {
        "constants": CONSTANTS,
        "radii": {"clarityAt1024": clarity_radius(1024), "midAt1024": mid_radius(1024), "midAt2560": mid_radius(2560),
                  "midAt6960": mid_radius(6960), "midAt4592": mid_radius(4592)},
        "clarityStep": {"at511": clarity_step[511], "at512": clarity_step[512], "at500": clarity_step[500],
                        "at524": clarity_step[524]},
        # Float32 coefficient storage (S89 2.0.2) leaves a 1e-8-level residue on a flat image; with Float64
        # coefficients (the sheet's own check) the flat image is unchanged to 2e-14.
        "flatMaxDeviation": max(abs(v - 0.7) for v in flat),
        "flatMaxDeviationFloat64": max(abs(v - 0.7) for v in flat64),
        "sine12": {"texturePlus": amplitude(signal_band(sine12, 0, 100)[300:400]),
                   "textureMinus": amplitude(signal_band(sine12, 0, -100)[300:400]),
                   "clarityPlus": amplitude(signal_band(sine12, 100, 0)[300:400])},
        "sine40": {"clarityPlus": amplitude(signal_band(sine40, 100, 0)[300:400])},
        "noise": {"input": sd(noise), "clarityPlus": sd(signal_band(noise, 100, 0)), "texturePlus": sd(signal_band(noise, 0, 100)),
                  "textureMinus": sd(signal_band(noise, 0, -100))},
        "overshoots": overshoots,
        "sheet": {"clarityStepEdge": 0.504965771, "noiseClarityPlus": 0.0216, "noiseTexturePlus": 0.0250, "noiseTextureMinus": 0.0090,
                  "sine12TexturePlus": 0.1319, "sine12TextureMinus": 0.0681, "sine12ClarityPlus": 0.1179,
                  "overshoot": {"0.5/clarity": 0.020, "1.0/clarity": 0.0054, "2.0/clarity": 0.0011, "0.5/texture": 0.093,
                                "1.0/texture": 0.029, "2.0/texture": 0.0}},
    }


def check(condition, message, failures):
    if not condition:
        failures.append(message)


def selfcheck():
    failures = []
    data = fixtures()
    sheet = data["sheet"]
    radii = data["radii"]
    check(radii == {"clarityAt1024": 6, "midAt1024": 2, "midAt2560": 3, "midAt6960": 8, "midAt4592": 6}, f"radii {radii}", failures)
    step = data["clarityStep"]
    check(abs(step["at511"] + sheet["clarityStepEdge"]) < 5e-7 and abs(step["at512"] - sheet["clarityStepEdge"]) < 5e-7,
          f"clarity +100 step edge pixels {step['at511']} / {step['at512']} (sheet ±{sheet['clarityStepEdge']})", failures)
    check(data["flatMaxDeviation"] <= 1e-7, f"flat identity (Float32 coefficients) {data['flatMaxDeviation']}", failures)
    check(data["flatMaxDeviationFloat64"] <= 2e-14, f"flat identity (Float64 coefficients) {data['flatMaxDeviationFloat64']}", failures)
    sine = data["sine12"]
    for key, sheet_key in (("texturePlus", "sine12TexturePlus"), ("textureMinus", "sine12TextureMinus"), ("clarityPlus", "sine12ClarityPlus")):
        check(abs(sine[key] - sheet[sheet_key]) < 5e-4, f"sine12 {key} {sine[key]} (sheet {sheet[sheet_key]})", failures)
    noise = data["noise"]
    for key, sheet_key in (("clarityPlus", "noiseClarityPlus"), ("texturePlus", "noiseTexturePlus"), ("textureMinus", "noiseTextureMinus")):
        check(abs(noise[key] - sheet[sheet_key]) < 2e-3, f"noise {key} {noise[key]} (sheet {sheet[sheet_key]})", failures)
    for row in data["overshoots"]:
        key = f"{row['step']}/{'clarity' if row['texture'] == 0 else 'texture' if row['clarity'] == 0 else ''}"
        if key in sheet["overshoot"]:
            check(abs(row["fraction"] - sheet["overshoot"][key]) < 1.5e-3, f"overshoot {key} {row['fraction']} (sheet {sheet['overshoot'][key]})",
                  failures)
    # Exposure equivariance of the ANALYSIS (operator sheet 0.8): with the pre-exposure coefficients, the
    # image at +1.3 EV with E = 1.3 has B_c exactly 1.3 EV higher (so the analysis never re-runs for
    # exposure), and Texture alone (no midtone weight) scales the output by exactly the same ratio.
    # Clarity's midtone weight bump(B_c; 0, 3) is absolute, so the Clarity OUTPUT is not equivariant.
    rng = random.Random(14)
    width, height = 23, 17
    rgb = [0.18 * 2.0 ** rng.uniform(-4, 2) * rng.uniform(0.9, 1.1) for _ in range(width * height * 3)]
    log0 = [f32(log_luminance(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2])) for i in range(width * height)]
    analysis = clarity_analysis(log0, width, height)
    base = operator(rgb, width, height, 40, -30, 0.0, analysis)
    scale = 2.0 ** 1.3
    lifted = operator([v * scale for v in rgb], width, height, 40, -30, 1.3, analysis)
    shift = max(abs(lifted["clarityBase"][i] - 1.3 - base["clarityBase"][i]) for i in range(width * height))
    check(shift < 1e-12, f"B_c exposure equivariance {shift}", failures)
    texture_base = operator(rgb, width, height, 40, 0)
    texture_lifted = operator([v * scale for v in rgb], width, height, 40, 0, 1.3)
    deviation = max(abs(texture_lifted["rgb"][i] / scale - texture_base["rgb"][i]) / max(abs(texture_base["rgb"][i]), 1e-12)
                    for i in range(len(rgb)))
    check(deviation < 1e-12, f"Texture output equivariance relative deviation {deviation}", failures)
    # Identity: texture = clarity = 0 changes nothing (dL = 0 exactly).
    identity = operator(rgb, width, height, 0, 0)
    check(identity["rgb"] == rgb, "texture 0 / clarity 0 is not an exact identity", failures)
    # Neutrality: a gray stays gray (the change is a common ratio).
    gray = [0.05 + 0.002 * (i // 3 % 37) for i in range(width * height * 3)]
    grayed = operator(gray, width, height, 80, 60, 0.0, clarity_analysis(
        [f32(log_luminance(gray[3 * i], gray[3 * i + 1], gray[3 * i + 2])) for i in range(width * height)], width, height))
    spread = max(max(grayed["rgb"][3 * i:3 * i + 3]) - min(grayed["rgb"][3 * i:3 * i + 3]) for i in range(width * height))
    check(spread <= 1e-15, f"gray spread {spread}", failures)
    # At or below the floor (ADR-086 rule G): black stays exactly 0; a pixel takes the gain of the floor, so a
    # neutral stays neutral and a negative luminance keeps its sign (before: the additive shift F (2^dL - 1)).
    dark = [0.0, 0.0, 0.0] * (width * height)
    darkened = operator(dark, width, height, 100, 0)
    check(all(v == 0.0 for v in darkened["rgb"]), "an all-black image changed (L is flat at the floor)", failures)
    check(changed_pixel(0.0, 0.0, 0.0, 3.0) == (0.0, 0.0, 0.0), "black is not exactly 0 under a positive dL", failures)
    low = changed_pixel(-1e-7, 0.0, 1e-7, 1.0)
    check(abs(low[0] + 2e-7) < 1e-21 and low[1] == 0.0 and abs(low[2] - 2e-7) < 1e-21, f"gain of the floor: {low}", failures)
    check(WEIGHTS[0] * low[0] + WEIGHTS[1] * low[1] + WEIGHTS[2] * low[2] < 0, "the sign of a negative luminance is lost", failures)
    gray = changed_pixel(3e-7, 3e-7, 3e-7, 0.5)
    check(max(gray) == min(gray) and abs(gray[0] - 3e-7 * 2 ** 0.5) < 1e-21, f"a sub-floor neutral: {gray}", failures)
    # Continuity at Y = F for a pixel with chroma. An in-band chroma (k = (4e-7, -2.5e-7), m < 16 F): both sides
    # are RGB 2^dL, so a pair straddling F by 2e-9 F differs by 2e-9 F 2^dL per channel (plus rounding). An
    # out-of-band chroma (k = (4e-4, -2.5e-4), m > 16 F; ADR-090.1): a channel is 2^dL Y + k_i + 16 (k_i / m)
    # (2^dL - 1) Y_c, whose slope in Y is at most 2^dL + 16 |2^dL - 1| (Y_c = F below the floor, Y above it).
    for delta in (2.0, -3.0):
        for k, slope in (((4e-7, -2.5e-7), 2 ** delta), ((4e-4, -2.5e-4), 2 ** delta + RHO * abs(2 ** delta - 1))):
            def pixel(y):
                r, b = y + k[0], y + k[1]
                return r, (y - WEIGHTS[0] * r - WEIGHTS[2] * b) / WEIGHTS[1], b
            lo, hi = changed_pixel(*pixel(FLOOR * (1 - 1e-9)), delta), changed_pixel(*pixel(FLOOR * (1 + 1e-9)), delta)
            step = max(abs(p - q) for p, q in zip(lo, hi))
            check(step <= 2e-9 * FLOOR * slope * 1.01 + 16 * math.ulp(max(abs(v) for v in lo)),
                  f"step across Y = F at dL {delta}, chroma {k[0]}: {step}", failures)
    # ADR-090.1 (rule A', rho = 16). Pure blue is the most chromatic in-gamut colour (m = 15.863 Y): in band, so
    # exactly RGB 2^dL. A dark out-of-gamut blue (chroma 0.30 at Y = 1e-5) keeps its luminance 2^dL Y
    # and its chroma becomes m + 16 (2^dL - 1) Y_c (instead of m 2^dL). The chroma of blue is e_b - 0.0593 (1, 1, 1).
    check(changed_pixel(0.0, 0.0, 3e-6, 3.0) == (0.0, 0.0, 3e-6 * 8) and changed_pixel(0.0, 0.0, 0.01, 3.0) == (0.0, 0.0, 0.08),
          "pure blue is not in band", failures)
    dark_blue = (1e-5 - 0.3 * WEIGHTS[2], 1e-5 - 0.3 * WEIGHTS[2], 1e-5 + 0.3 * (1 - WEIGHTS[2]))
    dark_y = sum(w * v for w, v in zip(WEIGHTS, dark_blue))
    dark_m = max(abs(v - dark_y) for v in dark_blue)
    for delta in (3.0, -3.0):
        out = changed_pixel(*dark_blue, delta)
        out_y = sum(w * v for w, v in zip(WEIGHTS, out))
        out_m = max(abs(v - out_y) for v in out)
        check(abs(out_y - 2 ** delta * dark_y) <= 1e-15 and abs(out_m - (dark_m + RHO * (2 ** delta - 1) * dark_y)) <= 1e-15,
              f"out of band at dL {delta}: Y' {out_y}, chroma {out_m}", failures)
    # Continuous at m = 16 Y_c: chroma scales 1e-9 apart (relative) across the boundary move a channel by at most
    # max(2^dL, 1) dm (the slope of either side along the chroma direction), plus rounding.
    for y, delta in ((4e-7, 3.0), (1e-4, 3.0), (1e-4, -3.0), (0.02, 0.25)):
        direction = (-WEIGHTS[2], -WEIGHTS[2], 1 - WEIGHTS[2])
        scale = RHO * max(y, FLOOR) / (1 - WEIGHTS[2])
        lo = changed_pixel(*(y + d * scale * (1 - 5e-10) for d in direction), delta)
        hi = changed_pixel(*(y + d * scale * (1 + 5e-10) for d in direction), delta)
        step = max(abs(p - q) for p, q in zip(lo, hi))
        bound = max(2 ** delta, 1) * 1e-9 * RHO * max(y, FLOOR) * 1.01 + 16 * math.ulp(max(abs(v) for v in lo))
        check(step <= bound, f"step across m = 16 Y_c at Y {y}, dL {delta}: {step} against {bound}", failures)
    v2_selfcheck(failures)
    print(json.dumps({"failures": failures, "checked": "fixtures, radii, equivariance, identity, neutrality, floor; v2: prototype "
                      "vectors, R_dep, flat, step, banded window"}, indent=1))
    return 0 if not failures else 1


def case(path):
    with open(path, encoding="utf-8") as handle:
        spec = json.load(handle)
    width, height = spec["width"], spec["height"]
    if spec.get("version", 1) == 2:
        # ADR-095: detailBand version 2 (no analysis; the whole image or "rows", every column).
        first, end = spec.get("rows", [0, height])
        result = operator_v2(spec["rgb"], width, height, spec.get("texture", 0), spec.get("clarity", 0), spec.get("frame"),
                             spec.get("renderLongEdge"), (first, end))
        print(json.dumps({"rgb": result["rgb"], "L": result["L"], "Lout": result["Lout"], "delta": result["delta"],
                          "dependencyRadius": result["dependencyRadius"], "version": 2}))
        return 0
    elif spec.get("version", 1) != 1:
        print(f"detailBand version {spec['version']} is not rendered by this oracle", file=sys.stderr)
        return 2
    analysis = None
    if spec.get("analysis"):
        given = spec["analysis"]
        analysis = clarity_analysis(given["logLuminance"], given["width"], given["height"])
    result = operator(spec["rgb"], width, height, spec.get("texture", 0), spec.get("clarity", 0), spec.get("exposureEV", 0.0),
                      analysis, spec.get("frame"), spec.get("renderLongEdge"))
    first, end = spec.get("rows", [0, height])
    window = slice(first * width, end * width)
    out = {"rgb": result["rgb"][first * width * 3:end * width * 3], "L": result["L"][window], "Lout": result["Lout"][window],
           "clarityBase": result["clarityBase"][window], "midRadius": result["radius"]}
    if analysis is not None:
        out["analysis"] = {"radius": analysis["radius"], "a": analysis["a"], "b": analysis["b"]}
    print(json.dumps(out))
    return 0


def main(argv):
    if len(argv) >= 2 and argv[1] == "selfcheck":
        return selfcheck()
    if len(argv) >= 2 and argv[1] == "fixtures":
        print(json.dumps(fixtures(), indent=1, sort_keys=True))
        return 0
    if len(argv) >= 3 and argv[1] == "case":
        return case(argv[2])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
