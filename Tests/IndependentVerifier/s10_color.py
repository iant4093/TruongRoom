#!/usr/bin/env python3
"""Independent Float64 oracle of S10: pinned Oklab, Saturation and Vibrance (OP-PRESENCE-1), the
HSL / B&W color mixer (OP-HSL-1) and the Targeted Adjustment Tool's band mapping.

Standard library only. Test-only; never shipped. It shares no code with the app: every number and
formula below is typed again from the S10-S15 operator sheets (sections 0.2, 0.4, 0.6, 1.1-1.5),
with the correction of ADR-060 item 3 (the hue map's largest slope is 2.14 for one band and 3.36
for combinations: a stretch, never a fold).

  s10_color.py selftest             the operator sheet's printed fixture values, PASS/FAIL each
  s10_color.py math <spec.json>     {"cases":[{"name","rgb":[r,g,b],"saturation","vibrance",
                                      "mode","hue":[8],"sat":[8],"lum":[8],"gray":[8]}]}
                                    -> per case: rgb' after presence then the mixer, and the Oklab
                                    facts of the input (lab, hue, chroma, band weights)
  s10_color.py grid                 the build-time monotonicity facts (MONO): the hue map's least
                                    and greatest slope over all 3^8 extreme hue combinations
                                    (analytic per segment, and measured on a 0.05 degree wheel for
                                    the two worst combinations) and for each band alone, Vibrance's
                                    least radial slope, the mixer's saturation slope
  s10_color.py weights <hue°>       the eight band weights at an Oklab hue
  s10_color.py tat <spec.json>      {"hue","start":[8],"deltaV"} -> the values a targeted drag sets

Every mode prints one JSON object on stdout and exits 0, or prints the reason on stderr and exits 2.
"""
import itertools
import json
import math
import sys

sys.dont_write_bytecode = True

# --- Section 0.4: pinned, normalized Oklab (extended linear Rec.2020, D65) ---------------------
# Rec.2020 -> LMS: Ottosson's M1 times the BT.2020 RGB -> XYZ matrix, each row divided by its sum.
RGB_TO_LMS = (
    (0.6167557879, 0.3601984021, 0.0230458100),
    (0.2651330603, 0.6358393714, 0.0990275683),
    (0.1001026313, 0.2039065205, 0.6959908482),
)
# LMS' -> Lab: Ottosson's M2 with the b row's residual sum absorbed into its middle coefficient.
LMS_TO_LAB = (
    (0.2104542553, 0.7936177850, -0.0040720468),
    (1.9779984951, -2.4285922050, 0.4505937099),
    (0.0259040371, 0.7827717289, -0.8086757660),
)
# --- Section 1.3: the eight bands (red, orange, yellow, green, aqua, blue, purple, magenta) -----
BANDS = ("red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta")
CENTERS = (29.23, 52.77, 109.79, 142.51, 194.81, 264.06, 293.77, 328.35)
NEUTRAL_CHROMA = 0.04      # n = S(C / 0.04)
HUE_FRACTION = 0.3         # U, D = min(30 deg, 0.3 * gap)
HUE_LIMIT = 30.0
LUMINANCE_GAIN = 0.3       # L' = L * (1 + 0.3 * n * sum)
# --- Sections 1.1-1.2 ---------------------------------------------------------------------------
VIBRANCE_CHROMA = 0.25     # no effect at C1 >= 0.25
SKIN_HUE = 50.0
SKIN_WIDTH = 25.0
SKIN_DEPTH = 0.5
# --- Section 1.5 --------------------------------------------------------------------------------
TAT_MINIMUM_CHROMA = 0.02
TAT_POINTS_PER_UNIT = 2.0  # delta v = round(-dy_points / 2)


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(2)


def inverse3(m):
    (a, b, c), (d, e, f), (g, h, i) = m
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return (
        ((e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det),
        ((f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det),
        ((d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det),
    )


LMS_TO_RGB = inverse3(RGB_TO_LMS)
LAB_TO_LMS = inverse3(LMS_TO_LAB)


def apply3(m, v):
    return tuple(m[r][0] * v[0] + m[r][1] * v[1] + m[r][2] * v[2] for r in range(3))


def signed_cbrt(x):
    return math.copysign(abs(x) ** (1.0 / 3.0), x)


def oklab(rgb):
    return apply3(LMS_TO_LAB, tuple(signed_cbrt(x) for x in apply3(RGB_TO_LMS, rgb)))


def rgb_from_oklab(lab):
    return apply3(LMS_TO_RGB, tuple(x ** 3 for x in apply3(LAB_TO_LMS, lab)))


def hue_of(lab):
    """Oklab hue in degrees, [0, 360)."""
    return math.degrees(math.atan2(lab[2], lab[1])) % 360.0


def chroma_of(lab):
    return math.hypot(lab[1], lab[2])


def smooth(t):
    """S(t) = t^2 (3 - 2t) on t clamped to [0, 1]."""
    t = 0.0 if t < 0 else (1.0 if t > 1 else t)
    return t * t * (3 - 2 * t)


def hue_delta(h1, h2):
    """The circular difference h1 - h2 in degrees, in [-180, 180)."""
    return (h1 - h2 + 540.0) % 360.0 - 180.0


def round_half_away(x):
    return int(math.floor(abs(x) + 0.5)) * (1 if x >= 0 else -1)


# --- OP-PRESENCE-1 (sections 1.1, 1.2) ----------------------------------------------------------

def skin_protection(h):
    """p(h) = 1 - 0.5 * bump(dh(h, 50); 0, 25), bump(x; c, w) = 1 - S(|x - c| / w)."""
    return 1 - SKIN_DEPTH * (1 - smooth(abs(hue_delta(h, SKIN_HUE)) / SKIN_WIDTH))


def presence_chroma(c, h, saturation, vibrance):
    """C -> C2 at hue h: Saturation first, then Vibrance."""
    c1 = c * (1 + saturation / 100.0)
    k = vibrance / 100.0 * skin_protection(h)
    return c1 * (1 + k * (1 - smooth(c1 / VIBRANCE_CHROMA)))


def presence(rgb, saturation, vibrance):
    if saturation == 0 and vibrance == 0:
        return tuple(rgb)  # render identity: no node, the input itself
    lab = oklab(rgb)
    c = chroma_of(lab)
    if c == 0:
        return rgb_from_oklab((lab[0], 0.0, 0.0))
    scale = presence_chroma(c, hue_of(lab), saturation, vibrance) / c
    return rgb_from_oklab((lab[0], lab[1] * scale, lab[2] * scale))


# --- OP-HSL-1 (sections 1.3, 1.4) ---------------------------------------------------------------

def gaps():
    return [(CENTERS[(i + 1) % 8] - CENTERS[i]) % 360.0 for i in range(8)]


GAPS = gaps()
HUE_UP = [min(HUE_LIMIT, HUE_FRACTION * GAPS[i]) for i in range(8)]
HUE_DOWN = [min(HUE_LIMIT, HUE_FRACTION * GAPS[i - 1]) for i in range(8)]


def band_weights(h):
    """Raised-cosine weights of the two bands around hue h (a partition of unity)."""
    weights = [0.0] * 8
    h = h % 360.0
    for i in range(8):
        t = ((h - CENTERS[i]) % 360.0) / GAPS[i]
        if 0 <= t < 1:
            weights[i] = math.cos(math.pi * t / 2) ** 2
            weights[(i + 1) % 8] = math.sin(math.pi * t / 2) ** 2
            return weights
    fail(f"no band segment holds hue {h}")


def hue_deltas(hue):
    return [(v / 100.0) * (HUE_UP[i] if v >= 0 else HUE_DOWN[i]) for i, v in enumerate(hue)]


def hue_shift(h, hue, n=1.0):
    """h' - h for the eight Hue values at neutral ramp n."""
    weights = band_weights(h)
    return n * sum(w * d for w, d in zip(weights, hue_deltas(hue)))


def is_render_identity(mode, hue, sat, lum):
    return mode == "color" and not any(hue) and not any(sat) and not any(lum)


def mixer(rgb, mode, hue, sat, lum, gray):
    if mode not in ("color", "grayscale"):
        fail(f"unknown mode {mode}")
    if is_render_identity(mode, hue, sat, lum):
        return tuple(rgb)  # the B&W mix values are stored but inert in color mode (section 0.6)
    lab = oklab(rgb)
    c = chroma_of(lab)
    h = hue_of(lab)
    weights = band_weights(h)
    n = smooth(c / NEUTRAL_CHROMA)
    if mode == "grayscale":
        mix = sum(w * v / 100.0 for w, v in zip(weights, gray))
        # Sheet 1.4: the Black & White output is neutral (a = b = 0). Neutral means one value in every channel: the
        # luminance (0.2627 R + 0.6780 G + 0.0593 B) of the Oklab colour (L', 0, 0).
        mixed = rgb_from_oklab((lab[0] * (1 + LUMINANCE_GAIN * n * mix), 0.0, 0.0))
        neutral_value = 0.2627 * mixed[0] + 0.6780 * mixed[1] + 0.0593 * mixed[2]
        return (neutral_value, neutral_value, neutral_value)
    shifted = h + n * sum(w * d for w, d in zip(weights, hue_deltas(hue)))
    g = sum(w * v / 100.0 for w, v in zip(weights, sat))
    c_out = c * (1 + g * (n if g > 0 else 1.0))
    l_out = lab[0] * (1 + LUMINANCE_GAIN * n * sum(w * v / 100.0 for w, v in zip(weights, lum)))
    return rgb_from_oklab((l_out, c_out * math.cos(math.radians(shifted)), c_out * math.sin(math.radians(shifted))))


def develop(rgb, saturation=0, vibrance=0, mode="color", hue=None, sat=None, lum=None, gray=None):
    """Graph order: presence, then the color mixer (the tone curve between them is S11's)."""
    zero = [0] * 8
    out = presence(rgb, saturation, vibrance)
    return mixer(out, mode, hue or zero, sat or zero, lum or zero, gray or zero)


# --- Targeted Adjustment Tool (section 1.5) -----------------------------------------------------

def tat_delta(dy_points, fine=False):
    """Up increases; Shift is one tenth."""
    return round_half_away(-dy_points / TAT_POINTS_PER_UNIT * (0.1 if fine else 1.0))


def tat_values(h_sample, start, delta_v):
    weights = band_weights(h_sample)
    top = max(weights)
    out = list(start)
    for i, w in enumerate(weights):
        if w > 0:
            out[i] = max(-100, min(100, round_half_away(start[i] + delta_v * w / top)))
    return out


def tat_dominant(h_sample):
    weights = band_weights(h_sample)
    return max(range(8), key=lambda i: (weights[i], -i))


# --- Modes --------------------------------------------------------------------------------------

def selftest():
    rows = []
    ok = True

    def check(name, got, expected, tolerance):
        nonlocal ok
        passed = abs(got - expected) <= tolerance
        ok = ok and passed
        rows.append({"name": name, "got": got, "expected": expected, "tolerance": tolerance, "pass": passed})

    def check_rgb(name, got, expected, tolerance):
        for channel, (g, e) in zip("rgb", zip(got, expected)):
            check(f"{name} [{channel}]", g, e, tolerance)

    pixel = (0.30, 0.18, 0.06)
    blue = (0.05, 0.20, 0.40)
    zero = [0] * 8

    def band(name, value):
        values = [0] * 8
        values[BANDS.index(name)] = value
        return values

    # 0.4: the pinned matrices.
    for row in RGB_TO_LMS:
        check("Rec.2020 -> LMS row sum", sum(row), 1.0, 1e-15)
    check("Lab a row sum", sum(LMS_TO_LAB[1]), 0.0, 5e-16)
    check("Lab b row sum", sum(LMS_TO_LAB[2]), 0.0, 5e-16)
    for gray in (0.18, 0.02, 1.0, 4.0):
        lab = oklab((gray, gray, gray))
        check(f"gray {gray}: |a|", abs(lab[1]), 0.0, 4e-16 * max(1.0, gray))
        check(f"gray {gray}: |b|", abs(lab[2]), 0.0, 4e-16 * max(1.0, gray))
    back = rgb_from_oklab(oklab((0.3, -0.02, 1.7)))
    check_rgb("round trip (0.3, -0.02, 1.7)", back, (0.3, -0.02, 1.7), 1e-14)
    lab = oklab(pixel)
    check("pixel L", lab[0], 0.5949139, 5e-8)
    check("pixel a", lab[1], 0.0429446, 5e-8)
    check("pixel b", lab[2], 0.0883685, 5e-8)
    check("pixel hue", hue_of(lab), 64.0816, 5e-5)
    check("pixel chroma", chroma_of(lab), 0.098251, 5e-7)

    # 1.1 Saturation.
    check_rgb("saturation -100", presence(pixel, -100, 0), (0.2105534,) * 3, 5e-8)
    gray_out = presence(pixel, -100, 0)
    check("saturation -100 is neutral (max channel spread)", max(gray_out) - min(gray_out), 0.0, 1e-15)
    check("saturation +50 chroma", presence_chroma(chroma_of(lab), hue_of(lab), 50, 0), 0.147376, 5e-7)
    check_rgb("saturation +50", presence(pixel, 50, 0), (0.3501284, 0.1590677, 0.0079452), 5e-8)
    check_rgb("gray 0.18 with s = v = +100", presence((0.18, 0.18, 0.18), 100, 100), (0.18, 0.18, 0.18), 1e-12)

    # 1.2 Vibrance.
    check("skin protection at the pixel", skin_protection(hue_of(lab)), 0.797193, 5e-7)
    check("p(50)", skin_protection(50), 0.5, 1e-15)
    check("p(40)", skin_protection(40), 0.676, 5e-4)
    check("p(60)", skin_protection(60), 0.676, 5e-4)
    check("p(75)", skin_protection(75), 1.0, 1e-15)
    check("vibrance +100 chroma", presence_chroma(chroma_of(lab), hue_of(lab), 0, 100), 0.149792, 5e-7)
    check_rgb("vibrance +100", presence(pixel, 0, 100), (0.3526852, 0.1579491, 0.0057361), 5e-8)
    check("s +30 with v +40 chroma", presence_chroma(chroma_of(lab), hue_of(lab), 30, 40), 0.147424, 5e-7)
    blue_lab = oklab(blue)
    check("blue hue", hue_of(blue_lab), 223.0753, 5e-5)
    check("blue chroma", chroma_of(blue_lab), 0.147940, 5e-7)
    check("blue p", skin_protection(hue_of(blue_lab)), 1.0, 1e-15)
    check("blue vibrance +100 chroma", presence_chroma(chroma_of(blue_lab), hue_of(blue_lab), 0, 100), 0.201776, 5e-7)
    check_rgb("blue vibrance +100", presence(blue, 0, 100), (0.0170169, 0.2057804, 0.5146927), 5e-8)
    check("blue vibrance -100 chroma", presence_chroma(chroma_of(blue_lab), hue_of(blue_lab), 0, -100), 0.094104, 5e-7)

    # 1.3 The mixer: centers, gaps, bounds, weights.
    for got, expected in zip(GAPS, (23.54, 57.02, 32.72, 52.30, 69.25, 29.71, 34.58, 60.88)):
        check("gap", got, expected, 1e-9)
    for got, expected in zip(HUE_UP, (7.06, 17.11, 9.82, 15.69, 20.78, 8.91, 10.37, 18.26)):
        check("U", got, expected, 6e-3)  # printed to two decimals (20.775 prints as 20.78)
    for got, expected in zip(HUE_DOWN, (18.26, 7.06, 17.11, 9.82, 15.69, 20.78, 8.91, 10.37)):
        check("D", got, expected, 6e-3)
    weights = band_weights(hue_of(lab))
    check("w_orange at the pixel", weights[1], 0.906, 5e-4)
    check("w_yellow at the pixel", weights[2], 0.094, 5e-4)
    check("w_red at the pixel", weights[0], 0.0, 0.0)
    worst = max(abs(sum(band_weights(step * 0.05)) - 1) for step in range(7200))
    check("partition of unity (max |sum - 1| on a 0.05 degree wheel)", worst, 0.0, 2.3e-16)
    check_rgb("orange hue +100", mixer(pixel, "color", band("orange", 100), zero, zero, zero), (0.275991, 0.194863, 0.0509901), 5e-7)
    check_rgb("orange sat -100", mixer(pixel, "color", zero, band("orange", -100), zero, zero), (0.2183389, 0.2083731, 0.1934688), 5e-8)
    check_rgb("orange lum +100", mixer(pixel, "color", zero, zero, band("orange", 100), zero), (0.575299, 0.3864198, 0.1783018), 5e-7)
    check_rgb("red sat +50 leaves the pixel", mixer(pixel, "color", zero, band("red", 50), zero, zero), pixel, 1e-14)
    for name, values, h, expected in (
        ("red +100 at 29.23", band("red", 100), 29.23, 36.292), ("red +100 at 40", band("red", 100), 40.0, 44.000841),
        ("red +100 at 0", band("red", 100), 0.0, 3.751331), ("red +100 at 52.77", band("red", 100), 52.77, 52.77),
        ("red +100 at 80", band("red", 100), 80.0, 80.0), ("red -100 at 29.23", band("red", -100), 29.23, 10.966),
        ("orange +50 at 52.77", band("orange", 50), 52.77, 61.323), ("blue -100 at 264.06", band("blue", -100), 264.06, 243.285),
    ):
        check(f"hue map {name}", h + hue_shift(h, values), expected, 5e-4 if expected == round(expected, 3) else 5e-7)

    # 1.4 B&W.
    check_rgb("B&W, mix all 0", mixer(pixel, "grayscale", zero, zero, zero, zero), (0.2105534,) * 3, 5e-8)
    check_rgb("B&W, orange +50", mixer(pixel, "grayscale", zero, zero, zero, band("orange", 50)), (0.3085906,) * 3, 5e-8)
    check_rgb("B&W, gray 0.18 with orange +100", mixer((0.18,) * 3, "grayscale", zero, zero, zero, band("orange", 100)), (0.18,) * 3, 1e-12)
    # 0.6: in color mode a stored B&W mix is inert; in B&W the HSL arrays are inert.
    check_rgb("color mode ignores the B&W mix", mixer(pixel, "color", zero, zero, zero, band("orange", 80)), pixel, 0.0)
    a = mixer(pixel, "grayscale", band("orange", 100), band("orange", -50), band("orange", 70), band("orange", 50))
    check_rgb("B&W ignores hue, saturation and luminance", a, mixer(pixel, "grayscale", zero, zero, zero, band("orange", 50)), 0.0)

    # 1.5 TAT-F1.
    weights = band_weights(45.6)
    check("TAT-F1 w_red", weights[0], 0.2120, 5e-5)
    check("TAT-F1 w_orange", weights[1], 0.7880, 5e-5)
    moved = tat_values(45.6, [0] * 8, 20)
    check("TAT-F1 orange", moved[1], 20, 0)
    check("TAT-F1 red", moved[0], 5, 0)
    check("TAT-F1 others untouched", sum(abs(v) for v in moved[2:]), 0, 0)
    check("TAT delta: 40 pt up", tat_delta(-40), 20, 0)
    check("TAT delta: 40 pt up with Shift", tat_delta(-40, fine=True), 2, 0)
    print(json.dumps({"result": "PASS" if ok else "FAIL", "checks": rows}, sort_keys=True))
    return 0 if ok else 1


def facts(rgb):
    lab = oklab(rgb)
    return {"lab": list(lab), "hue": hue_of(lab), "chroma": chroma_of(lab), "weights": band_weights(hue_of(lab))}


def load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as error:
        fail(f"cannot read the spec: {error}")


def math_mode(spec):
    out = []
    zero = [0] * 8
    for case in spec.get("cases", []):
        rgb = tuple(float(x) for x in case["rgb"])
        after_presence = presence(rgb, case.get("saturation", 0), case.get("vibrance", 0))
        result = mixer(after_presence, case.get("mode", "color"), case.get("hue", zero), case.get("sat", zero), case.get("lum", zero),
                       case.get("gray", zero))
        entry = {"name": case.get("name", ""), "rgb": list(result), "afterPresence": list(after_presence), "input": facts(rgb),
                 "mixerInput": facts(after_presence)}
        out.append(entry)
    print(json.dumps({"cases": out}, sort_keys=True))
    return 0


def hue_slopes(hue, step):
    """Least and greatest finite-difference slope of h -> h' (n = 1) on a wheel of `step` degrees."""
    count = int(round(360.0 / step))
    least, greatest = math.inf, -math.inf
    previous = hue_shift(0.0, hue)
    for index in range(1, count + 1):
        h = index * step
        current = hue_shift(h % 360.0, hue)
        slope = 1 + (current - previous) / step
        least = min(least, slope)
        greatest = max(greatest, slope)
        previous = current
    return least, greatest


def segment_slopes(hue):
    """The extreme slope of h -> h' inside each of the eight segments (n = 1), analytically.

    Between centers i and i+1 the shift is d_i + (d_{i+1} - d_i) sin^2(pi t / 2), so the slope is
    1 + (d_{i+1} - d_i) (pi / 2) sin(pi t) / gap_i: 1 at both centers, extreme at t = 1/2."""
    deltas = hue_deltas(hue)
    return [1 + (deltas[(i + 1) % 8] - deltas[i]) * math.pi / (2 * GAPS[i]) for i in range(8)]


def grid_mode():
    least_all, greatest_all, at_least, at_greatest = math.inf, -math.inf, None, None
    for combination in itertools.product((-100, 0, 100), repeat=8):
        slopes = segment_slopes(combination)
        if min(slopes) < least_all:
            least_all, at_least = min(slopes), combination
        if max(slopes) > greatest_all:
            greatest_all, at_greatest = max(slopes), combination
    single = []
    for index in range(8):
        for value in (-100, 100):
            hue = [0] * 8
            hue[index] = value
            slopes = segment_slopes(hue)
            single.append({"band": BANDS[index], "value": value, "minimumSlope": min(slopes), "maximumSlope": max(slopes)})
    single_greatest = max(single, key=lambda row: row["maximumSlope"])
    orange_up = next(row for row in single if row["band"] == "orange" and row["value"] == 100)
    # The same extremes by finite differences on a 0.05 degree wheel (the worst combinations only).
    wheel = 0.05
    measured_least = hue_slopes(at_least, wheel)[0]
    measured_greatest = hue_slopes(at_greatest, wheel)[1]
    # Vibrance: dC2/dC1 over k = (v/100) p in [-1, 1] and C1 in (0, 0.3].
    vibrance_positive, vibrance_negative = math.inf, math.inf
    for k_index in range(-20, 21):
        k = k_index / 20.0
        previous = 0.0
        for index in range(1, 3001):
            c1 = index * 1e-4
            current = c1 * (1 + k * (1 - smooth(c1 / VIBRANCE_CHROMA)))
            slope = (current - previous) / 1e-4
            if k >= 0:
                vibrance_positive = min(vibrance_positive, slope)
            else:
                vibrance_negative = min(vibrance_negative, slope)
            previous = current
    # Mixer saturation: dC'/dC for g in [-1, 1].
    saturation_slope = math.inf
    for g_index in range(-20, 21):
        g = g_index / 20.0
        previous = 0.0
        for index in range(1, 2001):
            c = index * 1e-4
            current = c * (1 + g * (smooth(c / NEUTRAL_CHROMA) if g > 0 else 1.0))
            saturation_slope = min(saturation_slope, (current - previous) / 1e-4)
            previous = current
    print(json.dumps({
        "hueMinimumSlope": least_all, "hueMinimumAt": at_least, "hueMaximumSlope": greatest_all, "hueMaximumAt": at_greatest,
        "hueMinimumSlopeMeasured": measured_least, "hueMaximumSlopeMeasured": measured_greatest, "wheelStepDegrees": wheel,
        "hueSingleBandMaximumSlope": single_greatest["maximumSlope"],
        "hueSingleBandMaximumAt": [single_greatest["band"], single_greatest["value"]],
        "hueSingleBandMinimumSlope": min(row["minimumSlope"] for row in single),
        "hueOrangePlus100MaximumSlope": orange_up["maximumSlope"], "hueSingleBand": single,
        "hueAnalyticMinimum": 1 - HUE_FRACTION * math.pi, "combinations": 3 ** 8,
        "vibranceMinimumSlopePositive": vibrance_positive, "vibranceMinimumSlopeNegative": vibrance_negative,
        "mixerSaturationMinimumSlope": saturation_slope, "luminanceFactorRange": [1 - LUMINANCE_GAIN, 1 + LUMINANCE_GAIN],
        "thresholds": {"hueMinimum": 0.0575, "vibrance": 0.3125},
    }, sort_keys=True))
    return 0


def main():
    arguments = sys.argv[1:]
    if not arguments:
        fail("usage: s10_color.py selftest | grid | weights <hue> | (math|tat) <spec.json>")
    mode = arguments[0]
    if mode == "selftest":
        return selftest()
    if mode == "grid":
        return grid_mode()
    if mode == "weights" and len(arguments) == 2:
        h = float(arguments[1])
        weights = band_weights(h)
        print(json.dumps({"hue": h, "weights": weights, "dominant": BANDS[tat_dominant(h)]}, sort_keys=True))
        return 0
    if mode == "math" and len(arguments) == 2:
        return math_mode(load(arguments[1]))
    if mode == "tat" and len(arguments) == 2:
        spec = load(arguments[1])
        values = tat_values(float(spec["hue"]), [int(v) for v in spec["start"]], int(spec["deltaV"]))
        print(json.dumps({"values": values, "dominant": BANDS[tat_dominant(float(spec["hue"]))],
                          "weights": band_weights(float(spec["hue"]))}, sort_keys=True))
        return 0
    fail(f"unknown mode or arguments: {' '.join(arguments)}")


if __name__ == "__main__":
    sys.exit(main())
