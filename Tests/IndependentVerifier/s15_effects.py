#!/usr/bin/env python3
"""Independent Float64 oracle of S15: the post-crop vignette (OP-VIGNETTE-PC-1, Highlight Priority
style) and grain (OP-GRAIN-1: PCG hash, integer lattice, Gaussian field, bounded field, Oklab L).

Standard library only. Test-only; never shipped. It shares no code with the app: every number and
formula below is typed again from the S10-S15 operator sheets (sections 0.2, 0.4, 6.1, 6.2) and the
S16 brief section 3 ("Crop-relative stages"). The field is summed here directly in two dimensions,
one lattice point at a time; the app sums it separably and caches it.

  s15_effects.py selftest            the operator sheets' printed fixture values, PASS/FAIL each
  s15_effects.py vignette <spec>     {"frame":{...},"values":{"amount","midpoint","roundness",
                                       "feather","highlights"},"pixels":[[i,j],...],
                                       "rgb":[r,g,b]} -> per pixel: u, v, r, e, rgb'
  s15_effects.py field <spec>        {"frame":{...},"seed","size","roughness","pixels":[[i,j],...]}
                                       -> per pixel: lattice point, source point, F0, F1, F, Fc
  s15_effects.py grain <spec>        {"cases":[{"rgb":[r,g,b],"field":Fc,"amount":a}]} -> rgb'
  s15_effects.py render <spec>       {"frame":{...},"vignette":{...}|null,"grain":{"amount",
                                       "size","roughness","seed"}|null,"pixels":[[i,j,r,g,b],...]}
                                       -> rgb' after the vignette, then grain (graph order)
  s15_effects.py seed <variant uuid> the grain seed of a variant (first four bytes, big-endian, of
                                       SHA-256(16 id bytes + "grain"))
  s15_effects.py mono                the build-time slope facts: vignette dY'/dY, grain dL'/dL
  s15_effects.py stats <spec>        {"size","step","count"} -> the field's standard deviation at
                                       one lattice step per pixel, octave 0 and octave 1
  s15_effects.py dihedral <spec>     {"width","height"} (K, before the turn) -> for each of the
                                       eight elements the K pixel of every output pixel

A frame is {"sourceWidth","sourceHeight","frameX","frameY","frameWidth","frameHeight","angle",
"quarterTurns","flipH","outputWidth","outputHeight","originX","originY"}: the crop rectangle in
the straightened frame (full-resolution source pixels), the straighten angle in degrees, the
user's quarter turns (clockwise) and horizontal flip, the size of the whole output frame at this
render's scale and the first pixel of the rendered image inside it. Pixels [i, j] are columns and
rows of the rendered image, row 0 at the top.

Every mode prints one JSON object on stdout and exits 0, or prints the reason on stderr and exits 2.
"""
import hashlib
import json
import math
import sys
import uuid

sys.dont_write_bytecode = True

# --- Section 0.2 --------------------------------------------------------------------------------
LUMA = (0.2627, 0.6780, 0.0593)
FLOOR = 2.0 ** -20
GRAY = 0.18
# --- Section 0.4: pinned, normalized Oklab (extended linear Rec.2020, D65) ---------------------
RGB_TO_LMS = (
    (0.6167557879, 0.3601984021, 0.0230458100),
    (0.2651330603, 0.6358393714, 0.0990275683),
    (0.1001026313, 0.2039065205, 0.6959908482),
)
LMS_TO_LAB = (
    (0.2104542553, 0.7936177850, -0.0040720468),
    (1.9779984951, -2.4285922050, 0.4505937099),
    (0.0259040371, 0.7827717289, -0.8086757660),
)
# --- Section 6.1 (tune) -------------------------------------------------------------------------
VIGNETTE_EV = 1.5              # A = 1.5 * amount / 100 EV
MIDPOINT_BASE = 0.25           # m = 0.25 + midpoint / 100
FEATHER_BASE = 0.02            # f = 0.02 + 1.18 * feather / 100
FEATHER_SPAN = 1.18
ROUNDNESS_EXPONENT = 6.0       # p = 2 + 6 * max(0, -rho)
HIGHLIGHT_START = 1.0          # S((L - 1) / 2)
HIGHLIGHT_SPAN = 2.0
# --- Section 6.2 (tune) -------------------------------------------------------------------------
PCG_MULTIPLIER = 747796405
PCG_INCREMENT = 2891336453
PCG_OUTPUT = 277803737
OCTAVE_STEP = 0x9E3779B9
SIGMA_BASE = 0.5               # sigma0 = 0.5 + 2 * size / 100 source pixels
SIGMA_SPAN = 2.0
SIGMA_FLOOR = 0.5              # sigma1 = max(0.5, sigma0 / 2)
GRAIN_AMPLITUDE = 0.04         # L' = L + 0.04 * (amount / 100) * bump(L; 0.55, 0.35) * Fc
GRAIN_CENTER = 0.55
GRAIN_WIDTH = 0.35
FIELD_BOUND = 4.0              # Fc = 4 * tanh(F / 4)
MASK32 = 0xFFFFFFFF


def fail(message):
    sys.stderr.write(message + "\n")
    sys.exit(2)


def smooth(t):
    x = min(max(t, 0.0), 1.0)
    return x * x * (3.0 - 2.0 * x)


def bump(x, center, width):
    return 1.0 - smooth(abs(x - center) / width)


# --- Oklab ----------------------------------------------------------------------------------------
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
    return tuple(row[0] * v[0] + row[1] * v[1] + row[2] * v[2] for row in m)


def signed_cbrt(x):
    return math.copysign(abs(x) ** (1.0 / 3.0), x)


def oklab(rgb):
    return apply3(LMS_TO_LAB, tuple(signed_cbrt(x) for x in apply3(RGB_TO_LMS, rgb)))


def rgb_from_oklab(lab):
    return apply3(LMS_TO_RGB, tuple(x * x * x for x in apply3(LAB_TO_LMS, lab)))


# --- The frame (S16 brief sections 1-3) ------------------------------------------------------------
def frame_of(spec):
    keys = ("sourceWidth", "sourceHeight", "frameX", "frameY", "frameWidth", "frameHeight", "angle", "quarterTurns", "flipH",
            "outputWidth", "outputHeight", "originX", "originY")
    for key in keys:
        if key not in spec:
            fail("frame is missing " + key)
    return spec


def undo_dihedral(x, y, width, height, quarter_turns, flip):
    """The K pixel of output pixel (x, y); the output frame is width x height.

    D is `quarter_turns` clockwise quarter turns, then an optional horizontal flip. One clockwise
    turn sends pixel (a, b) of a wp x hp image to (hp - 1 - b, a) of an hp x wp image.
    """
    if flip:
        x = width - 1 - x
    w, h = width, height
    for _ in range(quarter_turns % 4):
        # (x, y) in a w x h image came from (y, w - 1 - x) in the h x w image before the turn.
        x, y = y, w - 1 - x
        w, h = h, w
    return x, y


def k_size(frame):
    odd = frame["quarterTurns"] % 2 == 1
    return (frame["outputHeight"], frame["outputWidth"]) if odd else (frame["outputWidth"], frame["outputHeight"])


def lattice_point(frame, i, j):
    """The lattice coordinate (the straightened frame T) of the centre of image pixel (i, j)."""
    x = frame["originX"] + i
    y = frame["originY"] + j
    xk, yk = undo_dihedral(x, y, frame["outputWidth"], frame["outputHeight"], frame["quarterTurns"], frame["flipH"])
    wk, hk = k_size(frame)
    step_x = frame["frameWidth"] / wk
    step_y = frame["frameHeight"] / hk
    return frame["frameX"] + (xk + 0.5) * step_x, frame["frameY"] + (yk + 0.5) * step_y, step_x, step_y


def source_point(frame, p):
    """p_S' = c + R(theta) (p_T - c), R = [[cos, -sin], [sin, cos]] in y-down pixels."""
    cx, cy = frame["sourceWidth"] / 2.0, frame["sourceHeight"] / 2.0
    t = math.radians(frame["angle"])
    dx, dy = p[0] - cx, p[1] - cy
    return cx + math.cos(t) * dx - math.sin(t) * dy, cy + math.sin(t) * dx + math.cos(t) * dy


def lattice_from_source(frame, s):
    """q = R(-theta) (p_S' - c) + c (S16 brief section 3)."""
    cx, cy = frame["sourceWidth"] / 2.0, frame["sourceHeight"] / 2.0
    t = math.radians(-frame["angle"])
    dx, dy = s[0] - cx, s[1] - cy
    return cx + math.cos(t) * dx - math.sin(t) * dy, cy + math.sin(t) * dx + math.cos(t) * dy


# --- Section 6.1: the post-crop vignette -----------------------------------------------------------
def vignette_radius(u0, v0, width, height, roundness):
    rho = roundness / 100.0
    u, v = u0, v0
    if rho > 0:
        longest = max(width, height)
        u = u * ((1.0 - rho) + rho * width / longest)
        v = v * ((1.0 - rho) + rho * height / longest)
    p = 2.0 + ROUNDNESS_EXPONENT * max(0.0, -rho)
    return (abs(u) ** p + abs(v) ** p) ** (1.0 / p)


def vignette_weight(r, midpoint, feather):
    m = MIDPOINT_BASE + midpoint / 100.0
    f = FEATHER_BASE + FEATHER_SPAN * feather / 100.0
    return smooth((r - (m - f / 2.0)) / f)


def vignette_gain(y, e, amount, highlights):
    a = VIGNETTE_EV * amount / 100.0
    if a < 0:
        l = math.log2(max(y, FLOOR) / GRAY)
        a = a * (1.0 - (highlights / 100.0) * smooth((l - HIGHLIGHT_START) / HIGHLIGHT_SPAN))
    return 2.0 ** (a * e)


def vignette_coordinates(frame, i, j):
    u0 = (frame["originX"] + i + 0.5) / frame["outputWidth"] * 2.0 - 1.0
    v0 = (frame["originY"] + j + 0.5) / frame["outputHeight"] * 2.0 - 1.0
    odd = frame["quarterTurns"] % 2 == 1
    width = frame["frameHeight"] if odd else frame["frameWidth"]
    height = frame["frameWidth"] if odd else frame["frameHeight"]
    return u0, v0, width, height


def vignette_pixel(frame, values, i, j, rgb):
    u0, v0, width, height = vignette_coordinates(frame, i, j)
    r = vignette_radius(u0, v0, width, height, values["roundness"])
    e = vignette_weight(r, values["midpoint"], values["feather"])
    if values["amount"] == 0:
        return {"u": u0, "v": v0, "r": r, "e": e, "rgb": list(rgb)}
    y = sum(w * c for w, c in zip(LUMA, rgb))
    gain = vignette_gain(y, e, values["amount"], values["highlights"])
    return {"u": u0, "v": v0, "r": r, "e": e, "rgb": [c * gain for c in rgb]}


# --- Section 6.2: grain ----------------------------------------------------------------------------
def pcg(v):
    state = (v * PCG_MULTIPLIER + PCG_INCREMENT) & MASK32
    word = (((state >> ((state >> 28) + 4)) ^ state) * PCG_OUTPUT) & MASK32
    return ((word >> 22) ^ word) & MASK32


def lattice_value(seed, octave, qx, qy):
    h = pcg((seed + octave * OCTAVE_STEP) & MASK32)
    h = pcg((h + (qx & MASK32)) & MASK32)
    h = pcg((h + (qy & MASK32)) & MASK32)
    return ((h >> 8) + 0.5) * 2.0 ** -23 - 1.0


def octave_sigma(size, octave):
    sigma0 = SIGMA_BASE + SIGMA_SPAN * size / 100.0
    return sigma0 if octave == 0 else max(SIGMA_FLOOR, sigma0 / 2.0)


def effective_sigma(sigma, step):
    """sqrt(sigma^2 + (0.5 / s)^2 - 0.25) with s = 1 / step (C-30)."""
    return math.sqrt(sigma * sigma + 0.25 * (step * step - 1.0))


def axis_weights(q, sigma):
    """The lattice taps of one axis at coordinate q: 2R taps, R = ceil(3 sigma) + 1, normalized."""
    radius = math.ceil(3.0 * sigma) + 1
    first = math.floor(q) - radius + 1
    raw = [math.exp(-((q - (first + n)) ** 2) / (2.0 * sigma * sigma)) for n in range(2 * radius)]
    total = sum(raw)
    return first, [w / total for w in raw]


def normalizer(sigma):
    """c(sigma): makes Var(F) = 1 at full resolution; summed at offset (0.5, 0.5) over the taps
    within ceil(4 sigma) + 1 of the pixel (the window of the sheet's printed values)."""
    radius = math.ceil(4.0 * sigma) + 1
    raw = [math.exp(-((0.5 - k) ** 2) / (2.0 * sigma * sigma)) for k in range(-radius + 1, radius + 1)]
    total = sum(raw)
    one = sum((w / total) ** 2 for w in raw)
    # The lattice values are uniform in (-1, 1): variance 1/3. The 2-D weights are the outer product.
    return 1.0 / math.sqrt(one * one / 3.0)


def octave_field(seed, octave, size, qx, qy, step_x, step_y):
    sigma = octave_sigma(size, octave)
    first_x, wx = axis_weights(qx, effective_sigma(sigma, step_x))
    first_y, wy = axis_weights(qy, effective_sigma(sigma, step_y))
    total = 0.0
    for ny, weight_y in enumerate(wy):
        for nx, weight_x in enumerate(wx):
            total += weight_x * weight_y * lattice_value(seed, octave, first_x + nx, first_y + ny)
    return normalizer(sigma) * total


def field(seed, size, roughness, qx, qy, step_x, step_y):
    f0 = octave_field(seed, 0, size, qx, qy, step_x, step_y)
    f1 = octave_field(seed, 1, size, qx, qy, step_x, step_y)
    theta = (math.pi / 2.0) * roughness / 100.0
    f = math.cos(theta) * f0 + math.sin(theta) * f1
    return f0, f1, f, FIELD_BOUND * math.tanh(f / FIELD_BOUND)


def grain_pixel(rgb, fc, amount):
    if amount == 0:
        return list(rgb)
    lab = oklab(rgb)
    lightness = lab[0] + GRAIN_AMPLITUDE * (amount / 100.0) * bump(lab[0], GRAIN_CENTER, GRAIN_WIDTH) * fc
    return list(rgb_from_oklab((lightness, lab[1], lab[2])))


def grain_seed(variant):
    data = uuid.UUID(variant).bytes + b"grain"
    return int.from_bytes(hashlib.sha256(data).digest()[:4], "big")


# --- Modes -----------------------------------------------------------------------------------------
def load(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as error:
        fail("cannot read the spec: %s" % error)


def vignette_mode(spec):
    frame = frame_of(spec["frame"])
    rgb = spec.get("rgb", [GRAY, GRAY, GRAY])
    return {"pixels": [vignette_pixel(frame, spec["values"], i, j, rgb) for i, j in spec["pixels"]]}


def field_mode(spec):
    frame = frame_of(spec["frame"])
    rows = []
    for i, j in spec["pixels"]:
        qx, qy, step_x, step_y = lattice_point(frame, i, j)
        f0, f1, f, fc = field(spec["seed"], spec["size"], spec["roughness"], qx, qy, step_x, step_y)
        source = source_point(frame, (qx, qy))
        back = lattice_from_source(frame, source)
        rows.append({"lattice": [qx, qy], "source": list(source), "latticeFromSource": list(back), "f0": f0, "f1": f1, "f": f, "fc": fc})
    return {"pixels": rows}


def grain_mode(spec):
    return {"cases": [{"rgb": grain_pixel(case["rgb"], case["field"], case["amount"])} for case in spec["cases"]]}


def render_mode(spec):
    frame = frame_of(spec["frame"])
    vignette = spec.get("vignette")
    grain = spec.get("grain")
    rows = []
    for i, j, r, g, b in spec["pixels"]:
        rgb = [r, g, b]
        if vignette is not None and vignette["amount"] != 0:
            rgb = vignette_pixel(frame, vignette, i, j, rgb)["rgb"]
        fc = None
        if grain is not None and grain["amount"] != 0:
            qx, qy, step_x, step_y = lattice_point(frame, i, j)
            fc = field(grain["seed"], grain["size"], grain["roughness"], qx, qy, step_x, step_y)[3]
            rgb = grain_pixel(rgb, fc, grain["amount"])
        rows.append({"rgb": list(rgb), "fc": fc})
    return {"pixels": rows}


def mono_mode():
    # Vignette: least dY'/dY over Y in (0, 4], amounts -100 and -50, highlights 0, 50, 100.
    worst_vignette = float("inf")
    for amount in (-100, -50):
        for highlights in (0, 50, 100):
            for e in (0.3, 1.0):
                previous = None
                for n in range(1, 40001):
                    y = n / 10000.0
                    out = y * vignette_gain(y, e, amount, highlights)
                    if previous is not None:
                        worst_vignette = min(worst_vignette, (out - previous) * 10000.0)
                    previous = out
    # Grain: least dL'/dL over L in [0, 1], amount 100, the bounded field at its two ends.
    worst_grain = float("inf")
    for fc in (-FIELD_BOUND, FIELD_BOUND):
        previous = None
        for n in range(0, 100001):
            lightness = n / 100000.0
            out = lightness + GRAIN_AMPLITUDE * bump(lightness, GRAIN_CENTER, GRAIN_WIDTH) * fc
            if previous is not None:
                worst_grain = min(worst_grain, (out - previous) * 100000.0)
            previous = out
    analytic = 1.0 - GRAIN_AMPLITUDE * FIELD_BOUND * 1.5 / GRAIN_WIDTH
    return {"vignetteMinimumSlope": worst_vignette, "vignetteBound": 2.0 ** -1.5, "grainMinimumSlope": worst_grain,
            "grainAnalyticBound": analytic}


def stats_mode(spec):
    size, step, count = spec["size"], spec["step"], spec["count"]
    seed = spec.get("seed", 1653368407)
    side = int(math.ceil(math.sqrt(count)))
    result = {}
    for octave in (0, 1):
        total = 0.0
        squares = 0.0
        n = 0
        for j in range(side):
            for i in range(side):
                # Samples 9 pixels apart: farther than the taps reach at these sizes, so independent.
                qx = (i * 9 + 0.5) * step
                qy = (j * 9 + 0.5) * step
                value = octave_field(seed, octave, size, qx, qy, step, step)
                total += value
                squares += value * value
                n += 1
        mean = total / n
        result["octave%d" % octave] = {"mean": mean, "sd": math.sqrt(max(squares / n - mean * mean, 0.0)), "samples": n}
    return result


def analytic_sd(size, octave, step, offsets=64):
    """The field's standard deviation at one lattice step per pixel, averaged over pixel offsets."""
    sigma = octave_sigma(size, octave)
    sigma_e = effective_sigma(sigma, step)
    mean = 0.0
    for n in range(offsets):
        _, weights = axis_weights((n + 0.5) * step, sigma_e)
        mean += sum(w * w for w in weights)
    mean /= offsets
    return normalizer(sigma) * math.sqrt(mean * mean / 3.0)


def dihedral_mode(spec):
    wk, hk = spec["width"], spec["height"]
    elements = []
    for flip in (False, True):
        for turns in range(4):
            wo, ho = (hk, wk) if turns % 2 == 1 else (wk, hk)
            grid = [[list(undo_dihedral(x, y, wo, ho, turns, flip)) for x in range(wo)] for y in range(ho)]
            elements.append({"quarterTurns": turns, "flipH": flip, "outputWidth": wo, "outputHeight": ho, "source": grid})
    return {"elements": elements}


def rotate_clockwise(grid):
    """A list-of-rows image turned a quarter turn clockwise (the definition, by construction)."""
    height, width = len(grid), len(grid[0])
    return [[grid[height - 1 - c][r] for c in range(height)] for r in range(width)]


def selftest():
    checks = []

    def check(name, value, expected, tolerance):
        ok = abs(value - expected) <= tolerance
        checks.append({"name": name, "value": value, "expected": expected, "tolerance": tolerance, "pass": ok})

    def exact(name, value, expected):
        checks.append({"name": name, "value": value, "expected": expected, "tolerance": 0, "pass": value == expected})

    # 6.1 geometry endpoints (3:2 frame).
    check("vignette r centre", vignette_radius(0, 0, 6000, 4000, 0), 0.0, 0)
    check("vignette r edge midpoint", vignette_radius(1, 0, 6000, 4000, 0), 1.0, 1e-15)
    check("vignette r corner rho 0", vignette_radius(1, 1, 6000, 4000, 0), 1.4142, 5e-5)
    check("vignette r corner rho -1", vignette_radius(1, 1, 6000, 4000, -100), 1.0905, 5e-5)
    check("vignette r corner rho +1 at 3:2", vignette_radius(1, 1, 6000, 4000, 100), 1.2019, 5e-5)
    # 6.1 falloff fixtures.
    for r, expected in ((0.0, 0.0), (0.5, 0.0229), (0.75, 0.5), (1.0, 0.9771), (1.4142, 1.0)):
        check("vignette e(50, 50) at r=%g" % r, vignette_weight(r, 50, 50), expected, 5e-5)
    check("vignette e(45, 78) at r=1", vignette_weight(1.0, 45, 78), 0.9136, 5e-5)
    # 6.1 equation fixtures.
    check("vignette Y 0.18 e 1 amount -100 hl 0", 0.18 * vignette_gain(0.18, 1.0, -100, 0), 0.0636396, 5e-8)
    check("vignette Y 1 e 1 amount -100 hl 100", 1.0 * vignette_gain(1.0, 1.0, -100, 100), 0.836973, 5e-7)
    check("vignette Y 0.18 e 0.5 amount +50", 0.18 * vignette_gain(0.18, 0.5, 50, 100), 0.233431, 5e-7)
    # 6.2 hash fixtures.
    for value, expected in ((0, 129708002), (1, 2831084092), (2, 2055130248), (2 ** 32 - 1, 3861530882), (123456789, 4272394698)):
        exact("pcg(%d)" % value, pcg(value), expected)
    for (x, y), expected in (((0, 0), -0.973507226), ((1, 0), -0.496079862), ((0, 1), -0.119647801), ((-1, -1), -0.942881167),
                             ((6959, 4639), -0.449126065)):
        check("lattice(%d, %d)" % (x, y), lattice_value(1653368407, 0, x, y), expected, 5e-10)
    # 6.2 normalizers.
    for sigma, expected in ((0.5, 3.5910), (1.0, 6.1406), (1.5, 9.2099), (2.5, 15.3496)):
        check("c(%g)" % sigma, normalizer(sigma), expected, 5e-5)
    # 6.2 scale consistency: relative standard deviation at size 25, octave 0.
    check("sd at scale 1", analytic_sd(25, 0, 1.0), 1.0, 2e-3)
    check("sd at scale 0.5", analytic_sd(25, 0, 2.0), 0.756, 0.03 * 0.756)
    check("sd at scale 0.368", analytic_sd(25, 0, 1.0 / 0.368), 0.621, 0.03 * 0.621)
    # 6.2 bounded field: the least slope of L -> L'.
    mono = mono_mode()
    check("grain analytic slope bound", mono["grainAnalyticBound"], 0.314, 5e-4)
    checks.append({"name": "grain measured slope >= bound", "value": mono["grainMinimumSlope"], "expected": mono["grainAnalyticBound"],
                   "tolerance": 1e-6, "pass": mono["grainMinimumSlope"] >= mono["grainAnalyticBound"] - 1e-6})
    check("vignette least slope", mono["vignetteMinimumSlope"], 0.3536, 5e-5)
    # Oklab: a neutral pixel keeps a = b = 0 and L = cbrt(Y) (to the ten printed decimals of M2's first row).
    lab = oklab((GRAY, GRAY, GRAY))
    check("oklab L of 0.18 gray", lab[0], GRAY ** (1.0 / 3.0), 1e-8)
    check("oklab a of gray", lab[1], 0.0, 1e-9)
    check("oklab b of gray", lab[2], 0.0, 1e-9)
    # The dihedral undo against rotation by construction (5 x 3, asymmetric).
    wk, hk = 5, 3
    base = [[(x, y) for x in range(wk)] for y in range(hk)]
    for flip in (False, True):
        for turns in range(4):
            grid = base
            for _ in range(turns):
                grid = rotate_clockwise(grid)
            if flip:
                grid = [list(reversed(row)) for row in grid]
            wo, ho = len(grid[0]), len(grid)
            same = all(tuple(grid[y][x]) == undo_dihedral(x, y, wo, ho, turns, flip) for y in range(ho) for x in range(wo))
            checks.append({"name": "dihedral turns %d flip %s" % (turns, flip), "value": int(same), "expected": 1, "tolerance": 0,
                           "pass": same})
    # The lattice is attached to the photo: q = R(-theta)(p_S' - c) + c for theta = 1.72 and D != identity.
    frame = {"sourceWidth": 6960, "sourceHeight": 4640, "frameX": 148.4916, "frameY": 98.9944, "frameWidth": 6663.015,
             "frameHeight": 4442.01, "angle": 1.72, "quarterTurns": 1, "flipH": True, "outputWidth": 4442, "outputHeight": 6663,
             "originX": 0, "originY": 0}
    qx, qy, _, _ = lattice_point(frame, 1234, 4321)
    back = lattice_from_source(frame, source_point(frame, (qx, qy)))
    check("lattice from source x", back[0], qx, 1e-9)
    check("lattice from source y", back[1], qy, 1e-9)
    # The seed rule (the same bytes as hashlib).
    exact("seed is 32 bits", grain_seed("00112233-4455-6677-8899-aabbccddeeff") <= MASK32, True)
    passed = all(c["pass"] for c in checks)
    return {"pass": passed, "checks": checks}


def main():
    arguments = sys.argv[1:]
    if not arguments:
        fail(__doc__)
    mode = arguments[0]
    if mode == "selftest":
        result = selftest()
        print(json.dumps(result))
        sys.exit(0 if result["pass"] else 2)
    if mode == "mono":
        print(json.dumps(mono_mode()))
        return
    if mode == "seed":
        if len(arguments) != 2:
            fail("seed needs a variant uuid")
        try:
            print(json.dumps({"variant": arguments[1].lower(), "seed": grain_seed(arguments[1])}))
        except ValueError:
            fail("not a uuid: " + arguments[1])
        return
    table = {"vignette": vignette_mode, "field": field_mode, "grain": grain_mode, "render": render_mode, "stats": stats_mode,
             "dihedral": dihedral_mode}
    if mode not in table or len(arguments) != 2:
        fail(__doc__)
    print(json.dumps(table[mode](load(arguments[1]))))


if __name__ == "__main__":
    main()
