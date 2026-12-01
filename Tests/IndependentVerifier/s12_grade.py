#!/usr/bin/env python3
"""Independent Float64 oracle of S12: color grading (OP-GRADE-1 v1) in the pinned Oklab, the
Lightroom hue -> Oklab hue anchor map, and the structural SplitToning*/ColorGrade* field mapping.

Standard library only. Test-only; never shipped. It shares no code with the app: every number and
formula below is typed again from the S10-S15 operator sheets (sections 0.2, 0.4, 0.6, 0.10, 3 and
8, with the corrections C-11 ... C-15 and the user decision U-4: Blending 50 by default).

  s12_grade.py selftest              the operator sheet's printed fixture values, PASS/FAIL each
  s12_grade.py math <spec.json>      {"cases":[{"name","rgb":[r,g,b],"shadows":[hue,sat,lum],"midtones":[..],
                                       "highlights":[..],"global":[..],"balance","blending"}]}
                                     -> per case: rgb' and the facts of the input (Oklab, the tonal weights of
                                     the chroma and of the luminance, the black protection, the Oklab hues)
  s12_grade.py grid                  the build-time facts (MONO, partition): least dL'/dL over
                                     luminance {-100,-50,0,50,100}^3 x global x balance, least w_M, the
                                     highlight share of a 0...1 ramp at balance -100/0/+100, the hue map's
                                     least and greatest slope
  s12_grade.py huemap <hue>          the Oklab hue of a Lightroom hue (any real number of degrees)
  s12_grade.py weights <spec.json>   {"lightness":[..],"balance","blending"} -> the weights at each lightness
  s12_grade.py xmp <spec.json>       {"base":{grade values},"settings":{"SplitToningShadowHue":215,...}}
                                     -> the grade values after the structural mapping, the applied and the
                                     rejected names, and all fourteen settings the result is written as

Every mode prints one JSON object on stdout and exits 0, or prints the reason on stderr and exits 2.
"""
import bisect
import itertools
import json
import math
import sys

sys.dont_write_bytecode = True

# --- Section 0.4: pinned, normalized Oklab (extended linear Rec.2020, D65) ---------------------
M1 = (
    (0.6167557879, 0.3601984021, 0.0230458100),
    (0.2651330603, 0.6358393714, 0.0990275683),
    (0.1001026313, 0.2039065205, 0.6959908482),
)
M2 = (
    (0.2104542553, 0.7936177850, -0.0040720468),
    (1.9779984951, -2.4285922050, 0.4505937099),
    (0.0259040371, 0.7827717289, -0.8086757660),
)
# --- Section 3 ------------------------------------------------------------------------------------
# The nine anchors (Lightroom hue, Oklab hue): C-12.
WHEEL = (0.0, 30.0, 60.0, 120.0, 180.0, 240.0, 270.0, 300.0, 360.0)
OKLAB = (29.23, 52.77, 109.79, 142.51, 194.81, 264.06, 293.77, 328.35, 389.23)
BALANCE_CENTER = 0.5       # m = 0.5 - 0.25 * balance / 100   (C-11: the sign)
BALANCE_SHIFT = 0.25
BLENDING_FLOOR = 0.05      # bl = 0.05 + 0.95 * blending / 100; h = 0.5 * bl
WIDTH_SCALE = 0.5
BETA = 0.1
CHROMA_GAIN = 0.08
BLACK_WIDTH = 0.15         # q(L) = S(L / 0.15)   (C-13)
LUMINANCE_GAIN = 0.10      # with the weights at a fixed blending of 100   (C-14)
LUMINANCE_BLENDING = 100
DEFAULT_BLENDING = 50      # U-4
RANGES = ("shadows", "midtones", "highlights", "global")
# --- Sections 3 "XMP" and 8: crs name -> (range or None, field); FT-117 ... FT-130 ---------------
XMP_FIELDS = (
    ("SplitToningShadowHue", "shadows", "hue"),
    ("SplitToningShadowSaturation", "shadows", "sat"),
    ("SplitToningHighlightHue", "highlights", "hue"),
    ("SplitToningHighlightSaturation", "highlights", "sat"),
    ("SplitToningBalance", None, "balance"),
    ("ColorGradeMidtoneHue", "midtones", "hue"),
    ("ColorGradeMidtoneSat", "midtones", "sat"),
    ("ColorGradeMidtoneLum", "midtones", "lum"),
    ("ColorGradeShadowLum", "shadows", "lum"),
    ("ColorGradeHighlightLum", "highlights", "lum"),
    ("ColorGradeGlobalHue", "global", "hue"),
    ("ColorGradeGlobalSat", "global", "sat"),
    ("ColorGradeGlobalLum", "global", "lum"),
    ("ColorGradeBlending", None, "blending"),
)
LIMITS = {"hue": (0, 359), "sat": (0, 100), "lum": (-100, 100), "balance": (-100, 100), "blending": (0, 100)}
COMPONENTS = ("hue", "sat", "lum")


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(2)


def invert(m):
    (a, b, c), (d, e, f), (g, h, i) = m
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return (
        ((e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det),
        ((f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det),
        ((d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det),
    )


M1_INVERSE = invert(M1)
M2_INVERSE = invert(M2)


def dot(m, v):
    return tuple(row[0] * v[0] + row[1] * v[1] + row[2] * v[2] for row in m)


def cube_root(x):
    return math.copysign(abs(x) ** (1.0 / 3.0), x)


def to_lab(rgb):
    return dot(M2, tuple(cube_root(x) for x in dot(M1, rgb)))


def to_rgb(lab):
    return dot(M1_INVERSE, tuple(x * x * x for x in dot(M2_INVERSE, lab)))


def step(t):
    """S(t) = t^2 (3 - 2t) on t clamped to [0, 1]."""
    x = 0.0 if t < 0 else (1.0 if t > 1 else t)
    return x * x * (3 - 2 * x)


def step_slope(t):
    """S'(t) = 6 t (1 - t) inside (0, 1), else 0."""
    return 6 * t * (1 - t) if 0 < t < 1 else 0.0


def oklab_hue(lightroom_hue):
    """Piecewise linear through the nine anchors; the result is in [0, 360)."""
    h = lightroom_hue % 360.0
    k = min(bisect.bisect_right(WHEEL, h) - 1, len(WHEEL) - 2)
    fraction = (h - WHEEL[k]) / (WHEEL[k + 1] - WHEEL[k])
    return (OKLAB[k] + fraction * (OKLAB[k + 1] - OKLAB[k])) % 360.0


def pivot(balance):
    return BALANCE_CENTER - BALANCE_SHIFT * balance / 100.0


def half_width(blending):
    return WIDTH_SCALE * (BLENDING_FLOOR + (1 - BLENDING_FLOOR) * blending / 100.0)


def tonal_weights(lightness, balance, blending):
    """(w_shadows, w_midtones, w_highlights)."""
    m, h = pivot(balance), half_width(blending)
    shadows = 1 - step((lightness - m + BETA) / h)
    highlights = step((lightness - m - BETA) / h)
    return shadows, 1 - shadows - highlights, highlights


def black_protection(lightness):
    return step(lightness / BLACK_WIDTH)


def graded_lightness(lightness, lum, balance):
    """lum = (shadows, midtones, highlights, global), each -100...100."""
    ws, wm, wh = tonal_weights(lightness, balance, LUMINANCE_BLENDING)
    return lightness + LUMINANCE_GAIN * (ws * lum[0] + wm * lum[1] + wh * lum[2] + lum[3]) / 100.0


def lightness_slope(lightness, lum, balance):
    """dL'/dL, analytic."""
    m, h = pivot(balance), half_width(LUMINANCE_BLENDING)
    d_shadows = -step_slope((lightness - m + BETA) / h) / h
    d_highlights = step_slope((lightness - m - BETA) / h) / h
    d_midtones = -d_shadows - d_highlights
    return 1 + LUMINANCE_GAIN * (d_shadows * lum[0] + d_midtones * lum[1] + d_highlights * lum[2]) / 100.0


def grade(rgb, values):
    """values: {"shadows":[hue,sat,lum], "midtones":…, "highlights":…, "global":…, "balance", "blending"}."""
    lab = to_lab(rgb)
    lightness = lab[0]
    ws, wm, wh = tonal_weights(lightness, values["balance"], values["blending"])
    q = black_protection(lightness)
    da = db = 0.0
    for weight, name in ((ws, "shadows"), (wm, "midtones"), (wh, "highlights"), (1.0, "global")):
        hue, sat, _ = values[name]
        if sat:
            theta = math.radians(oklab_hue(hue))
            radius = q * weight * sat / 100.0 * CHROMA_GAIN
            da += radius * math.cos(theta)
            db += radius * math.sin(theta)
    lum = tuple(values[name][2] for name in RANGES)
    out = (graded_lightness(lightness, lum, values["balance"]), lab[1] + da, lab[2] + db)
    return to_rgb(out)


def is_recipe_identity(values):
    return all(tuple(values[name]) == (0, 0, 0) for name in RANGES) and values["balance"] == 0 and values["blending"] == DEFAULT_BLENDING


def is_render_identity(values):
    return all(values[name][1] == 0 and values[name][2] == 0 for name in RANGES)


def default_values():
    return {"shadows": [0, 0, 0], "midtones": [0, 0, 0], "highlights": [0, 0, 0], "global": [0, 0, 0], "balance": 0,
            "blending": DEFAULT_BLENDING}


def read_values(source):
    values = default_values()
    for name in RANGES:
        if name in source:
            triple = [int(v) for v in source[name]]
            if len(triple) != 3:
                fail(f"{name} must be [hue, sat, lum]")
            for component, value in zip(COMPONENTS, triple):
                low, high = LIMITS[component]
                if not low <= value <= high:
                    fail(f"{name} {component} {value} is outside {low}...{high}")
            values[name] = triple
    for name in ("balance", "blending"):
        if name in source:
            values[name] = int(source[name])
            low, high = LIMITS[name]
            if not low <= values[name] <= high:
                fail(f"{name} {values[name]} is outside {low}...{high}")
    return values


# --- XMP (structural; unverified against Lightroom) ------------------------------------------------
def xmp_apply(base, settings):
    """Absent names leave their field untouched; hue 360 is 0; out of range is rejected and reported."""
    values = {key: (list(value) if isinstance(value, list) else value) for key, value in base.items()}
    applied, rejected = [], []
    for name, range_name, field in XMP_FIELDS:
        if name not in settings:
            continue
        raw = settings[name]
        value = 0 if field == "hue" and raw == 360 else raw
        low, high = LIMITS[field]
        if type(raw) is not int or not low <= value <= high:
            rejected.append({"name": name, "value": raw, "reason": f"outside {low}...{high}"})
            continue
        if range_name is None:
            values[field] = value
        else:
            values[range_name][COMPONENTS.index(field)] = value
        applied.append(name)
    return values, applied, rejected


def xmp_settings(values):
    out = []
    for name, range_name, field in XMP_FIELDS:
        out.append({"name": name, "value": values[field] if range_name is None else values[range_name][COMPONENTS.index(field)]})
    return out


# --- Modes -------------------------------------------------------------------------------------------
def selftest():
    failures = []

    def check(name, ok, detail=""):
        print(("PASS " if ok else "FAIL ") + name + (f"  {detail}" if detail else ""), file=sys.stderr)
        if not ok:
            failures.append(name)

    def near(found, expected, tolerance):
        return all(abs(a - b) <= tolerance for a, b in zip(found, expected))

    fixture = dict(default_values(), shadows=[220, 20, 0], highlights=[40, 25, 0], balance=20, blending=50)
    # The sheet prints seven significant digits.
    lightness = to_lab((0.18, 0.18, 0.18))[0]
    weights = tonal_weights(lightness, 20, 50)
    check("gray 0.18: L", abs(lightness - 0.564622) < 5e-7, f"{lightness:.7f}")
    check("gray 0.18: weights", near(weights, (0.087667, 0.903371, 0.008962), 5e-7), str(weights))
    check("gray 0.18", near(grade((0.18, 0.18, 0.18), fixture), (0.1790137, 0.1802988, 0.1820106), 5e-8))
    check("gray 0.02 (all shadows)", near(grade((0.02, 0.02, 0.02), fixture), (0.0171789, 0.020753, 0.0265657), 5e-8))
    check("gray 0.70 (all highlights)", near(grade((0.7, 0.7, 0.7), fixture), (0.7329095, 0.6926343, 0.6145378), 5e-8))
    check("black stays black", grade((0.0, 0.0, 0.0), fixture) == (0.0, 0.0, 0.0), str(grade((0.0, 0.0, 0.0), fixture)))
    check("colored pixel", near(grade((0.30, 0.18, 0.06), fixture), (0.3011429, 0.1795912, 0.0582836), 5e-8))
    luminance = dict(default_values(), shadows=[0, 0, 30], highlights=[0, 0, -30], balance=0, blending=100)
    out = grade((0.18, 0.18, 0.18), luminance)
    check("luminance only", near(out, (0.2022692,) * 3, 5e-8) and max(out) - min(out) < 1e-12, str(out))
    for hue, expected in ((47, 85.08), (215, 235.21), (0, 29.23), (120, 142.51), (300, 328.35)):
        check(f"hue map {hue}", abs(oklab_hue(hue) - expected) < 0.005, f"{oklab_hue(hue):.4f}")
    check("hue map is periodic", abs(oklab_hue(360) - oklab_hue(0)) < 1e-12 and abs(oklab_hue(-30) - oklab_hue(330)) < 1e-12)
    facts = grid_facts()
    check("w_M >= 0", facts["minimumMidtoneWeight"] >= -1e-15, str(facts["minimumMidtoneWeight"]))
    check("luminance slope >= 0.40", facts["luminanceMinimumSlope"] >= 0.40, str(facts["luminanceMinimumSlope"]))
    shares = facts["highlightShare"]
    check("balance +100 grows the highlight share (0.518)", abs(shares["100"] - 0.518) < 0.002, str(shares))
    check("balance 0 share (0.269)", abs(shares["0"] - 0.269) < 0.002, str(shares))
    check("hue map strictly increasing", facts["hueMapMinimumSlope"] > 0, str(facts["hueMapMinimumSlope"]))
    mapped, applied, rejected = xmp_apply(default_values(), {"SplitToningShadowHue": 215, "SplitToningShadowSaturation": 5,
                                                              "SplitToningHighlightHue": 47, "SplitToningHighlightSaturation": 5,
                                                              "SplitToningBalance": 15})
    check("xmp: a preset without ColorGradeBlending leaves Blending untouched",
          mapped == dict(default_values(), shadows=[215, 5, 0], highlights=[47, 5, 0], balance=15) and len(applied) == 5 and not rejected)
    print(json.dumps({"failures": failures}, sort_keys=True))
    return 1 if failures else 0


def grid_facts():
    lightnesses = [index / 4000.0 for index in range(-200, 4401)]
    minimum_midtone = math.inf
    for lightness in lightnesses:
        for balance in (-100, 0, 100):
            for blending in (0, 50, 100):
                minimum_midtone = min(minimum_midtone, tonal_weights(lightness, balance, blending)[1])
    least, least_at = math.inf, None
    coarse = lightnesses[::4]
    for lum in itertools.product((-100, -50, 0, 50, 100), repeat=3):
        for balance in (-100, -50, 0, 50, 100):
            slope = min(lightness_slope(lightness, lum + (0,), balance) for lightness in coarse)
            if slope < least:
                least, least_at = slope, {"luminance": list(lum), "balance": balance}
    # The global luminance is a constant offset: it cannot change the slope.
    global_changes = max(abs(lightness_slope(l, (100, -100, 100, g), 0) - lightness_slope(l, (100, -100, 100, 0), 0))
                         for l in coarse for g in (-100, 100))
    shares = {}
    for balance in (-100, 0, 100):
        shares[str(balance)] = sum(1 for index in range(1001) if tonal_weights(index / 1000.0, balance, 50)[2] > 0.5) / 1001.0
    slopes = [(OKLAB[k + 1] - OKLAB[k]) / (WHEEL[k + 1] - WHEEL[k]) for k in range(len(WHEEL) - 1)]
    return {
        "minimumMidtoneWeight": minimum_midtone, "luminanceMinimumSlope": least, "luminanceMinimumAt": least_at,
        "globalLuminanceSlopeChange": global_changes, "highlightShare": shares, "hueMapMinimumSlope": min(slopes),
        "hueMapMaximumSlope": max(slopes), "hueMapSegmentSlopes": slopes,
        "thresholds": {"luminanceSlope": 0.40, "midtoneWeight": 0.0},
    }


def load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as error:
        fail(f"cannot read {path}: {error}")


def math_mode(spec):
    results = []
    for case in spec.get("cases", []):
        rgb = tuple(float(v) for v in case["rgb"])
        values = read_values(case)
        lab = to_lab(rgb)
        results.append({
            "name": case.get("name", ""), "rgb": list(grade(rgb, values)), "lab": list(lab),
            "chromaWeights": list(tonal_weights(lab[0], values["balance"], values["blending"])),
            "luminanceWeights": list(tonal_weights(lab[0], values["balance"], LUMINANCE_BLENDING)),
            "blackProtection": black_protection(lab[0]), "pivot": pivot(values["balance"]),
            "halfWidth": half_width(values["blending"]), "oklabHues": {name: oklab_hue(values[name][0]) for name in RANGES},
            "recipeIdentity": is_recipe_identity(values), "renderIdentity": is_render_identity(values),
        })
    print(json.dumps({"results": results}, sort_keys=True))
    return 0


def main():
    arguments = sys.argv[1:]
    if not arguments:
        fail("usage: s12_grade.py selftest | grid | huemap <hue> | (math|weights|xmp) <spec.json>")
    mode = arguments[0]
    if mode == "selftest":
        return selftest()
    if mode == "grid":
        print(json.dumps(grid_facts(), sort_keys=True))
        return 0
    if mode == "huemap" and len(arguments) == 2:
        print(json.dumps({"lightroomHue": float(arguments[1]), "oklabHue": oklab_hue(float(arguments[1]))}, sort_keys=True))
        return 0
    if mode == "math" and len(arguments) == 2:
        return math_mode(load(arguments[1]))
    if mode == "weights" and len(arguments) == 2:
        spec = load(arguments[1])
        balance, blending = int(spec.get("balance", 0)), int(spec.get("blending", DEFAULT_BLENDING))
        print(json.dumps({"weights": [list(tonal_weights(float(l), balance, blending)) for l in spec["lightness"]],
                          "luminanceWeights": [list(tonal_weights(float(l), balance, LUMINANCE_BLENDING)) for l in spec["lightness"]],
                          "blackProtection": [black_protection(float(l)) for l in spec["lightness"]],
                          "pivot": pivot(balance), "halfWidth": half_width(blending)}, sort_keys=True))
        return 0
    if mode == "xmp" and len(arguments) == 2:
        spec = load(arguments[1])
        values, applied, rejected = xmp_apply(read_values(spec.get("base", {})), spec.get("settings", {}))
        print(json.dumps({"values": values, "applied": applied, "rejected": rejected, "settings": xmp_settings(values),
                          "recipeIdentity": is_recipe_identity(values), "renderIdentity": is_render_identity(values)}, sort_keys=True))
        return 0
    fail(f"unknown mode or arguments: {' '.join(arguments)}")


if __name__ == "__main__":
    sys.exit(main())
