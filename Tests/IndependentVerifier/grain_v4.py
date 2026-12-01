#!/usr/bin/env python3
"""Independent Float64 oracle of grain version 4 (ADR-103; E-FX card 3 arm G4, frozen state
ae6bc45c8d1b95e069f71c009b9f3b0ff8760ac7c5ddc399ec3d08be6ed2cc08).

Standard library only. Test-only; never shipped. It shares no code with the app: the frozen parameters and the
definitions are typed again from the card (`predeclared.md` section 1, `s/fx3_grain.py` field4/blur1/G_of) and
from ADR-103 (the fixed seed, the image-anchored lattice). The app sums the field separably, with the 3x3
binomial high-pass folded into two separable sums; this oracle builds the combined two-dimensional kernel
K = G x G - h * (B1 conv (G x G)) explicitly, one entry at a time, and sums K against the lattice directly.

  grain_v4.py field <spec>   {"frame":{...},"seed","size","roughness","pixels":[[i,j],...]}
                               -> per pixel: lattice point, F0, F1, F, Fc
  grain_v4.py grain <spec>   {"cases":[{"rgb":[r,g,b],"field":Fc,"amount","size","roughness"}]} -> rgb', V, V'
  grain_v4.py laws           sigma0, sigma1, h, amplitude at the knots and between them
  grain_v4.py seed           the fixed seed (ADR-103) as an integer

A frame is the S15 oracle's {"sourceWidth","sourceHeight","frameX","frameY","frameWidth","frameHeight","angle",
"quarterTurns","flipH","outputWidth","outputHeight","originX","originY"}. Pixels [i, j] are columns and rows of the
rendered image, row 0 at the top. Every mode prints one JSON object and exits 0, or prints the reason on stderr and
exits 2.
"""
import functools
import json
import math
import sys

sys.dont_write_bytecode = True

# --- ADR-103 ----------------------------------------------------------------------------------------
SEED = 0x54524731  # "TRG1"

# --- The frozen state (E-FX card 3, arm G4; 4 significant digits) -------------------------------------
S0, DS = 0.2731, (0.009483, 0.3161, 0.2913, 0.2916, 0.1548)
MS = {0: 2.976, 10: 1.703, 25: 1.0, 50: 0.8842, 75: 0.86, 100: 1.016}
MR = {0: 1.53, 25: 1.146, 50: 1.0, 75: 1.129, 100: 1.34}
C_R, K_A, ETA_A, GAMMA = 1.786, 0.06165, 0.9759, 2.271
H = {0: 0.8948, 10: 0.0, 25: 0.6687, 100: 0.0}
BOUND = 4.0
Y_ROW = (0.2790587937268015, 0.6753179325300688, 0.04562327164895299)  # linear Rec.2020 -> XYZ (D50), Y
FLOOR = 1e-12

# --- The PCG lattice (S10-S15 operator sheets 6.2; unchanged in v4) -----------------------------------
MASK32 = 0xFFFFFFFF


def pcg(v):
    state = (v * 747796405 + 2891336453) & MASK32
    word = (((state >> ((state >> 28) + 4)) ^ state) * 277803737) & MASK32
    return ((word >> 22) ^ word) & MASK32


def lattice(seed, octave, qx, qy):
    h = pcg((seed + octave * 0x9E3779B9) & MASK32)
    h = pcg((h + (qx & MASK32)) & MASK32)
    h = pcg((h + (qy & MASK32)) & MASK32)
    return ((h >> 8) + 0.5) * 2.0 ** -23 - 1.0


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(2)


def interp(x, knots):
    xs = sorted(knots)
    if x <= xs[0]:
        return knots[xs[0]]
    if x >= xs[-1]:
        return knots[xs[-1]]
    for a, b in zip(xs, xs[1:]):
        if a <= x < b:
            return knots[a] + (x - a) * (knots[b] - knots[a]) / (b - a)
    return knots[xs[-1]]


def sigma0(size):
    knots, total = {0: S0}, S0
    for k, d in zip((10, 25, 50, 75, 100), DS):
        total += d
        knots[k] = total
    return interp(size, knots)


def high_pass(size):
    return interp(size, H) if size < 25 else 0.0


def amplitude(amount, size, roughness):
    if amount <= 0:
        return 0.0
    return K_A * (amount / 100.0) ** ETA_A * interp(size, MS) * interp(roughness, MR)


# --- The frame (as the S15 oracle; typed again) -------------------------------------------------------
def undo_dihedral(x, y, width, height, quarter_turns, flip):
    if flip:
        x = width - 1 - x
    w, h = width, height
    for _ in range(quarter_turns % 4):
        x, y = y, w - 1 - x
        w, h = h, w
    return x, y


def round_half_away(v):
    return int(math.floor(v + 0.5)) if v >= 0 else -int(math.floor(-v + 0.5))


def lattice_point(frame, i, j):
    """The pixel-aligned lattice point of image pixel (i, j) and the render steps."""
    xk, yk = undo_dihedral(frame["originX"] + i, frame["originY"] + j, frame["outputWidth"], frame["outputHeight"],
                           frame["quarterTurns"], frame["flipH"])
    odd = frame["quarterTurns"] % 2 == 1
    wk, hk = (frame["outputHeight"], frame["outputWidth"]) if odd else (frame["outputWidth"], frame["outputHeight"])
    step_x, step_y = frame["frameWidth"] / wk, frame["frameHeight"] / hk
    return (round_half_away(frame["frameX"] + (xk + 0.5) * step_x - 0.5), round_half_away(frame["frameY"] + (yk + 0.5) * step_y - 0.5),
            step_x, step_y)


# --- The field -----------------------------------------------------------------------------------------
def taps(sigma):
    r = math.ceil(3.0 * sigma) + 1
    raw = {j: math.exp(-(j * j) / (2.0 * sigma * sigma)) for j in range(-r, r + 1)}
    total = sum(raw[j] for j in range(-r, r + 1))
    return {j: w / total for j, w in raw.items()}


def render_sigma(sigma, step):
    """At or above 100 %: sigma; below: the variance of a box average over `step` lattice points is added."""
    return sigma if step <= 1 else math.sqrt(sigma * sigma + (step * step - 1.0) / 12.0)


BINOMIAL = {-1: 0.25, 0: 0.5, 1: 0.25}


def kernel_2d(gx, gy, h):
    """K(a, b) = gx(a) gy(b) - h * sum_{da, db} B(da) B(db) gx(a - da) gy(b - db), every entry explicitly."""
    kernel = {}
    reach_x = max(gx) + (1 if h > 0 else 0)
    reach_y = max(gy) + (1 if h > 0 else 0)
    for b in range(-reach_y, reach_y + 1):
        for a in range(-reach_x, reach_x + 1):
            value = gx.get(a, 0.0) * gy.get(b, 0.0)
            if h > 0:
                blurred = 0.0
                for db, wb in BINOMIAL.items():
                    for da, wa in BINOMIAL.items():
                        blurred += wa * wb * gx.get(a - da, 0.0) * gy.get(b - db, 0.0)
                value -= h * blurred
            kernel[(a, b)] = value
    return kernel


def octave_parts(size, octave, h):
    """Full-resolution normaliser and the high-pass's relative deviation, from the 2-D kernel itself."""
    sigma = sigma0(size) * (1.0 if octave == 0 else C_R)
    g = taps(sigma)
    plain = kernel_2d(g, g, 0.0)
    norm = 1.0 / math.sqrt(sum(v * v for v in plain.values()) / 3.0)
    if h <= 0:
        return sigma, norm, 1.0
    passed = kernel_2d(g, g, h)
    return sigma, norm, math.sqrt(sum(v * v for v in passed.values()) / sum(v * v for v in plain.values()))


@functools.lru_cache(maxsize=64)
def octave_kernel(size, octave, step_x, step_y):
    """(the 2-D kernel entries, the normaliser, the high-pass deviation) of one octave at one render step."""
    h = high_pass(size)
    sigma, norm, deviation = octave_parts(size, octave, h)
    kernel = kernel_2d(taps(render_sigma(sigma, step_x)), taps(render_sigma(sigma, step_y)), h)
    return tuple(kernel.items()), norm, deviation


def field(frame, seed, size, roughness, i, j):
    qx, qy, step_x, step_y = lattice_point(frame, i, j)
    h = high_pass(size)
    parts = []
    for octave in (0, 1):
        kernel, norm, deviation = octave_kernel(size, octave, step_x, step_y)
        total = 0.0
        for (a, b), weight in kernel:
            total += weight * lattice(seed, octave, qx + a, qy + b)
        parts.append((norm * total, deviation))
    theta = (math.pi / 2.0) * roughness / 100.0
    m0, m1 = math.cos(theta), math.sin(theta)
    f = m0 * parts[0][0] + m1 * parts[1][0]
    if h > 0:
        f /= math.sqrt(m0 * m0 * parts[0][1] ** 2 + m1 * m1 * parts[1][1] ** 2)
    return (qx, qy), parts[0][0], parts[1][0], f, BOUND * math.tanh(f / BOUND)


def grain_pixel(rgb, fc, amount, size, roughness):
    y = sum(w * c for w, c in zip(Y_ROW, rgb))
    v = max(y, 0.0) ** (1.0 / GAMMA)
    shifted_v = max(v + amplitude(amount, size, roughness) * fc, 0.0)
    shifted = shifted_v ** GAMMA
    if y > FLOOR:
        out = [c * shifted / y for c in rgb]
    else:
        out = [c + (shifted - max(y, 0.0)) for c in rgb]
    return out, v, shifted_v


# --- Modes -----------------------------------------------------------------------------------------------
def load(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as error:
        fail("cannot read the spec: %s" % error)


def field_mode(spec):
    rows = []
    for i, j in spec["pixels"]:
        point, f0, f1, f, fc = field(spec["frame"], spec["seed"], spec["size"], spec["roughness"], i, j)
        rows.append({"lattice": list(point), "f0": f0, "f1": f1, "f": f, "fc": fc})
    return {"pixels": rows}


def grain_mode(spec):
    out = []
    for case in spec["cases"]:
        rgb, v, shifted_v = grain_pixel(case["rgb"], case["field"], case["amount"], case["size"], case["roughness"])
        out.append({"rgb": rgb, "v": v, "vPrime": shifted_v})
    return {"cases": out}


def laws_mode():
    rows = []
    for size in (0, 5, 10, 17, 24, 25, 26, 50, 60, 75, 100):
        for roughness in (0, 25, 38, 50, 100):
            rows.append({"size": size, "roughness": roughness, "sigma0": sigma0(size), "sigma1": C_R * sigma0(size),
                         "highPass": high_pass(size), "amplitude50": amplitude(50, size, roughness),
                         "amplitude100": amplitude(100, size, roughness)})
    return {"gamma": GAMMA, "rows": rows}


def main():
    arguments = sys.argv[1:]
    if not arguments:
        fail(__doc__)
    if arguments[0] == "seed":
        print(json.dumps({"seed": SEED}))
        return
    if arguments[0] == "laws":
        print(json.dumps(laws_mode()))
        return
    table = {"field": field_mode, "grain": grain_mode}
    if arguments[0] not in table or len(arguments) != 2:
        fail(__doc__)
    print(json.dumps(table[arguments[0]](load(arguments[1]))))


if __name__ == "__main__":
    main()
