#!/usr/bin/env python3
"""The independent oracle of S17d (OP-DEFRINGE-1 v1, purple and green Defringe; a CANDIDATE operator).

Standard library only, Float64. Written from the S17 brief section 11 and the S10-S15 operator sheet
sections 0.2 and 0.4 (the pinned Oklab); it does NOT read the Swift code. It shares only the specification:

  domain    extended linear Rec.2020 -> pinned Oklab: LMS = M1 rgb (rows below), LMS' = signed cube root,
            Lab = M2 LMS'; hue h = atan2(b, a) in degrees [0, 360), chroma C = hypot(a, b)
  planes    J = cbrt(Y), Y = 0.2627 R + 0.6780 G + 0.0593 B;
            g = 0.5 sqrt((J[x+1] - J[x-1])^2 + (J[y+1] - J[y-1])^2), neighbours mirrored at the image border
            (half-sample mirror: -1 -> 0, n -> n - 1);
            M = max of g over the (2r + 1)^2 window clipped to the image, r = max(1, round(3 s)) render pixels
            (s = render pixels per source pixel; half away from zero)
  weights   w_e = S((M - 0.04) / 0.06), w_c = S((C - 0.02) / 0.04), S(t) = t^2 (3 - 2t) on clamped t;
            w_h = a trapezoid: 1 inside the colour's window [base + lo, base + hi] degrees (purple base 250,
            green base 90), falling linearly to 0 over 8 degrees OUTSIDE the window
  equation  k = (purpleAmount / 20) w_h,purple w_e w_c + (greenAmount / 20) w_h,green w_e w_c (at most 1);
            C' = C (1 - k) at constant Oklab L and hue; a pixel with k = 0 is returned unchanged, bit for bit
  halo      r + 1
  view      the Option diagnostic of a colour is w_h w_e w_c of that colour (display gray, independent of the amounts)
  sampler   a click on a colour of hue h sets that colour's window to round(h - base) +/- 10 (cut at 0 and 100)
            and its amount to 5 if it was 0; a hue outside both ranges (purple 250...350, green 90...190) or a
            chroma below 0.02 sets nothing

This oracle does not decide whether the candidate is accepted (experiment E-DF does); it checks that an
implementation computes the candidate as specified, and that the specified formula meets the brief's tests
DF-2 ... DF-5 on the brief's synthetic cases.

Commands:
  s17d_defringe_oracle.py selftest      the pinned Oklab, the weights, DF-1 ... DF-5 on the oracle itself, the sampler
  s17d_defringe_oracle.py fixtures      prints Tests/Fixtures/s17d/defringe-oracle.json
  s17d_defringe_oracle.py compare-exports --off OFF.tif --on ON.tif --params '{"purpleAmount":20,...}'
        [--tolerance 8] [--step 1] [--region x,y,w,h]
        two 16-bit sRGB TIFF exports of one photo, Defringe off and on: the oracle applied to the OFF export must
        give the ON export within the tolerance (16-bit code values) on every pixel whose (2r + 3)^2
        neighbourhood is unclipped in the OFF export, and every pixel the oracle does not treat must have exactly
        the OFF export's code values; also reports how much the fringe chroma dropped
Exit status: 0 PASS, 1 FAIL, 2 usage error, 3 NOT RUN (compare-exports found nothing it can compare).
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

# Operator sheet 0.4 (pinned, row-normalized).
M1 = ((0.6167557879, 0.3601984021, 0.0230458100),
      (0.2651330603, 0.6358393714, 0.0990275683),
      (0.1001026313, 0.2039065205, 0.6959908482))
M2 = ((0.2104542553, 0.7936177850, -0.0040720468),
      (1.9779984951, -2.4285922050, 0.4505937099),
      (0.0259040371, 0.7827717289, -0.8086757660))
LUMA = (0.2627, 0.6780, 0.0593)
SOURCE_RADIUS = 3
EDGE_START, EDGE_SPAN = 0.04, 0.06
CHROMA_START, CHROMA_SPAN = 0.02, 0.04
HUE_FEATHER = 8.0
AMOUNT_SCALE = 20.0
HUE_BASE = {"purple": 250, "green": 90}
DEFAULTS = {"purpleAmount": 0, "purpleHueLo": 30, "purpleHueHi": 70, "greenAmount": 0, "greenHueLo": 40, "greenHueHi": 60}
SAMPLE_HALF_WIDTH = 10
SAMPLE_AMOUNT_WHEN_ZERO = 5
# Linear sRGB -> linear Rec.2020 (ITU-R BT.2087), for the brief's indicative sRGB colours only.
SRGB_TO_REC2020 = ((0.6274038959, 0.3292830384, 0.0433130657),
                   (0.0690972894, 0.9195403951, 0.0113623156),
                   (0.0163914389, 0.0880133079, 0.8955952532))
REC2020_TO_SRGB = None  # filled below (the inverse)


def _cbrt_portable(value):
    """The signed cube root on Pythons before 3.11 (the hooks run /usr/bin/python3 3.9): a power, then one Newton step,
    as s13_detail.cbrt_exact. Fixtures are generated with math.cbrt; the self-test's bounds hold for both."""
    if value == 0:
        return 0.0
    root = math.copysign(abs(value) ** (1.0 / 3.0), value)
    return root - (root * root * root - value) / (3.0 * root * root)


def _cbrt_libm():
    """The C library's cbrt through ctypes: the function Python 3.11+'s math.cbrt calls, so a Python without
    math.cbrt (/usr/bin/python3 3.9, the hooks' interpreter) generates the committed fixture byte for byte (lease 12:
    the portable root differed in the last digit and failed the S17d self-check's fixture comparison). None when
    ctypes cannot load it."""
    try:
        import ctypes
        function = ctypes.CDLL(None).cbrt
        function.restype = ctypes.c_double
        function.argtypes = [ctypes.c_double]
        return lambda value: float(function(value))
    except (OSError, AttributeError, ImportError):
        return None


cbrt = getattr(math, "cbrt", None) or _cbrt_libm() or _cbrt_portable


def mul(m, v):
    return tuple(m[i][0] * v[0] + m[i][1] * v[1] + m[i][2] * v[2] for i in range(3))


def invert(m):
    """Gauss-Jordan with partial pivoting (not the adjugate formula the app uses)."""
    a = [list(row) + [1.0 if i == j else 0.0 for j in range(3)] for i, row in enumerate(m)]
    for col in range(3):
        pivot = max(range(col, 3), key=lambda r: abs(a[r][col]))
        a[col], a[pivot] = a[pivot], a[col]
        scale = a[col][col]
        a[col] = [value / scale for value in a[col]]
        for row in range(3):
            if row != col:
                factor = a[row][col]
                a[row] = [x - factor * y for x, y in zip(a[row], a[col])]
    return tuple(tuple(row[3:]) for row in a)


M1_INVERSE = invert(M1)
M2_INVERSE = invert(M2)
REC2020_TO_SRGB = invert(SRGB_TO_REC2020)


def oklab(rgb):
    lms = mul(M1, rgb)
    return mul(M2, tuple(cbrt(v) for v in lms))


def oklab_inverse(lab):
    root = mul(M2_INVERSE, lab)
    return mul(M1_INVERSE, tuple(v * v * v for v in root))


def hue_of(lab):
    h = math.degrees(math.atan2(lab[2], lab[1]))
    if h < 0:
        h += 360.0
    if h >= 360.0:
        h -= 360.0
    return h


def chroma_of(lab):
    return math.sqrt(lab[1] * lab[1] + lab[2] * lab[2])


def smooth(t):
    x = min(max(t, 0.0), 1.0)
    return x * x * (3.0 - 2.0 * x)


def hue_weight(h, lo, hi):
    outside = max(lo - h, h - hi, 0.0)
    return min(max(1.0 - outside / HUE_FEATHER, 0.0), 1.0)


def window_degrees(params, color):
    base = HUE_BASE[color]
    return float(base + params[color + "HueLo"]), float(base + params[color + "HueHi"])


def render_radius(scale):
    scaled = SOURCE_RADIUS * scale
    return max(1, int(math.floor(scaled + 0.5)))  # half away from zero for a positive number


def mirror(i, n):
    while i < 0 or i >= n:
        i = -1 - i if i < 0 else 2 * n - 1 - i
    return i


def srgb_decode(v):
    return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4


def srgb_encode(v):
    return 12.92 * v if v <= 0.0031308 else 1.055 * v ** (1 / 2.4) - 0.055


def rec2020_from_srgb(encoded):
    return mul(SRGB_TO_REC2020, tuple(srgb_decode(c) for c in encoded))


def defringe(pixels, width, height, params, scale=1.0, rows=None, window_first=0, window_rows=None):
    """The operator on an image given as a list of (r, g, b) rows-major. Returns per output pixel
    (M, purple field, green field, k, (r, g, b)). With `rows` (a range of IMAGE rows) and a window
    (`pixels` then holds only image rows window_first ... window_first + window_rows - 1), only those rows are
    computed and every read outside the window raises: a band with too little halo cannot pass silently."""
    radius = render_radius(scale)
    window_rows = height if window_rows is None else window_rows
    rows = range(height) if rows is None else rows

    def at(x, y):
        yy = mirror(y, height)
        if not window_first <= yy < window_first + window_rows:
            raise IndexError(f"row {yy} is outside the window (missing halo)")
        return pixels[(yy - window_first) * width + mirror(x, width)]

    root_cache = {}

    def root(x, y):
        key = (mirror(x, width), mirror(y, height))
        if key not in root_cache:
            r, g, b = at(*key)
            root_cache[key] = cbrt(LUMA[0] * r + LUMA[1] * g + LUMA[2] * b)
        return root_cache[key]

    edge_cache = {}

    def edge(x, y):
        if (x, y) not in edge_cache:
            dx = root(x + 1, y) - root(x - 1, y)
            dy = root(x, y + 1) - root(x, y - 1)
            edge_cache[(x, y)] = 0.5 * math.sqrt(dx * dx + dy * dy)
        return edge_cache[(x, y)]

    purple_lo, purple_hi = window_degrees(params, "purple")
    green_lo, green_hi = window_degrees(params, "green")
    purple_strength = params["purpleAmount"] / AMOUNT_SCALE
    green_strength = params["greenAmount"] / AMOUNT_SCALE
    out = []
    for y in rows:
        for x in range(width):
            maximum = max(edge(i, j)
                          for j in range(max(0, y - radius), min(height - 1, y + radius) + 1)
                          for i in range(max(0, x - radius), min(width - 1, x + radius) + 1))
            rgb = at(x, y)
            lab = oklab(rgb)
            chroma, hue = chroma_of(lab), hue_of(lab)
            common = smooth((maximum - EDGE_START) / EDGE_SPAN) * smooth((chroma - CHROMA_START) / CHROMA_SPAN)
            purple = hue_weight(hue, purple_lo, purple_hi) * common
            green = hue_weight(hue, green_lo, green_hi) * common
            k = min(purple_strength * purple + green_strength * green, 1.0)
            result = rgb if not k > 0 else oklab_inverse((lab[0], lab[1] * (1 - k), lab[2] * (1 - k)))
            out.append((maximum, purple, green, k, tuple(result)))
    return out


def sample_window(hue, chroma, params):
    """The fringe eyedropper: ("window", color, amount, lo, hi), ("neutral",) or ("notAFringeColor",)."""
    if not (math.isfinite(hue) and math.isfinite(chroma)) or chroma < CHROMA_START:
        return ("neutral",)
    for color in ("purple", "green"):
        offset = hue - HUE_BASE[color]
        if 0 <= offset <= 100:
            centre = int(math.floor(offset + 0.5))
            amount = params[color + "Amount"]
            return ("window", color, SAMPLE_AMOUNT_WHEN_ZERO if amount == 0 else amount,
                    max(0, centre - SAMPLE_HALF_WIDTH), min(100, centre + SAMPLE_HALF_WIDTH))
    return ("notAFringeColor",)


# ---------------------------------------------------------------------------------------------
# The brief's synthetic cases (project-made; no photo).

INDICATIVE_SRGB = {
    "purpleFringe": (0.55, 0.25, 0.85), "blueViolet": (0.35, 0.3, 0.9), "greenFringe": (0.45, 0.8, 0.25),
    "skin": (0.85, 0.65, 0.55), "skyBlue": (0.45, 0.65, 0.95), "magenta": (0.8, 0.2, 0.7), "yellowGreen": (0.7, 0.85, 0.2),
    "cyanGreen": (0.2, 0.8, 0.6),
}
COLORS = {name: rec2020_from_srgb(value) for name, value in INDICATIVE_SRGB.items()}
COLORS.update(black=(0.0, 0.0, 0.0), white=(1.0, 1.0, 1.0), gray=(0.18, 0.18, 0.18))


def columns_image(columns, height):
    """An image constant in y: `columns` is a list of (colour name, count)."""
    row = [COLORS[name] for name, count in columns for _ in range(count)]
    return row * height, len(row), height


def lcg(seed, count):
    state, values = seed, []
    for _ in range(count):
        state = (state * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF
        values.append(((state >> 11) & ((1 << 53) - 1)) / float(1 << 53))
    return values


def random_image(seed, width, height, base=(0.0, 0.0, 0.0), amplitude=1.0):
    """Pixels base + amplitude * u, u from the 64-bit LCG (three values per pixel, row-major)."""
    values = lcg(seed, width * height * 3)
    return [tuple(base[c] + amplitude * values[i * 3 + c] for c in range(3)) for i in range(width * height)], width, height


CASES = {
    # DF-2: a purple fringe between black and white.
    "fringe": {"columns": [("black", 10), ("purpleFringe", 3), ("white", 11)], "height": 9,
               "params": dict(DEFAULTS, purpleAmount=20), "scale": 1.0},
    # A green fringe, the same way.
    "fringeGreen": {"columns": [("black", 10), ("greenFringe", 3), ("white", 11)], "height": 9,
                    "params": dict(DEFAULTS, greenAmount=20), "scale": 1.0},
    # DF-3: a purple object 24 px wide on mid gray: its interior is far from every edge.
    "object": {"columns": [("gray", 8), ("purpleFringe", 24), ("gray", 8)], "height": 9,
               "params": dict(DEFAULTS, purpleAmount=20, greenAmount=20), "scale": 1.0},
    # The same object on white: the interior is still untouched, while the object's own outline, a strong
    # edge, is treated like a fringe (reported; E-DF judges it).
    "objectOnWhite": {"columns": [("white", 8), ("purpleFringe", 24), ("white", 8)], "height": 9,
                      "params": dict(DEFAULTS, purpleAmount=20, greenAmount=20), "scale": 1.0},
    # DF-4: skin and sky right at black/white edges, both amounts at 20.
    "protected": {"columns": [("black", 6), ("skin", 6), ("white", 6), ("black", 6), ("skyBlue", 6), ("white", 6)], "height": 9,
                  "params": dict(DEFAULTS, purpleAmount=20, greenAmount=20), "scale": 1.0},
    # Amount 10: half of the selected chroma.
    "fringeHalf": {"columns": [("black", 10), ("purpleFringe", 3), ("white", 11)], "height": 9,
                   "params": dict(DEFAULTS, purpleAmount=10), "scale": 1.0},
}
RANDOM_CASES = {
    # Strong edges everywhere: every hue weight and both feathers.
    "randomStrong": {"seed": 0x17D0, "width": 14, "height": 10, "base": (0.0, 0.0, 0.0), "amplitude": 1.0,
                     "params": dict(DEFAULTS, purpleAmount=13, purpleHueLo=20, purpleHueHi=80, greenAmount=7, greenHueLo=10, greenHueHi=90),
                     "scale": 1.0},
    # The same image at a fit scale (r = 1).
    "randomFit": {"seed": 0x17D0, "width": 14, "height": 10, "base": (0.0, 0.0, 0.0), "amplitude": 1.0,
                  "params": dict(DEFAULTS, purpleAmount=13, purpleHueLo=20, purpleHueHi=80, greenAmount=7, greenHueLo=10, greenHueHi=90),
                  "scale": 2560.0 / 6960.0},
    # Weak edges around a purple base: partial edge confidence (r = 2 at scale 0.5).
    "randomSoft": {"seed": 0x50F7, "width": 13, "height": 11, "base": (0.22, 0.10, 0.42), "amplitude": 0.2,
                   "params": dict(DEFAULTS, purpleAmount=20, purpleHueLo=0, purpleHueHi=100, greenAmount=20, greenHueLo=0, greenHueHi=100),
                   "scale": 0.5},
}


def case_image(name):
    if name in CASES:
        spec = CASES[name]
        return columns_image(spec["columns"], spec["height"]) + (spec,)
    spec = RANDOM_CASES[name]
    return random_image(spec["seed"], spec["width"], spec["height"], spec["base"], spec["amplitude"]) + (spec,)


def run_case(name):
    pixels, width, height, spec = case_image(name)
    return pixels, width, height, spec, defringe(pixels, width, height, spec["params"], spec["scale"])


# ---------------------------------------------------------------------------------------------
# Self-test

def selftest():
    assertions = []

    def check(identifier, ok, detail=None):
        assertions.append({"id": identifier, "result": "PASS" if ok else "FAIL", "detail": detail})

    # T-OK: the pinned Oklab (operator sheet 0.4 and the sheet 1.1 fixture, chk:c14_recheck).
    gray = oklab((0.18, 0.18, 0.18))
    check("T-OK-neutral", abs(gray[1]) <= 1e-12 and abs(gray[2]) <= 1e-12, {"a": gray[1], "b": gray[2]})
    lab = oklab((0.30, 0.18, 0.06))
    check("T-OK-sheet-fixture", abs(hue_of(lab) - 64.0816) <= 5e-4 and abs(chroma_of(lab) - 0.098251) <= 5e-6,
          {"hue": hue_of(lab), "chroma": chroma_of(lab), "sheet": [64.0816, 0.098251]})
    worst = 0.0
    for rgb in [(0.3, 0.18, 0.06), (0.05, 0.2, 0.4), (1.0, 1.0, 1.0), (2.5, 0.1, -0.02), COLORS["purpleFringe"]]:
        back = oklab_inverse(oklab(rgb))
        worst = max(worst, max(abs(a - b) for a, b in zip(rgb, back)))
    check("T-OK-round-trip", worst <= 1e-12, {"worst": worst})

    # Weights.
    check("W-smooth", smooth(-1) == 0 and smooth(2) == 1 and smooth(0.5) == 0.5 and abs(smooth(0.25) - 0.15625) < 1e-15)
    check("W-hue-trapezoid", hue_weight(300, 280, 320) == 1 and hue_weight(280, 280, 320) == 1 and hue_weight(320, 280, 320) == 1
          and hue_weight(276, 280, 320) == 0.5 and hue_weight(324, 280, 320) == 0.5 and hue_weight(272, 280, 320) == 0
          and hue_weight(328, 280, 320) == 0 and hue_weight(100, 280, 320) == 0 and hue_weight(310, 310, 310) == 1)
    check("W-default-windows", window_degrees(DEFAULTS, "purple") == (280.0, 320.0) and window_degrees(DEFAULTS, "green") == (130.0, 150.0))
    # The widest windows with their feathers never overlap and never wrap around 360.
    check("W-windows-disjoint", HUE_BASE["green"] + 100 + HUE_FEATHER < HUE_BASE["purple"] - HUE_FEATHER
          and HUE_BASE["purple"] + 100 + HUE_FEATHER < 360 and HUE_BASE["green"] - HUE_FEATHER > 0)
    check("W-radius", [render_radius(s) for s in (1.0, 0.5, 2560.0 / 6960.0, 0.1, 0.84, 2.0)] == [3, 2, 1, 1, 3, 6])
    # (0.07 - 0.04) / 0.06 is not exactly 0.5 in binary64: the mid and end points are compared to 1e-12.
    edge_points = [smooth((m - EDGE_START) / EDGE_SPAN) for m in (0.0, 0.04, 0.07, 0.10, 0.5)]
    chroma_points = [smooth((c - CHROMA_START) / CHROMA_SPAN) for c in (0.0, 0.02, 0.04, 0.06, 0.3)]
    check("W-edge-chroma", all(abs(a - b) <= 1e-12 for a, b in zip(edge_points + chroma_points, [0, 0, 0.5, 1, 1, 0, 0, 0.5, 1, 1])),
          {"edge": edge_points, "chroma": chroma_points})

    # The brief's indicative colours (sRGB-Oklab hues 302, 279, 136; skin 48 and sky 258 protected), in the
    # working space's pinned Oklab.
    hues = {name: hue_of(oklab(COLORS[name])) for name in INDICATIVE_SRGB}
    chromas = {name: chroma_of(oklab(COLORS[name])) for name in INDICATIVE_SRGB}
    purple_window, green_window = window_degrees(DEFAULTS, "purple"), window_degrees(DEFAULTS, "green")
    check("H-indicative-hues", abs(hues["purpleFringe"] - 302) <= 2 and abs(hues["blueViolet"] - 279) <= 2
          and abs(hues["greenFringe"] - 136) <= 2 and abs(hues["skin"] - 48) <= 2 and abs(hues["skyBlue"] - 258) <= 2,
          {name: round(value, 3) for name, value in hues.items()})
    check("H-fringes-inside-default-windows", hue_weight(hues["purpleFringe"], *purple_window) == 1
          and hue_weight(hues["greenFringe"], *green_window) == 1)
    check("H-skin-and-sky-outside-default-windows",
          all(hue_weight(hues[name], *window) == 0 for name in ("skin", "skyBlue") for window in (purple_window, green_window)))

    # DF-1 (operator half): both amounts 0 change nothing, bit for bit, whatever the windows are.
    pixels, width, height, _ = case_image("randomStrong")
    off = defringe(pixels, width, height, dict(DEFAULTS, purpleHueLo=0, purpleHueHi=100, greenHueLo=0, greenHueHi=100))
    check("DF-1-amount-zero-is-identity", all(result[4] == pixel and result[3] == 0 for result, pixel in zip(off, pixels)))

    # DF-2: the purple fringe at a black/white edge loses at least 80 % of its chroma at amount 20.
    for name, color in (("fringe", "purpleFringe"), ("fringeGreen", "greenFringe")):
        pixels, width, height, spec, result = run_case(name)
        reductions = []
        for index, pixel in enumerate(pixels):
            if pixel == COLORS[color]:
                before, after = chroma_of(oklab(pixel)), chroma_of(oklab(result[index][4]))
                reductions.append(1 - after / before)
        check(f"DF-2-{name}", len(reductions) == 3 * height and min(reductions) >= 0.8,
              {"pixels": len(reductions), "leastReduction": min(reductions), "required": 0.8})
        # Black and white stay exactly as they were (neutral: w_c = 0).
        check(f"DF-2-{name}-neutrals-unchanged", all(result[i][4] == pixel for i, pixel in enumerate(pixels) if pixel != COLORS[color]))
        # Oklab L and hue are kept where chroma remains (amount 10).
    pixels, width, height, spec, result = run_case("fringeHalf")
    worst_l, worst_h, ratios = 0.0, 0.0, []
    for index, pixel in enumerate(pixels):
        if pixel == COLORS["purpleFringe"]:
            a, b = oklab(pixel), oklab(result[index][4])
            worst_l = max(worst_l, abs(a[0] - b[0]))
            worst_h = max(worst_h, abs(hue_of(a) - hue_of(b)))
            ratios.append(chroma_of(b) / chroma_of(a))
    check("EQ-half-amount-keeps-L-and-hue", worst_l <= 1e-12 and worst_h <= 1e-9 and all(abs(r - 0.5) <= 1e-12 for r in ratios),
          {"worstL": worst_l, "worstHue": worst_h, "chromaRatio": [min(ratios), max(ratios)]})

    # DF-3: a purple object far from edges is unchanged (bit for bit), on mid gray and on white.
    outline_report = {}
    for name in ("object", "objectOnWhite"):
        pixels, width, height, spec, result = run_case(name)
        radius = render_radius(spec["scale"])
        interior = [i for i in range(width * height) if 8 + radius + 1 <= i % width < 32 - radius - 1]
        check(f"DF-3-{name}-interior-unchanged", len(interior) == (24 - 2 * (radius + 1)) * height
              and all(result[i][4] == pixels[i] and result[i][3] == 0 for i in interior), {"interiorPixels": len(interior)})
        outline = [i for i in range(width * height) if pixels[i] == COLORS["purpleFringe"] and result[i][3] > 0]
        outline_report[name] = len(outline) // height
    # Reported, not a pass line: pixels of a real purple object within r of a strong edge of its own lose chroma
    # (none against a background of similar luminance). E-DF judges whether that is acceptable.
    check("REPORT-object-outline-treated-pixels-per-row", True, outline_report)

    # DF-4: skin and sky patches are unchanged (bit for bit) even at edges, both amounts 20.
    pixels, width, height, spec, result = run_case("protected")
    check("DF-4-skin-and-sky-unchanged", all(result[i][4] == pixels[i] and result[i][3] == 0 for i in range(width * height)))

    # DF-5: bands that hold only their rows plus the halo r + 1 equal the whole frame bit for bit; one row
    # less of halo fails loudly.
    for name in ("randomStrong", "randomFit", "randomSoft"):
        pixels, width, height, spec, whole = run_case(name)
        radius = render_radius(spec["scale"])
        halo = radius + 1
        differing = 0
        for band in (1, 3, 4, 7):
            first = 0
            while first < height:
                rows = range(first, min(height, first + band))
                lo, hi = max(0, rows.start - halo), min(height, rows.stop + halo)
                part = defringe(pixels[lo * width:hi * width], width, height, spec["params"], spec["scale"], rows=rows,
                                window_first=lo, window_rows=hi - lo)
                for offset, value in enumerate(part):
                    if value != whole[rows.start * width + offset]:
                        differing += 1
                first = rows.stop
        check(f"DF-5-bands-{name}", differing == 0, {"differing": differing, "halo": halo})
    pixels, width, height, spec, whole = run_case("randomStrong")
    short = render_radius(spec["scale"])  # one row less than the halo
    try:
        defringe(pixels[(4 - short) * width:(6 + short) * width], width, height, spec["params"], spec["scale"], rows=range(4, 6),
                 window_first=4 - short, window_rows=2 + 2 * short)
        check("DF-5-short-halo-is-refused", False)
    except IndexError:
        check("DF-5-short-halo-is-refused", True)

    # Coverage of the random cases: partial weights of every kind occur.
    pixels, width, height, spec, result = run_case("randomSoft")
    partial_edge = sum(1 for value in result if EDGE_START < value[0] < EDGE_START + EDGE_SPAN)
    pixels2, width2, height2, spec2, strong = run_case("randomStrong")
    partial_field = sum(1 for value in strong if 0 < value[1] < 1 or 0 < value[2] < 1)
    check("COV-partial-weights", partial_edge >= 10 and partial_field >= 10, {"partialEdge": partial_edge, "partialField": partial_field})
    check("EQ-strength-at-most-one", all(0 <= value[3] <= 1 for value in strong + result))

    # Monotone in the amount.
    pixels, width, height, _ = case_image("randomStrong")
    previous, monotone = None, True
    for amount in range(0, 21, 4):
        out = defringe(pixels, width, height, dict(DEFAULTS, purpleAmount=amount, purpleHueLo=0, purpleHueHi=100))
        chroma = [chroma_of(oklab(value[4])) for value in out]
        if previous is not None and any(now > before + 1e-12 for now, before in zip(chroma, previous)):
            monotone = False
        previous = chroma
    check("EQ-monotone-in-amount", monotone)

    # The eyedropper.
    samples = [
        (hues["purpleFringe"], chromas["purpleFringe"], DEFAULTS), (hues["greenFringe"], chromas["greenFringe"], DEFAULTS),
        (255.0, 0.2, DEFAULTS), (349.6, 0.2, dict(DEFAULTS, purpleAmount=12)), (350.4, 0.2, DEFAULTS), (249.9, 0.2, DEFAULTS),
        (200.0, 0.2, DEFAULTS), (48.0, 0.07, DEFAULTS), (302.0, 0.019, DEFAULTS), (90.0, 0.02, DEFAULTS), (190.0, 0.3, dict(DEFAULTS, greenAmount=3)),
    ]
    got = [sample_window(*sample) for sample in samples]
    purple_centre = int(math.floor(hues["purpleFringe"] - 250 + 0.5))
    green_centre = int(math.floor(hues["greenFringe"] - 90 + 0.5))
    check("S-eyedropper", got == [
        ("window", "purple", 5, purple_centre - 10, purple_centre + 10), ("window", "green", 5, green_centre - 10, green_centre + 10),
        ("window", "purple", 5, 0, 15), ("window", "purple", 12, 90, 100), ("notAFringeColor",), ("notAFringeColor",),
        ("notAFringeColor",), ("notAFringeColor",), ("neutral",), ("window", "green", 5, 0, 10), ("window", "green", 3, 90, 100),
    ], got)
    # A sampled window is 1 on the whole +/- 10 and 0 at +/- 18 (feathers outside).
    low, high = 250 + purple_centre - 10, 250 + purple_centre + 10
    check("S-sampled-window-membership", hue_weight(hues["purpleFringe"], low, high) == 1 and hue_weight(low - 18, low, high) == 0
          and hue_weight(high + 4, low, high) == 0.5)

    failed = [a for a in assertions if a["result"] != "PASS"]
    report = {"tool": "s17d_defringe_oracle selftest", "assertions": assertions, "failed": [a["id"] for a in failed],
              "result": "PASS" if not failed else "FAIL"}
    return report, (0 if not failed else 1)


# ---------------------------------------------------------------------------------------------
# Fixtures (Tests/Fixtures/s17d/defringe-oracle.json)

def fixture_document():
    cases = {}
    for name in CASES:
        pixels, width, height, spec, result = run_case(name)
        row = [list(result[x]) for x in range(width)]
        # Constant in y: every row equals the first, so one row is stored.
        assert all(result[y * width + x] == result[x] for y in range(height) for x in range(width)), name
        cases[name] = {"kind": "columns", "columns": [[color, count] for color, count in spec["columns"]], "width": width, "height": height,
                       "params": spec["params"], "scale": spec["scale"], "radius": render_radius(spec["scale"]),
                       "row": {"edgeMaximum": [v[0] for v in row], "purpleField": [v[1] for v in row], "greenField": [v[2] for v in row],
                               "strength": [v[3] for v in row], "rgb": [list(v[4]) for v in row]}}
    for name in RANDOM_CASES:
        pixels, width, height, spec, result = run_case(name)
        cases[name] = {"kind": "lcg", "seed": spec["seed"], "base": list(spec["base"]), "amplitude": spec["amplitude"], "width": width,
                       "height": height, "params": spec["params"], "scale": spec["scale"], "radius": render_radius(spec["scale"]),
                       "firstPixel": list(pixels[0]), "lastPixel": list(pixels[-1]),
                       "edgeMaximum": [v[0] for v in result], "purpleField": [v[1] for v in result], "greenField": [v[2] for v in result],
                       "strength": [v[3] for v in result], "rgb": [list(v[4]) for v in result]}
    hue_table = [{"hue": h, "lo": lo, "hi": hi, "weight": hue_weight(h, lo, hi)}
                 for (h, lo, hi) in [(300, 280, 320), (280, 280, 320), (276, 280, 320), (273.5, 280, 320), (272, 280, 320), (321, 280, 320),
                                     (326.25, 280, 320), (328, 280, 320), (140, 130, 150), (124.4, 130, 150), (157.6, 130, 150),
                                     (0, 280, 320), (359.9, 250, 350), (310, 310, 310), (313, 310, 310)]]
    sampler = []
    for hue, chroma, params in [(302.419, 0.221, DEFAULTS), (136.332, 0.194, DEFAULTS), (255.0, 0.2, DEFAULTS),
                                (349.6, 0.2, dict(DEFAULTS, purpleAmount=12)), (350.4, 0.2, DEFAULTS), (249.9, 0.2, DEFAULTS),
                                (200.0, 0.2, DEFAULTS), (48.0, 0.07, DEFAULTS), (302.0, 0.019, DEFAULTS), (90.0, 0.02, DEFAULTS),
                                (190.0, 0.3, dict(DEFAULTS, greenAmount=3)), (300.5, 0.2, DEFAULTS), (299.5, 0.2, DEFAULTS),
                                (120.0, 0.5, dict(DEFAULTS, greenAmount=20, greenHueLo=0, greenHueHi=100))]:
        outcome = sample_window(hue, chroma, params)
        sampler.append({"hue": hue, "chroma": chroma, "params": params, "outcome": outcome[0],
                        "color": outcome[1] if outcome[0] == "window" else None,
                        "amount": outcome[2] if outcome[0] == "window" else None,
                        "hueLo": outcome[3] if outcome[0] == "window" else None,
                        "hueHi": outcome[4] if outcome[0] == "window" else None})
    colors = {name: {"rgb": list(rgb), "oklab": list(oklab(rgb)), "hue": hue_of(oklab(rgb)), "chroma": chroma_of(oklab(rgb))}
              for name, rgb in sorted(COLORS.items())}
    return {
        "tool": "s17d_defringe_oracle.py fixtures",
        "spec": "S17 brief section 11 (OP-DEFRINGE-1 v1, candidate; E-DF not run); S10-S15 operator sheet 0.2, 0.4",
        "constants": {"sourceRadius": SOURCE_RADIUS, "edgeStart": EDGE_START, "edgeSpan": EDGE_SPAN, "chromaStart": CHROMA_START,
                      "chromaSpan": CHROMA_SPAN, "hueFeather": HUE_FEATHER, "amountScale": AMOUNT_SCALE, "hueBase": HUE_BASE,
                      "defaults": DEFAULTS, "sampleHalfWidth": SAMPLE_HALF_WIDTH, "sampleAmountWhenZero": SAMPLE_AMOUNT_WHEN_ZERO,
                      "radii": [{"scale": s, "radius": render_radius(s)} for s in (1.0, 0.5, 2560.0 / 6960.0, 0.1, 0.84, 2.0)]},
        "colors": colors, "hueWeights": hue_table, "sampler": sampler, "cases": cases,
    }


def fixture_text():
    return json.dumps(fixture_document(), indent=1, sort_keys=True) + "\n"


# ---------------------------------------------------------------------------------------------
# Exports (the real-use hook's independent comparison)

def compare_exports(off_path, on_path, params, tolerance=8, step=1, region=None):
    """Applies the oracle to the Defringe-off export and compares with the Defringe-on export.

    Both are 16-bit sRGB TIFFs of the same recipe apart from `defringe` (exports are scale 1, r = 3). The off
    export is a clamped, quantized copy of the stage input only where nothing clipped, so a pixel is ELIGIBLE
    when every pixel of its (2r + 3)^2 neighbourhood has all three channels strictly inside (0, 65535) in the
    off export (its J, its window maximum and its own colour are then the stage input's, up to quantization)
    and it is at least r + 1 pixels from the region's border. Later stages (post-crop vignette, grain) must be
    off in both exports: they are not part of this comparison.
    """
    import s16_oracle as s16  # the 16-bit TIFF reader
    off, on = s16.Tiff16(off_path), s16.Tiff16(on_path)
    report = {"off": os.path.basename(off_path), "on": os.path.basename(on_path), "params": params, "toleranceCodes": tolerance,
              "label": "candidate operator, unverified (E-DF not run); this compares the app with the specified formula only"}
    if (off.width, off.height) != (on.width, on.height):
        report.update(result="FAIL", reason="the two exports differ in size")
        return report
    x0, y0, width, height = region if region else (0, 0, off.width, off.height)
    radius = render_radius(1.0)
    margin = radius + 1
    codes = [off.texel(x0 + i, y0 + j) for j in range(height) for i in range(width)]
    clipped = [min(pixel) <= 0 or max(pixel) >= 65535 for pixel in codes]
    pixels = [rec2020_from_srgb(tuple(c / 65535.0 for c in pixel)) for pixel in codes]
    result = defringe(pixels, width, height, params, 1.0)
    eligible, worst, over, treated = 0, 0, 0, 0
    before_chroma, after_chroma = 0.0, 0.0
    untreated, untreated_differing, full, least_full_reduction = 0, 0, 0, None
    errors = []
    for j in range(margin, height - margin, step):
        for i in range(margin, width - margin, step):
            if any(clipped[(j + dj) * width + i + di] for dj in range(-margin, margin + 1) for di in range(-margin, margin + 1)):
                continue
            eligible += 1
            value = result[j * width + i]
            expected = [min(max(srgb_encode(min(max(c, 0.0), 1.0)), 0.0), 1.0) * 65535.0 for c in mul(REC2020_TO_SRGB, value[4])]
            found = on.texel(x0 + i, y0 + j)
            error = max(abs(e - f) for e, f in zip(expected, found))
            errors.append(error)
            worst = max(worst, error)
            if error > tolerance:
                over += 1
            if value[3] > 0:
                treated += 1
                before = chroma_of(oklab(pixels[j * width + i]))
                after = chroma_of(oklab(rec2020_from_srgb(tuple(c / 65535.0 for c in found))))
                before_chroma += before
                after_chroma += after
                if value[3] >= 0.999 and before > 0:
                    # DF-2 on the exported pixels: where the oracle removes everything, how much is gone.
                    full += 1
                    reduction = 1 - after / before
                    least_full_reduction = reduction if least_full_reduction is None else min(least_full_reduction, reduction)
            else:
                # DF-3 / DF-4 on the exported pixels: an untreated pixel keeps its exact code values.
                untreated += 1
                if tuple(found) != tuple(codes[j * width + i]):
                    untreated_differing += 1
    errors.sort()
    report.update(size=[off.width, off.height], region=[x0, y0, width, height], eligiblePixels=eligible, treatedPixels=treated,
                  worstErrorCodes=round(worst, 3), pixelsOverTolerance=over,
                  p999ErrorCodes=round(errors[min(len(errors) - 1, int(0.999 * len(errors)))], 3) if errors else None,
                  meanChromaOfTreatedBefore=round(before_chroma / treated, 6) if treated else None,
                  meanChromaOfTreatedAfter=round(after_chroma / treated, 6) if treated else None,
                  untreatedPixels=untreated, untreatedDiffering=untreated_differing, fullyTreatedPixels=full,
                  leastChromaReductionWhereFullyTreated=round(least_full_reduction, 6) if least_full_reduction is not None else None)
    if eligible == 0:
        report.update(result="NOT RUN", reason="no eligible pixel (everything clipped or the region is too small)")
    elif treated == 0:
        report.update(result="NOT RUN", reason="the oracle treats no eligible pixel of this region: nothing to compare")
    else:
        # PASS: every eligible pixel within the tolerance of the oracle's value, and every pixel the oracle
        # leaves alone byte-identical to the off export.
        report["result"] = "PASS" if over == 0 and untreated_differing == 0 else "FAIL"
    return report


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command")
    sub.add_parser("selftest")
    sub.add_parser("fixtures")
    compare = sub.add_parser("compare-exports")
    compare.add_argument("--off", required=True)
    compare.add_argument("--on", required=True)
    compare.add_argument("--params", required=True, help="the on-export's defringe params as JSON (the six integers)")
    compare.add_argument("--tolerance", type=float, default=8)
    compare.add_argument("--step", type=int, default=1)
    compare.add_argument("--region", default=None, help="x,y,w,h in export pixels (default: the whole export)")
    args = parser.parse_args(argv)
    if args.command == "selftest":
        report, code = selftest()
        print(json.dumps(report, indent=1, sort_keys=True))
        return code
    if args.command == "fixtures":
        sys.stdout.write(fixture_text())
        return 0
    if args.command == "compare-exports":
        try:
            params = json.loads(args.params)
            if set(params) != set(DEFAULTS) or any(type(value) is not int for value in params.values()):
                raise ValueError("params must be exactly the six integers")
            region = tuple(int(v) for v in args.region.split(",")) if args.region else None
            if region is not None and len(region) != 4:
                raise ValueError("region must be x,y,w,h")
        except ValueError as error:
            print(f"usage error: {error}", file=sys.stderr)
            return 2
        report = compare_exports(args.off, args.on, params, args.tolerance, max(1, args.step), region)
        print(json.dumps(report, indent=1, sort_keys=True))
        return {"PASS": 0, "NOT RUN": 3}.get(report["result"], 1)
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
