#!/usr/bin/env python3
"""Independent Float64 oracle of S13 (Detail): OP-SHARPEN-BASELINE-1 with the candidate masking
rule, its Option diagnostic fields (DIAG-02), the local-filter rules and the anchored provider
noise-reduction mapping. Standard library only; it shares no code with the app.

What it implements (TestWork/S10-S15-prep/operator-sheets.md sections 0.2, 0.3, 0.9, 4.1, 4.2,
4.3; the masking amendment of lab card E-SHARP-b, ADR-062 item 3):

  J      = cbrt(Y), Y = 0.2627 R + 0.6780 G + 0.0593 B (signed cube root)
  G      = Gaussian of J at sigma (normalized, truncated at ceil(3 sigma), half-sample mirror at
           IMAGE borders), separable: rows first, then columns
  F      = Gaussian of J at 0.5 (the fine term), the same rules
  R      = (1 - d) (J - G) + d (J - F)
  g      = 0.5 sqrt((G[x+1] - G[x-1])^2 + (G[y+1] - G[y-1])^2), mirrored neighbours
  theta  = the nearest-rank 95th percentile of g over the frame, the 16-pixel border left out
           (rank k = ceil(95 n / 100) in integers); omega = theta / 3
  e      = 1 when masking is 0 or theta is 0, else S((g - theta m) / omega + 1)
  J'     = J + a e R;  Y' = J'^3
  RGB'   = RGB max(Y', 0) / Y + min(Y', 0)          for Y > F = 2^-20
  RGB'   = RGB + ((cbrt(F) + a e R)^3 - F)           for Y <= F
  sigma  = max(0.5, (radiusTenths / 10) s) at render scale s (surface pixels per source pixel)

Diagnostic display values (direct grayscale, no photo tone curve): Masking e; Radius and Detail
clamp(0.5 + 4 R, 0, 1); Amount the luminance Y of the final output.

Usage:
  s13_detail.py selfcheck            sheet fixtures and internal consistency; exit 0 or 1
  s13_detail.py fixtures             the fixture values as JSON (the Swift tests compare)
  s13_detail.py case <spec.json>     one image through the operator; prints JSON
  s13_detail.py mapping <spec.json>  anchored noise-reduction mapping for a list of cases
"""
import json
import math
import sys

FLOOR = 2.0 ** -20
RHO = 16.0                    # ADR-090.1: the chroma-gain bound (PixelChromaBound.rho)
WEIGHTS = (0.2627, 0.6780, 0.0593)
FINE_SIGMA = 0.5
MINIMUM_SIGMA = 0.5
RESPONSE_GAIN = 4.0
PERCENTILE = (95, 100)
WIDTH_DIVISOR = 3.0
BORDER = 16


def cbrt_exact(value):
    """The signed cube root: a power, then one Newton step (math.cbrt needs Python 3.11)."""
    if value == 0:
        return 0.0
    root = math.copysign(abs(value) ** (1.0 / 3.0), value)
    return root - (root * root * root - value) / (3.0 * root * root)


def smoothstep(t):
    t = min(max(t, 0.0), 1.0)
    return t * t * (3.0 - 2.0 * t)


def luminance(r, g, b):
    return WEIGHTS[0] * r + WEIGHTS[1] * g + WEIGHTS[2] * b


def render_sigma(radius_tenths, scale):
    return max(MINIMUM_SIGMA, radius_tenths / 10 * scale)


def gaussian_weights(sigma):
    radius = int(math.ceil(3 * sigma))
    raw = [math.exp(-(k * k) / (2 * sigma * sigma)) for k in range(0, radius + 1)]
    total = raw[0] + 2 * sum(raw[1:])
    return [value / total for value in raw], radius


def mirror(index, count):
    """Half-sample mirror: -1 -> 0, count -> count - 1, repeated for short axes."""
    while index < 0 or index >= count:
        index = -1 - index if index < 0 else 2 * count - 1 - index
    return index


def blur(plane, width, height, sigma):
    """Separable Gaussian of a row-major plane: rows (x) first, then columns (y)."""
    weights, radius = gaussian_weights(sigma)
    horizontal = [0.0] * (width * height)
    for y in range(height):
        base = y * width
        for x in range(width):
            total = 0.0
            for k in range(-radius, radius + 1):
                total += weights[abs(k)] * plane[base + mirror(x + k, width)]
            horizontal[base + x] = total
    out = [0.0] * (width * height)
    for y in range(height):
        for x in range(width):
            total = 0.0
            for k in range(-radius, radius + 1):
                total += weights[abs(k)] * horizontal[mirror(y + k, height) * width + x]
            out[y * width + x] = total
    return out


def edge_measure(blurred, width, height):
    out = [0.0] * (width * height)
    for y in range(height):
        for x in range(width):
            dx = blurred[y * width + mirror(x + 1, width)] - blurred[y * width + mirror(x - 1, width)]
            dy = blurred[mirror(y + 1, height) * width + x] - blurred[mirror(y - 1, height) * width + x]
            out[y * width + x] = 0.5 * math.sqrt(dx * dx + dy * dy)
    return out


def nearest_rank(values, numerator=PERCENTILE[0], denominator=PERCENTILE[1]):
    finite = sorted(value for value in values if math.isfinite(value))
    if not finite:
        return 0.0
    rank = (numerator * len(finite) + denominator - 1) // denominator
    return finite[max(1, rank) - 1]


def frame_threshold(edges, width, height, border=BORDER):
    """theta_f: the interior (the border left out) when it exists, else the whole frame."""
    if width > 2 * border and height > 2 * border:
        interior = [edges[y * width + x] for y in range(border, height - border) for x in range(border, width - border)]
    else:
        interior = list(edges)
    return nearest_rank(interior)


def eligibility(g, theta, masking):
    m = masking / 100
    if m == 0 or theta <= 0:
        return 1.0
    omega = theta / WIDTH_DIVISOR
    return smoothstep((g - theta * m) / omega + 1.0)


def luminance_map(y, delta):
    """Lambda(Y) = (cbrt(Y) + delta)^3: the sharpened luminance of a pixel with luminance Y (signed cube root)."""
    return (cbrt_exact(y) + delta) ** 3


def changed_pixel(r, g, b, y, j, delta):
    """One output pixel for delta = a e R (operator sheet 4.1 with the floor rule of ADR-086, form L; written
    from the ADR's text). j is the pixel's stored J = cbrt(Y).
      Y > F:  the ratio rule, RGB max(Lambda, 0) / Y + min(Lambda, 0), Lambda = (J + delta)^3.
      Y <= F: the chroma RGB - Y is multiplied by the gain of the floor, max(Lambda(F), 0) / F, and the
              luminance becomes exactly Lambda(Y) = (J + delta)^3.
    The chroma-gain bound (ADR-090.1, rule A', rho = 16; written from the gain-bound design section 4): with
    c = RGB - Y, m = max |c_i| and Y_c = max(Y, F), a pixel with m > 16 Y_c gets Y' + (1 + beta (G - 1)) c,
    beta = 16 Y_c / m, Y' = (J + delta)^3 and G = max(Lambda(Y_c), 0) / Y_c, the chroma gain of the two rules above
    (above F: max(Y', 0) / Y). Every other pixel takes the two rules above unchanged."""
    new_y = (j + delta) ** 3
    floored = max(y, FLOOR)
    m = max(abs(r - y), abs(g - y), abs(b - y))
    if m > RHO * floored:
        gain = max(new_y, 0.0) / y if y > FLOOR else max(luminance_map(FLOOR, delta), 0.0) / FLOOR
        blended = 1 + RHO * floored / m * (gain - 1)
        return new_y + blended * (r - y), new_y + blended * (g - y), new_y + blended * (b - y)
    if y > FLOOR:
        ratio, offset = max(new_y, 0.0) / y, min(new_y, 0.0)
        return r * ratio + offset, g * ratio + offset, b * ratio + offset
    chroma_gain = max(luminance_map(FLOOR, delta), 0.0) / FLOOR
    return chroma_gain * (r - y) + new_y, chroma_gain * (g - y) + new_y, chroma_gain * (b - y) + new_y


def sharpen(rgb, width, height, amount, radius_tenths, detail, masking, scale=1.0, theta=None):
    """The whole operator on a row-major RGB image (3 values per pixel)."""
    count = width * height
    a, d = amount / 100, detail / 100
    sigma = render_sigma(radius_tenths, scale)
    j = [cbrt_exact(luminance(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2])) for i in range(count)]
    coarse = blur(j, width, height, sigma)
    fine = blur(j, width, height, FINE_SIGMA)
    edges = edge_measure(coarse, width, height)
    if theta is None:
        theta = frame_threshold(edges, width, height)
    response = [(1 - d) * (j[i] - coarse[i]) + d * (j[i] - fine[i]) for i in range(count)]
    mask = [eligibility(edges[i], theta, masking) for i in range(count)]
    out = [0.0] * (3 * count)
    out_j = [0.0] * count
    for i in range(count):
        r, g, b = rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2]
        y = luminance(r, g, b)
        delta = a * mask[i] * response[i]
        out_j[i] = j[i] + delta
        out[3 * i], out[3 * i + 1], out[3 * i + 2] = changed_pixel(r, g, b, y, j[i], delta)
    return {
        "sigma": sigma, "radius": int(math.ceil(3 * sigma)), "halo": int(math.ceil(3 * sigma)) + 2, "theta": theta,
        "j": j, "coarse": coarse, "fine": fine, "edge": edges, "response": response, "eligibility": mask, "outJ": out_j,
        "rgb": out,
        "diagnosticMask": mask,
        "diagnosticResponse": [min(max(0.5 + RESPONSE_GAIN * value, 0.0), 1.0) for value in response],
        "diagnosticAmount": [luminance(out[3 * i], out[3 * i + 1], out[3 * i + 2]) for i in range(count)],
    }


def gray_image(plane):
    """A neutral RGB image whose J equals `plane` (Y = J^3 on all three channels)."""
    out = []
    for value in plane:
        y = value ** 3
        out += [y, y, y]
    return out


def provider_value(value, default, p0, p_max=1.0):
    """The anchored mapping of operator sheet 4.3 (Lightroom's 0...100 to the provider's amount)."""
    if value == default:
        return p0
    upper = max(p_max, p0)
    if value < default:
        return p0 * value / default
    return p0 + (upper - p0) * (value - default) / (100 - default)


def lcg_image(seed, width, height):
    """A deterministic pseudo-random RGB image (the Swift tests build the same one)."""
    state = seed & 0xFFFFFFFFFFFFFFFF
    out = []
    for _ in range(width * height * 3):
        state = (state * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF
        out.append(((state >> 11) & ((1 << 53) - 1)) / float(1 << 53))
    return out


def fixtures():
    line = [0.5] * (21 * 5)
    for y in range(5):
        line[y * 21 + 10] = 0.6
    impulse = sharpen(gray_image(line), 21, 5, 100, 10, 0, 0)
    centre, neighbour = 2 * 21 + 10, 2 * 21 + 9
    overshoots = []
    for amount, radius in ((40, 10), (60, 12), (150, 30)):
        step = [0.4] * 40 + [0.7] * 40
        plane = step * 3
        result = sharpen(gray_image(plane), 80, 3, amount, radius, 0, 0)
        row = result["outJ"][80:160]
        overshoots.append({"amount": amount, "radiusTenths": radius, "overshoot": max(row) - 0.7, "undershoot": 0.4 - min(row)})
    constant = sharpen(gray_image([0.37] * 64), 8, 8, 150, 30, 100, 0)
    mask_table = [{"g": g, "theta": 0.06, "masking": m, "e": eligibility(g, 0.06, m)}
                  for g in (0.0, 0.01, 0.03, 0.04, 0.05, 0.06, 0.1) for m in (0, 1, 30, 50, 100)]
    weights = {str(sigma): gaussian_weights(sigma)[0] for sigma in (0.5, 1.0, 1.2, 3.0)}
    mapping = [{"value": v, "default": d, "p0": p0, "provider": provider_value(v, d, p0)}
               for d, p0 in ((25, 0.5), (0, 0.0), (0, 0.72), (25, 0.0), (25, 1.0))
               for v in (0, 10, 25, 26, 50, 60, 75, 100)]
    ranks = [{"count": n, "rank": max(1, (95 * n + 99) // 100)} for n in (1, 2, 19, 20, 21, 100, 101, 1000, 4369408)]
    random = lcg_image(13, 40, 36)
    random_case = sharpen(random, 40, 36, 60, 12, 36, 30)
    low = sharpen([-0.01, 0.002, 0.001] * 25, 5, 5, 100, 10, 25, 0)
    return {
        "floor": FLOOR, "floorRoot": cbrt_exact(FLOOR),
        "impulse": {"centre": impulse["outJ"][centre], "neighbour": impulse["outJ"][neighbour], "response": impulse["response"][centre]},
        "overshoots": overshoots,
        "constantMaxDeviation": max(abs(value - 0.37) for value in constant["outJ"]),
        "eligibility": mask_table,
        "weights": weights,
        "sigma": [{"radiusTenths": t, "scale": s, "sigma": render_sigma(t, s), "radius": int(math.ceil(3 * render_sigma(t, s))),
                   "halo": int(math.ceil(3 * render_sigma(t, s))) + 2}
                  for t in (5, 10, 12, 30) for s in (1.0, 0.5, 2560 / 6960, 0.1)],
        "mapping": mapping,
        "ranks": ranks,
        "random": {"seed": 13, "width": 40, "height": 36, "amount": 60, "radiusTenths": 12, "detail": 36, "masking": 30,
                   "theta": random_case["theta"], "rgb": random_case["rgb"], "eligibility": random_case["eligibility"],
                   "response": random_case["response"], "edge": random_case["edge"]},
        "belowFloor": {"rgb": low["rgb"][:3], "allEqual": all(abs(low["rgb"][i] - low["rgb"][i % 3]) < 1e-18 for i in range(75))},
    }


def band_equals_whole(width=37, height=70, rows=16):
    """Whole frame against bands computed from the band's rows plus the declared halo only."""
    image = lcg_image(7, width, height)
    amount, radius_tenths, detail, masking = 150, 30, 60, 40
    whole = sharpen(image, width, height, amount, radius_tenths, detail, masking)
    halo = whole["halo"]
    worst = 0.0
    for first in range(0, height, rows):
        last = min(height, first + rows)
        top, bottom = max(0, first - halo), min(height, last + halo)
        window = image[top * width * 3:bottom * width * 3]
        # The band reads only its window; rows outside the image are mirrored at the IMAGE border,
        # so the window is extended by the image's own mirrored rows (never a mirror at a band edge).
        band = sharpen_window(window, width, top, bottom, height, first, last, amount, radius_tenths, detail, masking, whole["theta"])
        for y in range(first, last):
            for x in range(width * 3):
                worst = max(worst, abs(band[(y - first) * width * 3 + x] - whole["rgb"][y * width * 3 + x]))
    return worst


def sharpen_window(window, width, top, bottom, height, first, last, amount, radius_tenths, detail, masking, theta):
    """Rows [first, last) of the operator from the rows [top, bottom) of a `height`-row image."""
    a, d = amount / 100, detail / 100
    sigma = render_sigma(radius_tenths, 1.0)
    weights, radius = gaussian_weights(sigma)
    fine_weights, fine_radius = gaussian_weights(FINE_SIGMA)

    def row_index(y):
        y = mirror(y, height)
        if y < top or y >= bottom:
            raise ValueError("row %d is outside the band's halo [%d, %d)" % (y, top, bottom))
        return y - top

    def j_at(x, y):
        i = (row_index(y) * width + mirror(x, width)) * 3
        return cbrt_exact(luminance(window[i], window[i + 1], window[i + 2]))

    cache = {}

    def blurred(x, y, w, r, tag):
        key = (tag, mirror(x, width), mirror(y, height))
        if key in cache:
            return cache[key]
        x, y = key[1], key[2]
        total = 0.0
        for ky in range(-r, r + 1):
            row = 0.0
            for kx in range(-r, r + 1):
                row += w[abs(kx)] * j_at(x + kx, y + ky)
            total += w[abs(ky)] * row
        cache[key] = total
        return total

    out = []
    for y in range(first, last):
        for x in range(width):
            j = j_at(x, y)
            coarse = blurred(x, y, weights, radius, "g")
            fine = blurred(x, y, fine_weights, fine_radius, "f")
            dx = blurred(x + 1, y, weights, radius, "g") - blurred(x - 1, y, weights, radius, "g")
            dy = blurred(x, y + 1, weights, radius, "g") - blurred(x, y - 1, weights, radius, "g")
            g = 0.5 * math.sqrt(dx * dx + dy * dy)
            response = (1 - d) * (j - coarse) + d * (j - fine)
            delta = a * eligibility(g, theta, masking) * response
            i = (row_index(y) * width + x) * 3
            r0, g0, b0 = window[i], window[i + 1], window[i + 2]
            lum = luminance(r0, g0, b0)
            out += list(changed_pixel(r0, g0, b0, lum, j, delta))
    return out


def selfcheck():
    failures = []

    def check(name, condition, detail=""):
        print(("PASS " if condition else "FAIL ") + name + (" " + detail if detail else ""))
        if not condition:
            failures.append(name)

    values = fixtures()
    check("sheet 4.1 impulse centre 0.660094972", abs(values["impulse"]["centre"] - 0.660094972) < 5e-10, repr(values["impulse"]["centre"]))
    check("sheet 4.1 impulse neighbour 0.475796377", abs(values["impulse"]["neighbour"] - 0.475796377) < 5e-10)
    check("sheet 4.1 impulse response 0.060094972", abs(values["impulse"]["response"] - 0.060094972) < 5e-10)
    expected = {(40, 10): 0.036, (60, 12): 0.060, (150, 30): 0.195}
    for row in values["overshoots"]:
        want = expected[(row["amount"], row["radiusTenths"])]
        check("sheet 4.1 overshoot %d/%d = %.3f" % (row["amount"], row["radiusTenths"], want),
              abs(row["overshoot"] - want) < 5e-4 and abs(row["undershoot"] - row["overshoot"]) < 1e-12, repr(row["overshoot"]))
    check("constant J is unchanged", values["constantMaxDeviation"] < 1e-15, repr(values["constantMaxDeviation"]))
    table = {(row["g"], row["masking"]): row["e"] for row in values["eligibility"]}
    check("masking 0 leaves every pixel eligible", all(table[(g, 0)] == 1.0 for g in (0.0, 0.01, 0.06, 0.1)))
    check("masking 100: g >= theta is 1, g <= 2/3 theta is 0", table[(0.06, 100)] == 1.0 and table[(0.1, 100)] == 1.0
          and table[(0.04, 100)] < 1e-12 and table[(0.03, 100)] == 0.0)
    check("masking is continuous at 0 (largest change per 1 of masking <= 0.05 at theta 0.06)", abs(table[(0.0, 1)] - 1.0) <= 0.05,
          repr(table[(0.0, 1)]))
    for sigma, weights in values["weights"].items():
        check("weights sum to 1 at sigma " + sigma, abs(weights[0] + 2 * sum(weights[1:]) - 1) < 1e-15)
    check("sigma floors at 0.5 and the halo is ceil(3 sigma) + 2",
          all(row["sigma"] >= 0.5 and row["halo"] == row["radius"] + 2 for row in values["sigma"])
          and [row["halo"] for row in values["sigma"] if row["scale"] == 1.0] == [4, 5, 6, 11])
    mapping = {(row["default"], row["p0"], row["value"]): row["provider"] for row in values["mapping"]}
    check("anchored mapping: the default gives exactly the read-back value",
          mapping[(25, 0.5, 25)] == 0.5 and mapping[(0, 0.72, 0)] == 0.72 and mapping[(0, 0.0, 0)] == 0.0)
    check("anchored mapping: ends and monotone", mapping[(25, 0.5, 0)] == 0.0 and mapping[(25, 0.5, 100)] == 1.0
          and mapping[(0, 0.72, 100)] == 1.0 and all(mapping[(25, 0.5, a)] <= mapping[(25, 0.5, b)]
                                                   for a, b in zip((0, 10, 25, 26, 50, 60, 75), (10, 25, 26, 50, 60, 75, 100))))
    check("anchored mapping: color 60 at p0 0.5", abs(mapping[(25, 0.5, 60)] - (0.5 + 0.5 * 35 / 75)) < 1e-15)
    ranks = {row["count"]: row["rank"] for row in values["ranks"]}
    check("nearest rank in integers", ranks[1] == 1 and ranks[20] == 19 and ranks[21] == 20 and ranks[100] == 95 and ranks[101] == 96)
    worst = band_equals_whole()
    check("bands with the declared halo equal the whole frame", worst < 1e-13, repr(worst))
    random = values["random"]
    interior_all = sum(1 for value in random["eligibility"] if value >= 0.999)
    check("random case: some pixels are protected and some eligible at masking 30",
          0 < interior_all < len(random["eligibility"]), "%d of %d fully eligible" % (interior_all, len(random["eligibility"])))
    # ADR-086, form L. A constant image has R = 0 everywhere, so delta = 0: the gain of the floor is 1 and the
    # luminance is kept, i.e. the sub-floor pixel (-0.01, 0.002, 0.001) is unchanged on every pixel. To rounding:
    # the blur of a constant is the constant to a few ulps, and a delta of 1e-17 J moves the gain
    # (1 + delta / cbrt(F))^3 by 3e-15, so the bound is 1e-13 relative.
    check("below the floor a constant image is unchanged (form L at delta = 0)", values["belowFloor"]["allEqual"]
          and all(abs(got - want) <= 1e-13 * abs(want) for got, want in zip(values["belowFloor"]["rgb"], (-0.01, 0.002, 0.001))),
          repr(values["belowFloor"]))
    for delta in (0.05, -0.004, -0.02):
        for chroma in ((4e-7, -3e-7), (4e-4, -3e-4)):  # r - Y and b - Y; g follows from the luminance weights
            def pixel(y):
                r, b = y + chroma[0], y + chroma[1]
                g = (y - WEIGHTS[0] * r - WEIGHTS[2] * b) / WEIGHTS[1]
                return r, g, b
            below, above = pixel(FLOOR * (1 - 1e-9)), pixel(FLOOR * (1 + 1e-9))
            lo = changed_pixel(*below, luminance(*below), cbrt_exact(luminance(*below)), delta)
            hi = changed_pixel(*above, luminance(*above), cbrt_exact(luminance(*above)), delta)
            # Across Y = F the output moves only by what the two smooth sides allow for the 2e-9 F step in Y. With
            # the chroma k = c - Y held fixed (m = max |k|), Lambda'(F) = (1 + delta / cbrt(F))^2 and
            # g = max(Lambda(F), 0) / F:
            #   in band (m <= 16 F): a channel is k g + Lambda(Y) below (slope Lambda') and (Y + k) max(Lambda, 0) / Y
            #   above (slope at most Lambda' (1 + |k| / F) + |k| g / F);
            #   out of band (m > 16 F; ADR-090.1): a channel is Lambda(Y) + k + 16 (k / m) (max(Lambda(Y_c), 0) - Y_c),
            #   slope at most Lambda' + 16 (Lambda' + 1).
            # One per cent and 1e-13 for rounding.
            k = max(abs(value) for value in chroma)
            gain = max(luminance_map(FLOOR, delta), 0.0) / FLOOR
            derivative = (1 + delta / cbrt_exact(FLOOR)) ** 2
            if k <= RHO * FLOOR:
                slope = derivative * (1 + k / FLOOR) + k * gain / FLOOR
            else:
                slope = derivative + RHO * (derivative + 1)
            bound = 2e-9 * FLOOR * slope * 1.01 + 1e-13
            check("form L is continuous at Y = F (delta %+.3f, chroma %.0e)" % (delta, k), max(abs(p - q) for p, q in zip(lo, hi)) <= bound,
                  "%r against %r" % (max(abs(p - q) for p, q in zip(lo, hi)), bound))
            dark = pixel(-3e-7)
            out = changed_pixel(*dark, luminance(*dark), cbrt_exact(luminance(*dark)), delta)
            check("form L keeps the luminance exact below the floor (delta %+.3f)" % delta,
                  abs(luminance(*out) - luminance_map(luminance(*dark), delta)) < 1e-15)
            gray = changed_pixel(2e-7, 2e-7, 2e-7, luminance(2e-7, 2e-7, 2e-7), cbrt_exact(luminance(2e-7, 2e-7, 2e-7)), delta)
            check("form L keeps a neutral neutral (delta %+.3f)" % delta, max(gray) - min(gray) < 1e-18)
    # ADR-090.1 (rule A', rho = 16). Pure blue is the most chromatic in-gamut colour (m = 15.863 Y; its chroma is
    # e_b - 0.0593 (1, 1, 1)): in band, so exactly the ratio rule above F (and form L at or below it).
    for y_blue in (3e-6 * WEIGHTS[2], 1e-4, 0.3):
        for delta in (0.15, 0.05, -0.02):
            b = y_blue / WEIGHTS[2]
            j = cbrt_exact(luminance(0.0, 0.0, b))
            new_y = (j + delta) ** 3
            y = luminance(0.0, 0.0, b)
            if y > FLOOR:
                ratio, offset = max(new_y, 0.0) / y, min(new_y, 0.0)
                want = (offset, offset, b * ratio + offset)
            else:
                gain = max(luminance_map(FLOOR, delta), 0.0) / FLOOR
                want = (gain * (0.0 - y) + new_y, gain * (0.0 - y) + new_y, gain * (b - y) + new_y)
            check("A': pure blue is in band (Y %.1e, delta %+.2f)" % (y, delta), changed_pixel(0.0, 0.0, b, y, j, delta) == want)
    # A dark out-of-gamut blue (chroma 0.30) keeps the luminance (J + delta)^3 exactly and its chroma becomes
    # m + 16 (max(Lambda(Y_c), 0) - Y_c) (the design's GB-3 bound, here an equality): 0.286 for delta = +0.05 at F
    # instead of 0.282 x 225 = 63.4.
    for y_dark in (FLOOR, 2 * FLOOR, 1e-5, 1e-4, -1e-6):
        for delta in (0.15, 0.05, -0.004, -0.02):
            px = (y_dark - 0.3 * WEIGHTS[2], y_dark - 0.3 * WEIGHTS[2], y_dark + 0.3 * (1 - WEIGHTS[2]))
            y = luminance(*px)
            out = changed_pixel(*px, y, cbrt_exact(y), delta)
            out_y = luminance(*out)
            m_in = max(abs(v - y) for v in px)
            m_out = max(abs(v - out_y) for v in out)
            floored = max(y, FLOOR)
            want_m = m_in + RHO * (max(luminance_map(floored, delta), 0.0) - floored)
            check("A': out of band the luminance is exact and the chroma is m + 16 (max(Lambda(Y_c), 0) - Y_c) (Y %.1e, delta %+.3f)"
                  % (y_dark, delta), abs(out_y - (cbrt_exact(y) + delta) ** 3) <= 1e-15 * max(1.0, abs(out_y)) and abs(m_out - want_m) <= 1e-14,
                  "Y' %r, chroma %r against %r" % (out_y, m_out, want_m))
    # Continuous at m = 16 Y_c: chroma scales 1e-9 apart (relative) across the boundary move a channel by at most
    # max(G, 1) dm (the slope of either side along a fixed chroma direction), plus rounding.
    for y_pair in (4e-7, 2 * FLOOR, 1e-4, 0.02):
        for delta in (0.05, -0.05, 0.01, -0.01, 0.15):
            direction = (-WEIGHTS[2], -WEIGHTS[2], 1 - WEIGHTS[2])
            floored = max(y_pair, FLOOR)
            scale = RHO * floored / (1 - WEIGHTS[2])
            pair = []
            for factor in (1 - 5e-10, 1 + 5e-10):
                px = tuple(y_pair + d * scale * factor for d in direction)
                y = luminance(*px)
                pair.append(changed_pixel(*px, y, cbrt_exact(y), delta))
            gain = max(luminance_map(floored, delta), 0.0) / floored
            step = max(abs(p - q) for p, q in zip(*pair))
            bound = max(gain, 1.0) * 1e-9 * RHO * floored * 1.01 + 16 * math.ulp(max(abs(v) for v in pair[0]))
            check("A': continuous at m = 16 Y_c (Y %.1e, delta %+.2f)" % (y_pair, delta), step <= bound, "%r against %r" % (step, bound))
    return 1 if failures else 0


def run_case(path):
    with open(path, encoding="utf-8") as handle:
        spec = json.load(handle)
    width, height = spec["width"], spec["height"]
    rgb = spec.get("rgb") or lcg_image(spec["seed"], width, height)
    result = sharpen(rgb, width, height, spec["amount"], spec["radiusTenths"], spec["detail"], spec["masking"],
                     spec.get("scale", 1.0), spec.get("theta"))
    keys = spec.get("fields") or ["sigma", "radius", "halo", "theta", "rgb", "eligibility", "response", "edge", "outJ",
                                  "diagnosticMask", "diagnosticResponse", "diagnosticAmount"]
    return {key: result[key] for key in keys}


def main(arguments):
    if len(arguments) == 2 and arguments[1] == "selfcheck":
        return selfcheck()
    if len(arguments) == 2 and arguments[1] == "fixtures":
        json.dump(fixtures(), sys.stdout)
        return 0
    if len(arguments) == 3 and arguments[1] == "case":
        json.dump(run_case(arguments[2]), sys.stdout)
        return 0
    if len(arguments) == 3 and arguments[1] == "mapping":
        with open(arguments[2], encoding="utf-8") as handle:
            cases = json.load(handle)["cases"]
        json.dump({"values": [provider_value(c["value"], c["default"], c["p0"], c.get("pMax", 1.0)) for c in cases]}, sys.stdout)
        return 0
    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
