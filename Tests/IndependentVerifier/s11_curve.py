#!/usr/bin/env python3
"""Independent Float64 oracle of S11: the curve-domain transfer TR-C, the point curves (shape-
preserving cubic Hermite), the parametric curve, the 16,384-sample lookup table and the Targeted
Adjustment Tool's tone curve mode.

Standard library only. Test-only; never shipped. It shares no code with the app: every number and
formula below is typed again from the S10-S15 operator sheets (sections 0.5, 2.1, 2.2, 2.3) and
ADR-060 item 4 (16,384 samples, never 4,096).

  s11_curve.py selftest             the operator sheet's printed fixture values (K2-K5, the
                                    parametric fixtures, the TR-C constants), PASS/FAIL each
  s11_curve.py curve <spec.json>    {"knots":[[x,y],...],"xs":[...]} -> the tangents and f(x)
                                    {"parametric":[sh,dk,lt,hl],"splits":[s1,s2,s3],"xs":[...]}
                                    -> y(x) and dy/dx
  s11_curve.py math <spec.json>     {"cases":[{"name","rgb":[r,g,b],"master","red","green","blue",
                                      "parametric","splits"}]} -> per case: rgb' (linear Rec.2020
                                    working values through TR-C, parametric, master, channel
                                    curve, inverse TR-C) and the encoded values at each stage
  s11_curve.py grid                 the build-time facts (MONO): the parametric curve's least
                                    slope over 7 split sets x 5^4 values (analytic bound 0.05);
                                    20,000 random monotone knot sets give monotone curves; 20,000
                                    random knot sets stay within the range of each interval's
                                    knots; TR-C is strictly increasing across its break
  s11_curve.py lut <spec.json>      {"master","parametric","splits","count"?,"subdivisions"?}
                                    -> the largest distance from the Float64 curve of: the master
                                    table alone (Float32 linear interpolation, as the GPU kernel);
                                    the first stage as the kernel computes it (the parametric
                                    curve analytically in Float32, then the master table); and,
                                    for the record, the rejected single table of master o
                                    parametric
  s11_curve.py lutsweep <spec.json> {"random"?:2000,"seed"?,"subdivisions"?} -> the first stage
                                    (analytic parametric in Float32, then the master table) over
                                    every sheet curve x every parametric fixture, and over
                                    `random` random master curves with random region values and
                                    splits; the largest error against the Float64 curve
  s11_curve.py tat <spec.json>      {"rgb":[r,g,b],"master":[[x,y],...],"deltaV":n} -> the sampled
                                    tone, the knot the drag moves (or inserts) and the knots after

Every mode prints one JSON object on stdout and exits 0 (selftest: 1 when a check fails), or prints
the reason on stderr and exits 2.
"""
import itertools
import json
import math
import random
import struct
import sys

sys.dont_write_bytecode = True

# --- Section 0.5: TR-C, the transfer of the curve domain ----------------------------------------
TRC_BREAK = 0.0031308                      # linear value where the toe ends
TRC_ENCODED_BREAK = 1.055 * TRC_BREAK ** (1 / 2.4) - 0.055
TRC_TOE = TRC_ENCODED_BREAK / TRC_BREAK    # k: the two pieces meet exactly (not the standard 12.92)
# --- Section 2.2: the parametric curve -----------------------------------------------------------
KAPPA = 0.475 / math.pi
DEFAULT_SPLITS = (25, 50, 75)
# --- Section 2.1: the table -----------------------------------------------------------------------
LUT_SAMPLES = 16384
LUT_BOUND = 2e-4                           # T-LUT, encoded domain
# --- Section 2.3: the targeted tool ---------------------------------------------------------------
TAT_NEAREST = 6                            # a knot within 6 units of the sampled tone is moved
TAT_POINTS_PER_UNIT = 2.0
LUMA = (0.2627, 0.6780, 0.0593)            # Rec.2020 luminance of the working space
MAX_KNOTS = 64
IDENTITY = [[0, 0], [255, 255]]


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(2)


def round_half_away(x):
    return int(math.floor(abs(x) + 0.5)) * (1 if x >= 0 else -1)


def encode(v):
    """Linear -> encoded. Negative values continue the toe; values above 1 the power branch."""
    return TRC_TOE * v if v <= TRC_BREAK else 1.055 * v ** (1 / 2.4) - 0.055


def decode(e):
    return e / TRC_TOE if e <= TRC_ENCODED_BREAK else ((e + 0.055) / 1.055) ** 2.4


# --- Point curves ---------------------------------------------------------------------------------

def knot_fault(knots):
    """Why a list is not a point curve (None when it is one)."""
    if not isinstance(knots, list) or not 2 <= len(knots) <= MAX_KNOTS:
        return "2...64 knots"
    for knot in knots:
        if not (isinstance(knot, list) and len(knot) == 2 and all(isinstance(c, int) and not isinstance(c, bool) and 0 <= c <= 255 for c in knot)):
            return "a knot is two integers in 0...255"
    if knots[0][0] != 0 or knots[-1][0] != 255:
        return "x runs from 0 to 255"
    if any(b[0] <= a[0] for a, b in zip(knots, knots[1:])):
        return "x strictly increasing"
    return None


def tangents(xs, ys):
    """Secants; end tangents the end secants; inside 0 where the secants differ in sign (or one is
    0), else their mean; then per interval in ascending order the circle limit a^2 + b^2 <= 9."""
    n = len(xs)
    d = [(ys[i + 1] - ys[i]) / (xs[i + 1] - xs[i]) for i in range(n - 1)]
    m = [0.0] * n
    m[0] = d[0]
    m[-1] = d[-1]
    for i in range(1, n - 1):
        m[i] = 0.0 if d[i - 1] * d[i] <= 0 else 0.5 * (d[i - 1] + d[i])
    for i in range(n - 1):
        if d[i] == 0:
            m[i] = 0.0
            m[i + 1] = 0.0
            continue
        a = m[i] / d[i]
        b = m[i + 1] / d[i]
        if a * a + b * b > 9:
            t = 3 / math.sqrt(a * a + b * b)
            m[i] = t * a * d[i]
            m[i + 1] = t * b * d[i]
    return m


class PointCurve:
    def __init__(self, knots):
        fault = knot_fault(knots)
        if fault:
            fail(f"not a point curve: {fault}")
        self.xs = [k[0] / 255 for k in knots]
        self.ys = [k[1] / 255 for k in knots]
        self.m = tangents(self.xs, self.ys)

    def __call__(self, x):
        xs, ys, m = self.xs, self.ys, self.m
        if x <= 0:
            return ys[0] + m[0] * x
        if x >= 1:
            return ys[-1] + m[-1] * (x - 1)
        lo, hi = 0, len(xs) - 1
        while hi - lo > 1:
            mid = (lo + hi) // 2
            if xs[mid] <= x:
                lo = mid
            else:
                hi = mid
        h = xs[lo + 1] - xs[lo]
        t = (x - xs[lo]) / h
        return ((2 * t ** 3 - 3 * t ** 2 + 1) * ys[lo] + (t ** 3 - 2 * t ** 2 + t) * h * m[lo]
                + (-2 * t ** 3 + 3 * t ** 2) * ys[lo + 1] + (t ** 3 - t ** 2) * h * m[lo + 1])


# --- The parametric curve -------------------------------------------------------------------------

def regions(splits):
    s1, s2, s3 = (s / 100 for s in splits)
    return [(0.0, (s1 + s2) / 2), (s1 / 2, (s2 + s3) / 2), ((s1 + s2) / 2, (s3 + 1) / 2), ((s2 + s3) / 2, 1.0)]


def split_fault(splits):
    if not (isinstance(splits, (list, tuple)) and len(splits) == 3 and all(isinstance(s, int) and 1 <= s <= 99 for s in splits)):
        return "three integers in 1...99"
    if not splits[0] < splits[1] < splits[2]:
        return "strictly increasing"
    return None


def parametric(x, values, splits=DEFAULT_SPLITS):
    """values = (shadows, darks, lights, highlights). Identity outside (0, 1)."""
    if x <= 0 or x >= 1:
        return x
    y = x
    for v, (lower, upper) in zip(values, regions(splits)):
        if v and lower < x < upper:
            width = upper - lower
            y += v / 100 * KAPPA * width * 0.5 * (1 - math.cos(2 * math.pi * (x - lower) / width))
    return y


def parametric_slope(x, values, splits=DEFAULT_SPLITS):
    if x <= 0 or x >= 1:
        return 1.0
    slope = 1.0
    for v, (lower, upper) in zip(values, regions(splits)):
        if v and lower < x < upper:
            slope += v / 100 * KAPPA * math.pi * math.sin(2 * math.pi * (x - lower) / (upper - lower))
    return slope


# --- toneCurve v1 ---------------------------------------------------------------------------------

class ToneCurve:
    """Per channel, in the encoded domain: parametric, then master, then the channel's own curve.
    A stage that is the identity is skipped; a channel with no stage is returned unchanged."""

    def __init__(self, master=None, red=None, green=None, blue=None, values=(0, 0, 0, 0), splits=DEFAULT_SPLITS):
        fault = split_fault(list(splits))
        if fault:
            fail(f"splits: {fault}")
        if len(values) != 4 or any(not isinstance(v, int) or abs(v) > 100 for v in values):
            fail("parametric: four integers in -100...100")
        self.knots = [master or IDENTITY, red or IDENTITY, green or IDENTITY, blue or IDENTITY]
        self.curves = [PointCurve(k) for k in self.knots]
        self.values = tuple(values)
        self.splits = tuple(splits)
        self.has_master = self.knots[0] != IDENTITY or any(self.values)
        self.has_channel = [self.knots[i] != IDENTITY for i in (1, 2, 3)]

    @property
    def is_render_identity(self):
        return not self.has_master and not any(self.has_channel)

    def master_stage(self, x):
        return self.curves[0](parametric(x, self.values, self.splits))

    def encoded(self, x, channel):
        value = x
        if self.has_master:
            value = self.master_stage(value)
        if self.has_channel[channel]:
            value = self.curves[1 + channel](value)
        return value

    def linear(self, v, channel):
        if not self.has_master and not self.has_channel[channel]:
            return v
        return decode(self.encoded(encode(v), channel))

    def apply(self, rgb):
        return [self.linear(rgb[c], c) for c in range(3)]


def tone_curve_from(spec):
    return ToneCurve(spec.get("master"), spec.get("red"), spec.get("green"), spec.get("blue"),
                     tuple(spec.get("parametric", (0, 0, 0, 0))), tuple(spec.get("splits", DEFAULT_SPLITS)))


# --- The table, as the GPU kernel reads it (Float32) -----------------------------------------------

def f32(x):
    return struct.unpack("f", struct.pack("f", x))[0]


def bake(function, count=LUT_SAMPLES):
    return [f32(function(i / (count - 1))) for i in range(count)]


def lookup(table, x):
    """Linear interpolation between two Float32 samples, in Float32 arithmetic."""
    last = f32(len(table) - 1)
    position = f32(f32(x) * last)
    index = min(math.floor(position), len(table) - 2)
    t = f32(position - index)
    return f32(table[index] + f32(f32(table[index + 1] - table[index]) * t))


def parametric_uniforms(values, splits=DEFAULT_SPLITS):
    """The kernel's per-region uniforms in Float32: (lower, upper, frequency 2 pi / width,
    amount v / 100 * kappa * width / 2); a region with v = 0 has amount 0 and is skipped."""
    rows = []
    for v, (lower, upper) in zip(values, regions(splits)):
        width = upper - lower
        rows.append((f32(lower), f32(upper), f32(2 * math.pi / width), f32(v / 100 * KAPPA * width * 0.5)))
    return rows


def parametric_kernel(x, uniforms):
    """The parametric curve as the kernel computes it (Float32, operation by operation): the
    bumps are summed first, in the order shadows, darks, lights, highlights, then added to x.
    cos is the correctly rounded value (the kernels are compiled without fast math; Metal's
    precise cos is within 4 ulp, far below the bound)."""
    x = f32(x)
    if x <= 0 or x >= 1:
        return x
    delta = 0.0
    for lower, upper, frequency, amount in uniforms:
        if amount != 0 and lower < x < upper:
            angle = f32(frequency * f32(x - lower))
            delta = f32(delta + f32(amount * f32(1 - f32(math.cos(angle)))))
    return f32(x + delta)


def first_stage_error(curve, count=LUT_SAMPLES, subdivisions=7, jitter=None):
    """The first stage as the kernel evaluates it, lookup(master table, parametric_kernel(x)),
    against the Float64 master(parametric(x)) at the same Float32 x: `subdivisions` points inside
    each table interval, or with `jitter` (a random.Random) one random point per interval."""
    has_master = curve.knots[0] != IDENTITY
    table = bake(curve.curves[0], count) if has_master else None
    uniforms = parametric_uniforms(curve.values, curve.splits)
    worst, at = 0.0, 0.0
    last = count - 1
    for i in range(last):
        steps = [jitter.random()] if jitter else [s / (subdivisions + 1) for s in range(subdivisions + 1)]
        for s in steps:
            x = f32((i + s) / last)
            y = parametric_kernel(x, uniforms) if any(curve.values) else x
            got = lookup(table, y) if has_master else y
            error = abs(got - curve.master_stage(x))
            if error > worst:
                worst, at = error, x
    return worst, at


def table_error(function, count=LUT_SAMPLES, subdivisions=7):
    """The largest |table(x) - f(x)| over the samples and `subdivisions` points inside each interval."""
    table = bake(function, count)
    worst = 0.0
    at = 0.0
    for i in range(count - 1):
        for s in range(subdivisions + 1):
            x = (i + s / (subdivisions + 1)) / (count - 1)
            error = abs(lookup(table, x) - function(f32(x)))
            if error > worst:
                worst, at = error, x
    return worst, at


# --- Targeted Adjustment Tool, tone curve mode (section 2.3) ---------------------------------------

def tat_sample_x(rgb):
    y = sum(w * c for w, c in zip(LUMA, rgb))
    return min(1.0, max(0.0, encode(y)))


def tat_target(sample_x, master):
    """-> (knots at mouse-down, index of the knot the drag moves, inserted?)."""
    curve = PointCurve(master)
    xi = round_half_away(255 * sample_x)
    nearest = min(range(len(master)), key=lambda i: (abs(master[i][0] - xi), i))
    if abs(master[nearest][0] - xi) <= TAT_NEAREST or len(master) >= MAX_KNOTS:
        return [list(k) for k in master], nearest, False
    y = max(0, min(255, round_half_away(255 * curve(sample_x))))
    knots = sorted([list(k) for k in master] + [[xi, y]])
    return knots, knots.index([xi, y]), True


def tat_delta(dy_points, fine=False):
    """Up raises; Shift is one tenth."""
    return round_half_away(-dy_points / TAT_POINTS_PER_UNIT * (0.1 if fine else 1.0))


def tat_knots(rgb, master, delta_v):
    """The master curve after a drag of delta_v units (unchanged when delta_v is 0: an inserted knot is dropped)."""
    start, index, inserted = tat_target(tat_sample_x(rgb), master)
    y = max(0, min(255, start[index][1] + delta_v))
    if y == start[index][1]:
        return [list(k) for k in master], index, inserted, start
    after = [list(k) for k in start]
    after[index][1] = y
    return after, index, inserted, start


# --- Modes ------------------------------------------------------------------------------------------

K2 = [[0, 0], [64, 40], [192, 215], [255, 255]]
K3 = [[0, 255], [255, 0]]
K4 = [[0, 0], [128, 255], [255, 0]]
K5 = [[0, 10], [40, 36], [128, 130], [200, 212], [255, 245]]
X1 = [[0, 0], [127, 0], [128, 255], [255, 255]]


def selftest():
    rows = []
    ok = True

    def check(name, got, expected, tolerance):
        nonlocal ok
        passed = abs(got - expected) <= tolerance
        ok = ok and passed
        rows.append({"name": name, "got": got, "expected": expected, "tolerance": tolerance, "pass": passed})

    # 0.5 TR-C.
    check("TR-C toe slope k", TRC_TOE, 12.919990891366, 5e-13)
    check("TR-C encoded break", TRC_ENCODED_BREAK, 0.040449907483, 5e-13)
    check("TR-C pieces meet at the break", TRC_TOE * TRC_BREAK, 1.055 * TRC_BREAK ** (1 / 2.4) - 0.055, 1e-17)
    check("the standard 12.92 would fold by 2.9e-8", 12.92 * TRC_BREAK - TRC_ENCODED_BREAK, 2.9e-8, 5e-10)
    check("E(0)", encode(0.0), 0.0, 0.0)
    check("E(1)", encode(1.0), 1.0, 1e-15)
    check("E(-0.01) continues the toe", encode(-0.01), -0.01 * TRC_TOE, 1e-17)
    worst = max(abs(decode(encode(v)) - v) / max(abs(v), 1e-6) for v in [i / 997 * 1.4 - 0.2 for i in range(998)])
    check("round trip on [-0.2, 1.2] (relative)", worst, 0.0, 5e-15)

    # 2.1 K2.
    k2 = PointCurve(K2)
    for got, expected in zip(k2.m, (0.625, 0.99609375, 1.001054067, 0.634920635)):
        check("K2 tangent", got, expected, 5e-10)
    for x, expected in ((0.25, 0.155889019), (0.5, 0.496646660), (0.75, 0.840174038), (-0.1, -0.0625), (1.25, 1.158730159)):
        check(f"K2 f({x})", k2(x), expected, 5e-10)
    # K3: the inverted line.
    k3 = PointCurve(K3)
    for x in (0.0, 0.1, 0.5, 0.9, 1.0):
        check(f"K3 f({x}) = 1 - x", k3(x), 1 - x, 1e-15)
    check("K3 f(1.25)", k3(1.25), -0.25, 1e-15)
    # K4: the non-monotone peak.
    k4 = PointCurve(K4)
    check("K4 tangent at the peak", k4.m[1], 0.0, 0.0)
    for x, expected in ((0.25, 0.622556694), (0.5, 0.999969542), (0.75, 0.627458685)):
        check(f"K4 f({x})", k4(x), expected, 5e-10)
    check("K4 never exceeds 1 (excess over 1 on a 4,001-point grid)", max(0.0, max(k4(i / 4000) for i in range(4001)) - 1.0), 0.0, 1e-15)
    # K5: film-like.
    k5 = PointCurve(K5)
    for x, expected in ((0.0, 0.039215686), (0.5, 0.507638596), (1.0, 0.960784314), (-0.1, -0.025784314)):
        check(f"K5 f({x})", k5(x), expected, 5e-10)
    # K1: the identity has no node.
    check("K1 identity is a render identity", 1.0 if ToneCurve().is_render_identity else 0.0, 1.0, 0.0)
    check("moved splits alone are a render identity", 1.0 if ToneCurve(splits=(20, 40, 60)).is_render_identity else 0.0, 1.0, 0.0)

    # 2.2 The parametric curve (defaults 25 / 50 / 75).
    for x, expected in ((0.125, 0.167524211), (0.1875, 0.244198948), (0.25, 0.292524211), (0.5, 0.5)):
        check(f"Shadows +100 y({x})", parametric(x, (100, 0, 0, 0)), expected, 5e-10)
    for x, expected in ((0.75, 0.707475789), (0.875, 0.832475789)):
        check(f"Highlights -100 y({x})", parametric(x, (0, 0, 0, -100)), expected, 5e-10)
    check("mixed (30, -20, 10, 40) y(0.5)", parametric(0.5, (30, -20, 10, 40)), 0.49622007, 5e-9)
    check("mixed (30, -20, 10, 40) y(0.875)", parametric(0.875, (30, -20, 10, 40)), 0.892009685, 5e-10)
    check("peak lift of Shadows +100 at 0.1875", parametric(0.1875, (100, 0, 0, 0)) - 0.1875, 0.0567, 5e-5)
    check("peak lift of Darks +100 at 0.375", parametric(0.375, (0, 100, 0, 0)) - 0.375, 0.0756, 5e-5)
    for values in ((100, 100, 100, 100), (-100, -100, -100, -100), (30, -20, 10, 40)):
        check(f"y(0) {values}", parametric(0.0, values), 0.0, 0.0)
        check(f"y(1) {values}", parametric(1.0, values), 1.0, 0.0)

    # 2.1 Evaluation: the 16,384-sample table against the Float64 curve.
    x1 = PointCurve(X1)
    worst16, _ = table_error(x1, LUT_SAMPLES)
    worst4, _ = table_error(x1, 4096)
    check("16,384 samples, knots one unit apart: within 2e-4", worst16, 1.75e-4, 5e-6)
    check("4,096 samples, knots one unit apart: 2.54e-3 (not used)", worst4, 2.54e-3, 5e-5)
    check("16,384 samples, K5: far below the bound", table_error(k5, LUT_SAMPLES, 3)[0], 0.0, 5e-7)

    # 2.3 The targeted tool.
    gray = (0.18, 0.18, 0.18)
    check("TAT sample of gray 0.18", tat_sample_x(gray), 1.055 * 0.18 ** (1 / 2.4) - 0.055, 1e-15)
    after, index, inserted, start = tat_knots(gray, IDENTITY, -20)
    xi = round_half_away(255 * tat_sample_x(gray))
    check("TAT on the identity inserts a knot", 1.0 if inserted else 0.0, 1.0, 0.0)
    check("TAT inserted knot x", start[index][0], xi, 0)
    check("TAT inserted knot starts on the curve", start[index][1], xi, 0)
    check("TAT -20 lowers it by 20", after[index][1], xi - 20, 0)
    near = [[0, 0], [xi + 4, 140], [255, 255]]
    after, index, inserted, _ = tat_knots(gray, near, 10)
    check("TAT moves a knot within 6 units", 0.0 if inserted else 1.0, 1.0, 0.0)
    check("TAT moved knot keeps its x", after[index][0], xi + 4, 0)
    check("TAT moved knot y", after[index][1], 150, 0)
    unchanged, _, _, _ = tat_knots(gray, IDENTITY, 0)
    check("TAT with no movement leaves the curve", 1.0 if unchanged == IDENTITY else 0.0, 1.0, 0.0)
    check("TAT delta: 40 pt up", tat_delta(-40), 20, 0)
    check("TAT delta: 40 pt up with Shift", tat_delta(-40, fine=True), 2, 0)
    print(json.dumps({"result": "PASS" if ok else "FAIL", "checks": rows}, sort_keys=True))
    return 0 if ok else 1


def load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as error:
        fail(f"cannot read the spec: {error}")


def curve_mode(spec):
    xs = [float(x) for x in spec.get("xs", [])]
    if "knots" in spec:
        curve = PointCurve(spec["knots"])
        print(json.dumps({"tangents": curve.m, "values": [curve(x) for x in xs]}, sort_keys=True))
        return 0
    values = tuple(spec.get("parametric", (0, 0, 0, 0)))
    splits = tuple(spec.get("splits", DEFAULT_SPLITS))
    if split_fault(list(splits)):
        fail(f"splits: {split_fault(list(splits))}")
    print(json.dumps({"values": [parametric(x, values, splits) for x in xs],
                      "slopes": [parametric_slope(x, values, splits) for x in xs]}, sort_keys=True))
    return 0


def math_mode(spec):
    results = []
    for case in spec.get("cases", []):
        curve = tone_curve_from(case)
        rgb = [float(c) for c in case["rgb"]]
        encoded = [encode(c) for c in rgb]
        results.append({
            "name": case.get("name", ""), "rgb": curve.apply(rgb), "encodedIn": encoded,
            "encodedOut": [curve.encoded(encoded[c], c) for c in range(3)], "renderIdentity": curve.is_render_identity,
        })
    print(json.dumps({"cases": results}, sort_keys=True))
    return 0


def grid_mode():
    # The parametric curve: 7 split sets x 5^4 values, the slope on a fine grid.
    split_sets = [(25, 50, 75), (1, 2, 3), (97, 98, 99), (1, 50, 99), (10, 15, 20), (40, 50, 60), (5, 90, 95)]
    least = (float("inf"), None, None, None)
    greatest = (float("-inf"), None, None, None)
    for splits in split_sets:
        for values in itertools.product((-100, -50, 0, 50, 100), repeat=4):
            for step in range(1, 2000):
                x = step / 2000
                slope = parametric_slope(x, values, splits)
                if slope < least[0]:
                    least = (slope, list(values), list(splits), x)
                if slope > greatest[0]:
                    greatest = (slope, list(values), list(splits), x)
    # The point curves: random monotone knot sets stay monotone; random knot sets stay within
    # the range of each interval's knots.
    rng = random.Random(0x5117)
    samples = 97

    def random_knots(monotone):
        count = rng.randint(2, 12)
        xs = [0] + sorted(rng.sample(range(1, 255), count - 2)) + [255]
        ys = [rng.randint(0, 255) for _ in range(count)]
        if monotone:
            ys.sort(reverse=rng.random() < 0.2)
        return [[x, y] for x, y in zip(xs, ys)]

    violations = 0
    for _ in range(20000):
        knots = random_knots(True)
        curve = PointCurve(knots)
        direction = 1 if knots[-1][1] >= knots[0][1] else -1
        previous = curve(0.0)
        for step in range(1, samples):
            value = curve(step / (samples - 1))
            if (value - previous) * direction < -1e-12:
                violations += 1
                break
            previous = value
    overshoots = 0
    for _ in range(20000):
        knots = random_knots(False)
        curve = PointCurve(knots)
        bad = False
        for (x0, y0), (x1, y1) in zip(knots, knots[1:]):
            lower, upper = min(y0, y1) / 255, max(y0, y1) / 255
            for step in range(9):
                value = curve((x0 + (x1 - x0) * step / 8) / 255)
                if value < lower - 1e-12 or value > upper + 1e-12:
                    bad = True
        overshoots += bad
    # TR-C: strictly increasing on [-0.2, 1.2] at a 1e-5 step (the sheet used 1e-6).
    folds = 0
    previous = encode(-0.2)
    for step in range(1, 140001):
        value = encode(-0.2 + step * 1e-5)
        folds += value <= previous
        previous = value
    print(json.dumps({
        "parametricMinimumSlope": {"slope": least[0], "values": least[1], "splits": least[2], "x": least[3]},
        "parametricMaximumSlope": {"slope": greatest[0], "values": greatest[1], "splits": greatest[2], "x": greatest[3]},
        "parametricCombinations": len(split_sets) * 625,
        "monotoneKnotSets": 20000, "monotoneViolations": violations,
        "randomKnotSets": 20000, "intervalRangeViolations": overshoots,
        "transferFolds": folds,
        "thresholds": {"parametricMinimum": 0.05},
    }, sort_keys=True))
    return 0


def lut_mode(spec):
    count = int(spec.get("count", LUT_SAMPLES))
    subdivisions = int(spec.get("subdivisions", 7))
    curve = tone_curve_from(spec)
    master_error, master_at = table_error(curve.curves[0], count, subdivisions)
    stage_error, stage_at = first_stage_error(curve, count, subdivisions)
    composed_error, composed_at = table_error(curve.master_stage, count, subdivisions)
    print(json.dumps({
        "count": count, "bound": LUT_BOUND, "masterAlone": {"error": master_error, "x": master_at},
        "parametricThenMasterTable": {"error": stage_error, "x": stage_at},
        "composedTableRejected": {"error": composed_error, "x": composed_at},
    }, sort_keys=True))
    return 0


SHEET_CURVES = {"identity": IDENTITY, "K2": K2, "K3": K3, "K4": K4, "K5": K5, "X1": X1}
PARAMETRIC_FIXTURES = [((100, 0, 0, 0), DEFAULT_SPLITS), ((0, 0, 0, -100), DEFAULT_SPLITS), ((30, -20, 10, 40), DEFAULT_SPLITS),
                       ((-100, -100, 100, -100), DEFAULT_SPLITS), ((100, -100, 100, -100), (10, 15, 20)),
                       ((-100, 100, -100, 100), (1, 2, 3)), ((100, 100, 100, 100), (97, 98, 99))]


def random_case(rng):
    count = rng.randint(2, 12)
    xs = [0] + sorted(rng.sample(range(1, 255), count - 2)) + [255]
    if rng.random() < 0.1:
        # A one-unit step somewhere (the steepest interval a list can hold).
        x = rng.randint(1, 253)
        knots = [[0, 0], [x, 0], [x + 1, 255], [255, 255]]
    else:
        knots = [[x, rng.randint(0, 255)] for x in xs]
    values = tuple(rng.choice((-100, 100, rng.randint(-100, 100), 0)) for _ in range(4))
    if not any(values):
        values = (0, 0, rng.choice((-100, 100)), 0)
    splits = tuple(sorted(rng.sample(range(1, 100), 3)))
    return knots, values, splits


def lutsweep_mode(spec):
    subdivisions = int(spec.get("subdivisions", 7))
    count = int(spec.get("random", 2000))
    rng = random.Random(int(spec.get("seed", 0x5117_0009)))
    sheet = []
    for name, knots in SHEET_CURVES.items():
        for values, splits in PARAMETRIC_FIXTURES:
            error, at = first_stage_error(ToneCurve(knots, values=values, splits=splits), LUT_SAMPLES, subdivisions)
            sheet.append({"master": name, "parametric": list(values), "splits": list(splits), "error": error, "x": at})
    worst = {"error": 0.0}
    for index in range(count):
        knots, values, splits = random_case(rng)
        error, at = first_stage_error(ToneCurve(knots, values=values, splits=splits), LUT_SAMPLES, jitter=rng)
        if error > worst["error"]:
            worst = {"error": error, "x": at, "case": index, "master": knots, "parametric": list(values), "splits": list(splits)}
    sheet_worst = max(sheet, key=lambda row: row["error"])
    print(json.dumps({
        "bound": LUT_BOUND, "sheetCombinations": len(sheet), "sheetWorst": sheet_worst, "sheet": sheet,
        "randomCurves": count, "randomWorst": worst,
        "pass": sheet_worst["error"] <= LUT_BOUND and worst["error"] <= LUT_BOUND,
    }, sort_keys=True))
    return 0


def tat_mode(spec):
    rgb = [float(c) for c in spec["rgb"]]
    master = spec.get("master", IDENTITY)
    after, index, inserted, start = tat_knots(rgb, master, int(spec.get("deltaV", 0)))
    sample_x = tat_sample_x(rgb)
    print(json.dumps({"sampleX": sample_x, "targetX": round_half_away(255 * sample_x), "index": index, "inserted": inserted,
                      "start": start, "knots": after}, sort_keys=True))
    return 0


def main():
    arguments = sys.argv[1:]
    if not arguments:
        fail("usage: s11_curve.py selftest | grid | (curve|math|lut|lutsweep|tat) <spec.json>")
    mode = arguments[0]
    if mode == "selftest":
        return selftest()
    if mode == "grid":
        return grid_mode()
    modes = {"curve": curve_mode, "math": math_mode, "lut": lut_mode, "lutsweep": lutsweep_mode, "tat": tat_mode}
    if mode in modes and len(arguments) == 2:
        return modes[mode](load(arguments[1]))
    fail(f"unknown mode or arguments: {' '.join(arguments)}")


if __name__ == "__main__":
    sys.exit(main())
