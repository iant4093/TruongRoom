#!/usr/bin/env python3
"""The independent oracle of S16 (crop, straighten, quarter turns, flip; OP-CROP-GEOM-1 v1).

Standard library only. It is written from the S16 brief (sections 1-3), not from the Swift code:
it shares only the specification. The Swift unit tests compare the app's CPU reference with the
fixtures this file generates (Tests/Fixtures/geometry/make_geometry_fixtures.py), and the real-use
hook (s16_realuse.py) checks decoded exports against it.

Frames (continuous pixels, upper-left origin, y down, pixel (m, n) centered at (m + 0.5, n + 0.5)):
  S  the oriented, uncropped source, W x H
  T  S rotated by the straighten angle about c = (W/2, H/2), still W x H; the crop is axis-aligned in T
  K  the crop rectangle, W_c x H_c
  O  K after the quarter turns (clockwise) and then the optional horizontal flip

Inverse map of an output pixel center q (brief section 2):
  1. q_K = D^-1(q)
  2. p_T = (left W + q_K.x (right - left) W / W_c, top H + q_K.y (bottom - top) H / H_c)
  3. p_S = c + R(theta) (p_T - c),  R = [[cos, -sin], [sin, cos]]   (positive theta: content turns counterclockwise)
  4./5. perspective and lens hooks: identity in S16. S16b (perspective mode, below): the perspective's
     Rotate adds to theta in step 3, and step 4 is p_u = c + H^-1 (p_S - c) with the candidate
     homography H = A K R_x(alpha) R_y(beta) K^-1 of the S16 brief section 7, built here as the literal
     matrix product and inverted numerically (Gauss-Jordan); w <= 1e-6 (behind the camera) is fill
  6. Catmull-Rom (B = 0, C = 0.5), 4 x 4 taps, taps outside clamp to the edge texel
  7. coverage a = clamp(0.5 + d, 0, 1), d = signed distance to the nearest source edge in OUTPUT pixels
     (the distance in source pixels divided by the map's local scale across that edge); a = 1 everywhere
     when the four corner pixel centers are at least half an output pixel inside (within 1e-7);
     final compose over linear white.

Commands:
  s16_oracle.py selftest                      the brief's printed numbers (exit 0 = all reproduced)
  s16_oracle.py compare --identity A.tif --output B.tif --crop '{...params...}' [--samples N]
                                              a decoded export against the identity export of the same photo
  s16_oracle.py dihedral --identity A.tif --output B.tif --crop '{"quarterTurns":1,"flipH":false}'
                                              a turned or flipped export against the identity export, code value
                                              for code value (every pixel for a flip, 200,000 pixels for a turn)
  s16_oracle.py size FILE                     "<width> <height> <orientation tag or 1>" of a TIFF or JPEG
  s16_oracle.py compare ... --perspective '{...params...}'
                                              S16b: the same comparison with a perspective operation
  s16_oracle.py perspective-selftest          S16b: the E-PERSP analytic fixtures (round trip <= 0.05 px,
                                              monotone keystone at +-100, the closed-form ray check)
Exit status: 0 PASS, 1 FAIL, 2 usage error.
"""

import argparse
import json
import math
import struct
import sys

sys.dont_write_bytecode = True
UNITS = 1_000_000
OPAQUE_TOLERANCE = 1e-7


# --- values ----------------------------------------------------------------------------------

def default_crop():
    # ADR-067: Constrain ("Constrain to Image" / Transform "Constrain Crop", one per-photo flag)
    # defaults to off, as in Lightroom.
    return {"angle": 0, "aspect": "original", "bottom": 1, "constrain": False, "flipH": False, "left": 0, "quarterTurns": 0,
            "right": 1, "top": 0}


def is_render_identity(crop):
    return crop["left"] == 0 and crop["top"] == 0 and crop["right"] == 1 and crop["bottom"] == 1 and crop["angle"] == 0 \
        and crop["quarterTurns"] == 0 and not crop["flipH"]


def round_half_away(value):
    return int(math.floor(abs(value) + 0.5)) * (1 if value >= 0 else -1)


def crop_size(crop, width, height):
    """W_c x H_c: each side rounded half away from zero, at least 1; with a locked aspect w:h whose
    round(W_c h / w) is within one pixel of the rectangle's own height, H_c is that value."""
    continuous_w = (crop["right"] - crop["left"]) * width
    continuous_h = (crop["bottom"] - crop["top"]) * height
    w_c = max(1, round_half_away(continuous_w))
    h_c = max(1, round_half_away(continuous_h))
    aspect = crop["aspect"]
    terms = (width, height) if aspect == "original" else ((aspect["w"], aspect["h"]) if isinstance(aspect, dict) else None)
    if terms:
        locked = round_half_away(w_c * terms[1] / terms[0])
        if abs(locked - continuous_h) < 1 and locked >= 1:
            h_c = locked
    return w_c, h_c


def output_size(crop, width, height):
    w_c, h_c = crop_size(crop, width, height)
    return (h_c, w_c) if crop["quarterTurns"] % 2 else (w_c, h_c)


# --- the dihedral element, from grid operations ----------------------------------------------

def rotate_cw(grid):
    """A row-major grid turned one quarter clockwise."""
    return [list(row) for row in zip(*grid[::-1])]


def flip_h(grid):
    return [row[::-1] for row in grid]


def apply_dihedral(grid, quarter_turns, flip):
    for _ in range(quarter_turns % 4):
        grid = rotate_cw(grid)
    return flip_h(grid) if flip else grid


def apply_exif(grid, orientation):
    """The displayed grid of a stored grid, from the EXIF definitions of orientations 1-8
    (where row 0 and column 0 of the stored image are shown)."""
    transposed = [list(row) for row in zip(*grid)]
    return {
        1: grid,                               # row 0 top, column 0 left
        2: flip_h(grid),                       # top, right
        3: flip_h(grid)[::-1],                 # bottom, right
        4: grid[::-1],                         # bottom, left
        5: transposed,                         # left, top
        6: rotate_cw(grid),                    # right, top
        7: flip_h(transposed)[::-1],           # right, bottom
        8: transposed[::-1],                   # left, bottom
    }[orientation]


def inverse_dihedral_point(crop, x, y, w_o, h_o):
    """Step 1 on continuous coordinates: the K point shown at the O point (x, y).
    One clockwise turn takes K (w_k x h_k) to O (h_k x w_k) with x = h_k - j, y = i."""
    if crop["flipH"]:
        x = w_o - x
    w, h = w_o, h_o
    for _ in range(crop["quarterTurns"] % 4):
        x, y = y, w - x
        w, h = h, w
    return x, y


def source_point(crop, width, height, qx, qy, perspective=None):
    """Steps 1-3 (and the identity hooks): the source position of the output point (qx, qy).
    S16b: with `perspective` (its params), Rotate joins theta and step 4 applies the homography;
    a point behind the camera or beyond the far limit returns None."""
    if perspective is not None and not is_perspective_identity(perspective):
        homogeneous = perspective_homogeneous(crop, width, height, qx, qy, perspective)
        x, y, w = homogeneous
        if w <= BEHIND_W:
            return None
        px, py = x / w, y / w
        if not (math.isfinite(px) and math.isfinite(py)) or abs(px) > FAR_LIMIT or abs(py) > FAR_LIMIT:
            return None
        return px, py
    return rotated_point(crop, width, height, qx, qy, 0.0)


def rotated_point(crop, width, height, qx, qy, extra_degrees):
    """Steps 1-3 with theta = the crop angle + extra_degrees (S16b's Rotate)."""
    w_c, h_c = crop_size(crop, width, height)
    w_o, h_o = output_size(crop, width, height)
    kx, ky = inverse_dihedral_point(crop, qx, qy, w_o, h_o)
    tx = crop["left"] * width + kx * (crop["right"] - crop["left"]) * width / w_c
    ty = crop["top"] * height + ky * (crop["bottom"] - crop["top"]) * height / h_c
    theta = math.radians(crop["angle"]) if extra_degrees == 0 else math.radians(crop["angle"] + extra_degrees)
    cx, cy = width / 2, height / 2
    dx, dy = tx - cx, ty - cy
    return cx + math.cos(theta) * dx - math.sin(theta) * dy, cy + math.sin(theta) * dx + math.cos(theta) * dy


# --- S16b: the perspective mode (candidate OP-PERSPECTIVE-1, S16 brief section 7) -------------
# Written from the brief and the S16b recipe encoding (params {aspect, horizontal, rotate, scale,
# vertical, x, y}: Lightroom's slider units, rotate in degrees), not from the Swift code. The
# constants are the card's; the signs are the build's stated assumptions (Vertical < 0 widens the
# top; Horizontal > 0 enlarges the right side), unverified against Lightroom.
PERSPECTIVE_DEFAULT = {"aspect": 0, "horizontal": 0, "rotate": 0, "scale": 100, "vertical": 0, "x": 0, "y": 0}
# ADR-099.3: `perspective` version 2 (OP-PERSPECTIVE-2) takes Lightroom Classic's measured response
# (E-LRP batch 1, source A; analysis/results/per_variant.jsonl, rows A-203...A-210, each app's map fitted
# from its own baseline): Rotate +5.0 turns the content by -5.00 deg in the crop angle's sense (clockwise);
# X +10 moves the content right by 564.83 px of 6,960, Y +10 moves it up by 376.30 px of 4,640. Aspect -50 scales
# x by 1.048935 and y by 0.953909, +50 x by 0.953585 and y by 1.049302 (the own-baseline estimates refined by the
# direct Lightroom-to-TruongRoom correspondence of A-205/A-206 after the ADR-099.2a re-run: affine residual 0.12 px).
# A perspective dict may carry "version" (1 or 2; absent = 1). The constants below are derived here from those numbers.
PERSPECTIVE_VERSIONS = (1, 2)
V2_ASPECT_MINUS50 = (1.048935, 0.953909)
V2_ASPECT_PLUS50 = (0.953585, 1.049302)


def v2_aspect_scales(aspect):
    """ln(scale) per axis is linear + quadratic in Aspect through the two measured points (+-50)."""
    out = []
    for axis in (0, 1):
        lo, hi = math.log(V2_ASPECT_MINUS50[axis]), math.log(V2_ASPECT_PLUS50[axis])
        out.append(math.exp((hi - lo) / 100 * aspect + (hi + lo) / 5000 * aspect * aspect))
    return out
V2_OFFSET_PER_UNIT = (564.83 / 6960 / 10 + 376.30 / 4640 / 10) / 2
MAX_TILT_DEGREES = 25.0
VERTICAL_SIGN = -1.0
HORIZONTAL_SIGN = 1.0
BEHIND_W = 1e-6
FAR_LIMIT = 1e7


def perspective_version(perspective):
    """The operation version a perspective dict carries (1 when it does not say)."""
    version = (perspective or {}).get("version", 1)
    if version not in PERSPECTIVE_VERSIONS:
        raise ValueError(f"perspective version {version!r} is not modelled")
    return version


def rotate_degrees(perspective):
    """The Rotate's angle in step 3 in the crop angle's sense: the slider value (v1) or its negation (v2)."""
    rotate = float((perspective or {}).get("rotate", 0))
    return rotate if perspective_version(perspective) == 1 else -rotate


def is_perspective_identity(perspective):
    return all(perspective.get(key, value) == value for key, value in PERSPECTIVE_DEFAULT.items())


def has_homography(perspective):
    return any(perspective.get(key, value) != value for key, value in PERSPECTIVE_DEFAULT.items() if key != "rotate")


def hypot(x, y):
    """sqrt(x² + y²) from IEEE multiplication, addition and square root: the same bits on every interpreter.
    (math.hypot is the C library's before Python 3.10 and a corrected algorithm since; the two differ in the last
    bit, which the exact fixture comparison of the self-checks saw. The arguments here are pixel-scale lengths.)"""
    return math.sqrt(x * x + y * y)


def mat_mul(a, b):
    # Written out, left to right: the built-in sum() of floats is compensated since Python 3.12 and plain before,
    # so `sum(...)` here gave last-bit differences between interpreters (the fixtures were made with one, the
    # project's scripts run /usr/bin/python3). These three additions are the same IEEE operations everywhere.
    return [[a[i][0] * b[0][j] + a[i][1] * b[1][j] + a[i][2] * b[2][j] for j in range(3)] for i in range(3)]


def mat_vec(a, v):
    return [a[i][0] * v[0] + a[i][1] * v[1] + a[i][2] * v[2] for i in range(3)]


def mat_inv(a):
    """Gauss-Jordan with partial pivoting (a 3 x 3 matrix)."""
    m = [list(row) + [1.0 if i == j else 0.0 for j in range(3)] for i, row in enumerate(a)]
    for column in range(3):
        pivot = max(range(column, 3), key=lambda r: abs(m[r][column]))
        if abs(m[pivot][column]) < 1e-300:
            raise ValueError("singular matrix")
        m[column], m[pivot] = m[pivot], m[column]
        scale = m[column][column]
        m[column] = [value / scale for value in m[column]]
        for row in range(3):
            if row != column:
                factor = m[row][column]
                m[row] = [value - factor * pivot_value for value, pivot_value in zip(m[row], m[column])]
    return [row[3:] for row in m]


def focal_pixels(width, height):
    """The card's no-focal rule: f = the half-diagonal (this build uses it for every photo)."""
    return hypot(width, height) / 2


def homography(perspective, width, height):
    """H = A K R_x(alpha) R_y(beta) K^-1 on coordinates relative to the center, or None without one."""
    if not has_homography(perspective):
        return None
    p = dict(PERSPECTIVE_DEFAULT, **perspective)
    f = focal_pixels(width, height)
    alpha = math.radians(VERTICAL_SIGN * p["vertical"] / 100 * MAX_TILT_DEGREES)
    beta = math.radians(HORIZONTAL_SIGN * p["horizontal"] / 100 * MAX_TILT_DEGREES)
    rx = [[1, 0, 0], [0, math.cos(alpha), -math.sin(alpha)], [0, math.sin(alpha), math.cos(alpha)]]
    ry = [[math.cos(beta), 0, math.sin(beta)], [0, 1, 0], [-math.sin(beta), 0, math.cos(beta)]]
    k = [[f, 0, 0], [0, f, 0], [0, 0, 1]]
    k_inv = [[1 / f, 0, 0], [0, 1 / f, 0], [0, 0, 1]]
    s = p["scale"] / 100
    if perspective_version(p) == 1:
        stretch = 2 ** (p["aspect"] / 200)
        translate = [[1, 0, p["x"] * width / 200], [0, 1, p["y"] * height / 200], [0, 0, 1]]
        a = mat_mul(translate, [[s * stretch, 0, 0], [0, s / stretch, 0], [0, 0, 1]])
    else:
        stretch_x, stretch_y = v2_aspect_scales(p["aspect"])
        translate = [[1, 0, p["x"] * V2_OFFSET_PER_UNIT * width], [0, 1, -p["y"] * V2_OFFSET_PER_UNIT * height], [0, 0, 1]]
        a = mat_mul(translate, [[s * stretch_x, 0, 0], [0, s * stretch_y, 0], [0, 0, 1]])
    return mat_mul(mat_mul(mat_mul(mat_mul(a, k), rx), ry), k_inv)


def perspective_homogeneous(crop, width, height, qx, qy, perspective):
    """(X, Y, w) of step 4 for the output point: p_u = (X / w, Y / w) in absolute source pixels."""
    sx, sy = rotated_point(crop, width, height, qx, qy, rotate_degrees(perspective))
    h = homography(perspective, width, height)
    cx, cy = width / 2, height / 2
    if h is None:
        return sx, sy, 1.0
    x, y, w = mat_vec(mat_inv(h), [sx - cx, sy - cy, 1.0])
    return x + cx * w, y + cy * w, w


def corrected_point(perspective, width, height, px, py):
    """The forward homography (source -> S'): None where the ray leaves the corrected camera's front."""
    h = homography(perspective, width, height)
    cx, cy = width / 2, height / 2
    if h is None:
        return px, py
    x, y, w = mat_vec(h, [px - cx, py - cy, 1.0])
    if w <= 0:
        return None
    return cx + x / w, cy + y / w


def projective_coverage_distance(crop, width, height, qx, qy, perspective):
    """Signed distance (output pixels) to the preimage of the nearest source edge. Each edge function
    (X, W w - X, Y, H w - Y) is affine in the output point; its gradient is taken by finite
    differences of one output pixel (exact for an affine function up to rounding)."""
    def functions(x, y):
        X, Y, w = perspective_homogeneous(crop, width, height, x, y, perspective)
        return [X, width * w - X, Y, height * w - Y], w
    values, w = functions(qx, qy)
    if w <= BEHIND_W:
        return -math.inf
    ax, _ = functions(qx + 1, qy)
    ay, _ = functions(qx, qy + 1)
    return min(value / max(hypot(gx - value, gy - value), 1e-300) for value, gx, gy in zip(values, ax, ay))


def edge_scales(crop, width, height):
    """Source pixels per output pixel across the vertical and the horizontal source edges: the
    lengths of the gradients of the source x and y with respect to the output point."""
    x0, y0 = source_point(crop, width, height, 0, 0)
    x1, y1 = source_point(crop, width, height, 1, 0)
    x2, y2 = source_point(crop, width, height, 0, 1)
    return hypot(x1 - x0, x2 - x0), hypot(y1 - y0, y2 - y0)


def coverage_distance(crop, width, height, qx, qy, perspective=None):
    if perspective is not None and has_homography(perspective):
        return projective_coverage_distance(crop, width, height, qx, qy, perspective)
    if perspective is not None and not is_perspective_identity(perspective):
        # Rotate alone: the affine rule with theta = angle + rotate.
        sx, sy = rotated_point(crop, width, height, qx, qy, rotate_degrees(perspective))
        x0, y0 = rotated_point(crop, width, height, 0, 0, rotate_degrees(perspective))
        x1, y1 = rotated_point(crop, width, height, 1, 0, rotate_degrees(perspective))
        x2, y2 = rotated_point(crop, width, height, 0, 1, rotate_degrees(perspective))
        scale_x, scale_y = hypot(x1 - x0, x2 - x0), hypot(y1 - y0, y2 - y0)
        return min(min(sx, width - sx) / scale_x, min(sy, height - sy) / scale_y)
    sx, sy = source_point(crop, width, height, qx, qy)
    scale_x, scale_y = edge_scales(crop, width, height)
    return min(min(sx, width - sx) / scale_x, min(sy, height - sy) / scale_y)


def is_opaque(crop, width, height, perspective=None):
    w_o, h_o = output_size(crop, width, height)
    corners = [(0.5, 0.5), (w_o - 0.5, 0.5), (0.5, h_o - 0.5), (w_o - 0.5, h_o - 0.5)]
    return min(coverage_distance(crop, width, height, x, y, perspective) for x, y in corners) >= 0.5 - OPAQUE_TOLERANCE


def coverage(crop, width, height, x, y, opaque=None, perspective=None):
    """The coverage of output pixel (x, y)."""
    if opaque is None:
        opaque = is_opaque(crop, width, height, perspective)
    if opaque:
        return 1.0
    return min(max(0.5 + coverage_distance(crop, width, height, x + 0.5, y + 0.5, perspective), 0.0), 1.0)


# --- Catmull-Rom ------------------------------------------------------------------------------

def catmull_rom(x):
    a = abs(x)
    if a < 1:
        return 1.5 * a ** 3 - 2.5 * a ** 2 + 1
    if a < 2:
        return -0.5 * a ** 3 + 2.5 * a ** 2 - 4 * a + 2
    return 0.0


def sample(texel, width, height, px, py):
    """One Catmull-Rom sample at the continuous point (px, py). `texel(i, j)` returns a tuple of
    channel values of pixel (i, j); indices are clamped to the image (the edge rule)."""
    u, v = px - 0.5, py - 0.5
    base_x, base_y = math.floor(u), math.floor(v)
    total = None
    for j in range(-1, 3):
        wy = catmull_rom(v - (base_y + j))
        row = None
        for i in range(-1, 3):
            wx = catmull_rom(u - (base_x + i))
            value = texel(min(max(base_x + i, 0), width - 1), min(max(base_y + j, 0), height - 1))
            row = [wx * c for c in value] if row is None else [r + wx * c for r, c in zip(row, value)]
        total = [wy * r for r in row] if total is None else [t + wy * r for t, r in zip(total, row)]
    return total


def resample(pixels, width, height, channels, crop, perspective=None):
    """The geometry node on a row-major interleaved raster holding the whole source:
    returns (output width, output height, color list, alpha list). S16b: with `perspective`, a pixel
    behind the camera (or beyond the far limit) is fill: color 0 and coverage 0."""
    w_o, h_o = output_size(crop, width, height)

    def texel(i, j):
        start = (j * width + i) * channels
        return pixels[start:start + channels]

    opaque = is_opaque(crop, width, height, perspective)
    color, alpha = [], []
    for y in range(h_o):
        for x in range(w_o):
            point = source_point(crop, width, height, x + 0.5, y + 0.5, perspective)
            if point is None:
                color.extend([0.0] * channels)
                alpha.append(0.0)
                continue
            color.extend(sample(texel, width, height, point[0], point[1]))
            alpha.append(coverage(crop, width, height, x, y, opaque, perspective))
    return w_o, h_o, color, alpha


def compose(color, alpha, channels, fill=(1.0, 1.0, 1.0)):
    out = list(color)
    for pixel, a in enumerate(alpha):
        for channel in range(min(3, channels)):
            out[pixel * channels + channel] = a * out[pixel * channels + channel] + (1 - a) * fill[channel]
    return out


# --- constrain and straighten ---------------------------------------------------------------

def largest_centered(aspect, width, height, angle_degrees):
    """Rotation only, centered: half height k = min((W/2)/(a|cos| + |sin|), (H/2)/(a|sin| + |cos|))."""
    theta = math.radians(angle_degrees)
    cosine, sine = abs(math.cos(theta)), abs(math.sin(theta))
    k = min((width / 2) / (aspect * cosine + sine), (height / 2) / (aspect * sine + cosine))
    return 2 * aspect * k, 2 * k


def straighten_angle(x0, y0, x1, y1):
    """phi = atan2(dy, dx) folded into (-90, 90]; theta = phi when |phi| <= 45, else phi -+ 90; clamped."""
    phi = math.degrees(math.atan2(y1 - y0, x1 - x0))
    if phi > 90:
        phi -= 180
    if phi <= -90:
        phi += 180
    theta = phi if abs(phi) <= 45 else (phi - 90 if phi > 0 else phi + 90)
    return max(-45.0, min(45.0, theta))


# --- 16-bit TIFF (uncompressed RGB strips), random access -------------------------------------

class Tiff16:
    """An uncompressed 16-bit RGB TIFF as the S06 encoder writes it. Only the strips touched are read."""

    def __init__(self, path):
        self.handle = open(path, "rb")
        header = self.handle.read(8)
        self.order = {b"II": "<", b"MM": ">"}.get(header[:2])
        if self.order is None or struct.unpack(self.order + "H", header[2:4])[0] != 42:
            raise ValueError("not a classic TIFF")
        self.handle.seek(struct.unpack(self.order + "I", header[4:8])[0])
        count = struct.unpack(self.order + "H", self.handle.read(2))[0]
        tags = {}
        for _ in range(count):
            tag, kind, n, raw = struct.unpack(self.order + "HHI4s", self.handle.read(12))
            tags[tag] = (kind, n, raw)
        self.width = self._values(tags[256])[0]
        self.height = self._values(tags[257])[0]
        bits = self._values(tags[258])
        compression = self._values(tags.get(259, (3, 1, struct.pack(self.order + "HH", 1, 0))))[0]
        samples = self._values(tags[277])[0]
        if list(bits)[:3] != [16, 16, 16] or compression != 1 or samples != 3:
            raise ValueError("not an uncompressed 16-bit RGB TIFF")
        self.rows_per_strip = self._values(tags.get(278, (4, 1, struct.pack(self.order + "I", self.height))))[0]
        self.offsets = self._values(tags[273])
        self.orientation = self._values(tags[274])[0] if 274 in tags else 1

    def _values(self, entry):
        kind, n, raw = entry
        size = {1: 1, 3: 2, 4: 4}[kind]
        code = {1: "B", 3: "H", 4: "I"}[kind]
        if size * n <= 4:
            data = raw[:size * n]
        else:
            position = self.handle.tell()
            self.handle.seek(struct.unpack(self.order + "I", raw)[0])
            data = self.handle.read(size * n)
            self.handle.seek(position)
        return struct.unpack(self.order + code * n, data)

    def texel(self, i, j):
        strip, row = divmod(j, self.rows_per_strip)
        self.handle.seek(self.offsets[strip] + (row * self.width + i) * 6)
        return struct.unpack(self.order + "HHH", self.handle.read(6))

    def close(self):
        self.handle.close()


    def row(self, j):
        """Row j as bytes (width x 6)."""
        strip, row = divmod(j, self.rows_per_strip)
        self.handle.seek(self.offsets[strip] + row * self.width * 6)
        return self.handle.read(self.width * 6)


def image_size(path):
    """(width, height, orientation) of a TIFF (IFD0) or a JPEG (SOF marker; orientation 1 unless an
    Exif orientation tag says otherwise), by structure alone."""
    with open(path, "rb") as handle:
        head = handle.read(4)
    if head[:2] in (b"II", b"MM"):
        with open(path, "rb") as handle:
            order = "<" if head[:2] == b"II" else ">"
            handle.seek(4)
            handle.seek(struct.unpack(order + "I", handle.read(4))[0])
            count = struct.unpack(order + "H", handle.read(2))[0]
            values = {}
            for _ in range(count):
                tag, kind, n, raw = struct.unpack(order + "HHI4s", handle.read(12))
                if tag in (256, 257, 274):
                    values[tag] = struct.unpack(order + ("H" if kind == 3 else "I"), raw[:2 if kind == 3 else 4])[0]
            return values[256], values[257], values.get(274, 1)
    with open(path, "rb") as handle:
        data = handle.read()
    if data[:2] != b"\xff\xd8":
        raise ValueError("neither a TIFF nor a JPEG")
    position, orientation = 2, 1
    while position + 4 <= len(data):
        if data[position] != 0xFF:
            raise ValueError("JPEG marker expected")
        marker = data[position + 1]
        length = struct.unpack(">H", data[position + 2:position + 4])[0]
        if marker == 0xE1 and data[position + 4:position + 10] == b"Exif\x00\x00":
            tiff = data[position + 10:position + 2 + length]
            order = "<" if tiff[:2] == b"II" else ">"
            ifd = struct.unpack(order + "I", tiff[4:8])[0]
            for index in range(struct.unpack(order + "H", tiff[ifd:ifd + 2])[0]):
                entry = tiff[ifd + 2 + index * 12:ifd + 14 + index * 12]
                if struct.unpack(order + "H", entry[:2])[0] == 274:
                    orientation = struct.unpack(order + "H", entry[8:10])[0]
        if marker in (0xC0, 0xC1, 0xC2):
            height, width = struct.unpack(">HH", data[position + 5:position + 9])
            return width, height, orientation
        position += 2 + length
    raise ValueError("no SOF marker")


def dihedral_compare(identity_path, output_path, quarter_turns, flip, samples=200_000):
    """RU-5 / RU-9 / O-1 on decoded bytes: a turn or flip moves texels and changes none. Flips with no turn
    are compared on every pixel (row by row); elements with a turn on a deterministic set of pixels."""
    identity, output = Tiff16(identity_path), Tiff16(output_path)
    try:
        crop = dict(default_crop(), quarterTurns=quarter_turns % 4, flipH=bool(flip))
        expected = output_size(crop, identity.width, identity.height)
        report = {"sourceSize": [identity.width, identity.height], "outputSize": [output.width, output.height],
                  "expectedSize": list(expected), "orientationTag": output.orientation}
        if [output.width, output.height] != list(expected) or output.orientation != 1:
            report["result"] = "FAIL"
            return report
        different = 0
        if quarter_turns % 2 == 0:
            # 0 turns: flipH mirrors each row; 2 turns: rows reversed and mirrored, then flipH mirrors back.
            mirror = (quarter_turns % 4 == 2) != bool(flip)
            for y in range(output.height):
                source = identity.row(identity.height - 1 - y if quarter_turns % 4 == 2 else y)
                if mirror:
                    reversed_row = bytearray(len(source))
                    for channel in range(6):
                        reversed_row[channel::6] = source[channel::6][::-1]
                    source = bytes(reversed_row)
                different += source != output.row(y)
            report.update({"compared": "every pixel", "rowsDifferent": different})
        else:
            state = 0x5EED16
            for _ in range(samples):
                state = (state * 6364136223846793005 + 1442695040888963407) % (1 << 64)
                x = (state >> 33) % output.width
                state = (state * 6364136223846793005 + 1442695040888963407) % (1 << 64)
                y = (state >> 33) % output.height
                sx, sy = source_point(crop, identity.width, identity.height, x + 0.5, y + 0.5)
                different += identity.texel(int(sx - 0.5), int(sy - 0.5)) != output.texel(x, y)
            report.update({"compared": f"{samples} pixels", "pixelsDifferent": different})
        report["result"] = "PASS" if different == 0 else "FAIL"
        return report
    finally:
        identity.close()
        output.close()


def srgb_decode(e):
    return e / 12.92 if e <= 0.04045 else ((e + 0.055) / 1.055) ** 2.4


def srgb_encode(v):
    v = min(max(v, 0.0), 1.0)
    return 12.92 * v if v <= 0.0031308 else 1.055 * v ** (1 / 2.4) - 0.055


def compare_exports(identity_path, output_path, crop, samples=4000, tolerance=2, perspective=None):
    """RU-1/RU-3/RU-5/RU-8/RU-9: the cropped export against the identity export of the same photo.
    The oracle linearizes the identity export, resamples it with the recipe's numbers, composes over
    white, encodes and compares code values at a grid of sample pixels plus the four corners.
    Excluded (and counted): samples whose 4 x 4 neighborhood holds a clipped code (0 or 65535: the
    export clamps after the resample, so the true values are unknown), and for the 2-code bound,
    samples with coverage strictly between 0 and 1 (the antialiased edge)."""
    identity, output = Tiff16(identity_path), Tiff16(output_path)
    try:
        width, height = identity.width, identity.height
        expected_size = output_size(crop, width, height)
        report = {"sourceSize": [width, height], "outputSize": [output.width, output.height], "expectedSize": list(expected_size),
                  "orientationTag": output.orientation, "opaque": is_opaque(crop, width, height, perspective)}
        if perspective is not None:
            report["perspective"] = dict(PERSPECTIVE_DEFAULT, **perspective)
        report["sizeMatches"] = [output.width, output.height] == list(expected_size) and output.orientation == 1
        if not report["sizeMatches"]:
            report["result"] = "FAIL"
            return report
        cache = {}

        def linear(i, j):
            key = (i, j)
            if key not in cache:
                cache[key] = identity.texel(i, j)
            return [srgb_decode(c / 65535) for c in cache[key]]

        w_o, h_o = expected_size
        step = max(1, int(math.sqrt(w_o * h_o / max(1, samples))))
        points = [(x, y) for y in range(step // 2, h_o, step) for x in range(step // 2, w_o, step)]
        points += [(0, 0), (w_o - 1, 0), (0, h_o - 1), (w_o - 1, h_o - 1)]
        opaque = report["opaque"]
        worst, over, compared, clipped, edge, fill_checked, fill_wrong, partial = 0, 0, 0, 0, 0, 0, 0, 0
        for x, y in points:
            point = source_point(crop, width, height, x + 0.5, y + 0.5, perspective)
            a = 0.0 if point is None else coverage(crop, width, height, x, y, opaque, perspective)
            actual = output.texel(x, y)
            if a == 0.0:
                fill_checked += 1
                fill_wrong += actual != (65535, 65535, 65535)
                continue
            sx, sy = point
            base_x, base_y = math.floor(sx - 0.5), math.floor(sy - 0.5)
            neighborhood = [identity.texel(min(max(base_x + i, 0), width - 1), min(max(base_y + j, 0), height - 1))
                            for j in range(-1, 3) for i in range(-1, 3)]
            if any(c in (0, 65535) for texel in neighborhood for c in texel):
                clipped += 1
                continue
            value = sample(linear, width, height, sx, sy)
            expected = [round(srgb_encode(a * v + (1 - a) * 1.0) * 65535) for v in value]
            difference = max(abs(e - c) for e, c in zip(expected, actual))
            if a < 1.0:
                edge += 1
                partial += difference > 64  # the ramp itself: a coarse bound, reported only
                continue
            compared += 1
            worst = max(worst, difference)
            over += difference > tolerance
        report.update({"samples": len(points), "compared": compared, "worstCodeDifference": worst, "overTolerance": over,
                       "toleranceCodes": tolerance, "excludedClipped": clipped, "edgeSamples": edge, "edgeOver64": partial,
                       "fillSamples": fill_checked, "fillNotWhite": fill_wrong})
        report["result"] = "PASS" if compared > 0 and over == 0 and fill_wrong == 0 else "FAIL"
        return report
    finally:
        identity.close()
        output.close()


# --- selftest: the brief's printed numbers ---------------------------------------------------

def selftest():
    failures = []

    def near(label, value, expected, tolerance):
        if abs(value - expected) > tolerance:
            failures.append(f"{label}: {value!r} vs {expected!r}")

    # F-ROT: +10 degrees, uncropped 1000 x 500; output pixel (999, 249) samples (992.00, 336.24).
    crop = dict(default_crop(), angle=10, constrain=False)
    sx, sy = source_point(crop, 1000, 500, 999.5, 249.5)
    near("F-ROT x", sx, 992.00, 0.01)
    near("F-ROT y", sy, 336.24, 0.01)
    # Straighten fixtures.
    near("straighten 1", straighten_angle(0, 0, 1000, 30), 1.71836, 1e-5)
    near("straighten 2", straighten_angle(0, 0, 20, 1000), -1.14576, 1e-5)
    # Inscribed rectangles on the R7 frame.
    w, h = largest_centered(1.5, 6960, 4640, 1.72)
    near("inscribed 1.72 w", w, 6663.015, 5e-4)
    near("inscribed 1.72 h", h, 4442.010, 5e-4)
    near("inscribed 1.72 area", w * h / (6960 * 4640), 0.91648, 5e-6)
    near("inscribed 1.72 left", (6960 - w) / 2 / 6960, 0.021335, 5e-7)
    w, h = largest_centered(1.5, 6960, 4640, 10)
    near("inscribed 10 area", w * h / (6960 * 4640), 0.64486, 5e-6)
    w, h = largest_centered(1.5, 6960, 4640, 45)
    near("inscribed 45 area", w * h / (6960 * 4640), 0.32000, 5e-6)
    w, h = largest_centered(1.0, 6960, 4640, 45)
    near("inscribed 45 square", w, 3280.975, 5e-4)
    near("inscribed 45 square left", (6960 - w) / 2 / 6960, 0.264298, 5e-7)
    near("inscribed 45 square top", (4640 - h) / 2 / 4640, 0.146447, 5e-7)
    # Export dimensions: 4 x 5 on the R7 frame, full height.
    four_five = dict(default_crop(), aspect={"h": 5, "w": 4}, left=0.233333, right=0.766667)
    if crop_size(four_five, 6960, 4640) != (3712, 4640):
        failures.append(f"4x5 size {crop_size(four_five, 6960, 4640)}")
    # Catmull-Rom: weights at 0.5, partition of unity, step undershoot 7.4 % at x = 4/3.
    weights = [catmull_rom(1.5), catmull_rom(0.5), catmull_rom(-0.5), catmull_rom(-1.5)]
    for value, expected in zip(weights, (-0.0625, 0.5625, 0.5625, -0.0625)):
        near("weights at 0.5", value, expected, 1e-15)
    for index in range(1001):
        f = index / 1000
        # The brief prints 2.3e-15 (rounded); the largest deviation over these fractions is 2.33e-15.
        near("partition of unity", sum(catmull_rom(f - k) for k in (-1, 0, 1, 2)), 1.0, 2.5e-15)
    # The response to a unit step between texels 0 and 1, at distance t beyond the last 0 texel.
    def step_response(t):
        return sum(catmull_rom(t - k) for k in range(1, 4))
    undershoot = min(step_response(-1 + index / 3000) for index in range(3001))
    near("step undershoot", -undershoot, 0.074, 5e-4)
    # The eight dihedral elements on a 5 x 3 grid against the continuous inverse.
    grid = [[(x, y) for x in range(5)] for y in range(3)]
    for flip in (False, True):
        for turns in range(4):
            shown = apply_dihedral(grid, turns, flip)
            element = dict(default_crop(), quarterTurns=turns, flipH=flip)
            for y, row in enumerate(shown):
                for x, cell in enumerate(row):
                    sx, sy = source_point(element, 5, 3, x + 0.5, y + 0.5)
                    if (sx - 0.5, sy - 0.5) != cell:
                        failures.append(f"dihedral {turns} {flip} at {x},{y}: {(sx, sy)} vs {cell}")
    result = {"tool": "s16_oracle.py", "check": "selftest", "failures": failures, "result": "PASS" if not failures else "FAIL"}
    print(json.dumps(result, indent=1, sort_keys=True))
    return 0 if not failures else 1


def ray_forward(perspective, width, height, px, py):
    """E-PERSP closed form, independent of the matrices: a source pixel's ray (x/f, y/f, 1) rotated by
    R_x(alpha) R_y(beta) and projected back at f, then A (aspect, scale, offsets)."""
    p = dict(PERSPECTIVE_DEFAULT, **perspective)
    f = focal_pixels(width, height)
    cx, cy = width / 2, height / 2
    alpha = math.radians(VERTICAL_SIGN * p["vertical"] / 100 * MAX_TILT_DEGREES)
    beta = math.radians(HORIZONTAL_SIGN * p["horizontal"] / 100 * MAX_TILT_DEGREES)
    x, y, z = (px - cx) / f, (py - cy) / f, 1.0
    # R_y(beta) first (the rightmost factor), then R_x(alpha).
    x, z = math.cos(beta) * x + math.sin(beta) * z, -math.sin(beta) * x + math.cos(beta) * z
    y, z = math.cos(alpha) * y - math.sin(alpha) * z, math.sin(alpha) * y + math.cos(alpha) * z
    u, v = f * x / z, f * y / z
    if perspective_version(p) == 2:
        s = p["scale"] / 100
        stretch_x, stretch_y = v2_aspect_scales(p["aspect"])
        return (cx + s * stretch_x * u + p["x"] * V2_OFFSET_PER_UNIT * width,
                cy + s * stretch_y * v - p["y"] * V2_OFFSET_PER_UNIT * height)
    s, stretch = p["scale"] / 100, 2 ** (p["aspect"] / 200)
    return cx + s * stretch * u + p["x"] * width / 200, cy + s / stretch * v + p["y"] * height / 200


def perspective_selftest():
    """E-PERSP analytic fixtures (the parts that need no Lightroom): round trip <= 0.05 px, the
    closed-form ray map against the matrix product, monotone keystone over -100...100, Rotate equals
    a crop angle, the A part (scale, aspect, offsets) at the center, fill behind the camera."""
    failures = []
    width, height = 6960, 4640
    cases = [{"vertical": v} for v in (-100, -40, 15, 100)] + [{"horizontal": h} for h in (-100, 30, 100)] + [
        {"vertical": -60, "horizontal": 35, "rotate": 2.5, "aspect": 20, "scale": 120, "x": -12.5, "y": 8},
        {"vertical": 100, "horizontal": -100, "aspect": -100, "scale": 50, "x": 100, "y": -100}]
    # ADR-099.3: the same fixtures at version 2.
    cases += [dict(case, version=2) for case in cases]
    worst = 0.0
    for perspective in cases:
        h = homography(perspective, width, height)
        identity = mat_mul(h, mat_inv(h))
        for i in range(3):
            for j in range(3):
                # The translation column is in pixels (thousands at these offsets): 1e-9 px there, 1e-12 elsewhere.
                if abs(identity[i][j] - (1.0 if i == j else 0.0)) > (1e-9 if j == 2 and i < 2 else 1e-12):
                    failures.append(f"H H^-1 != I for {perspective}")
        for gx in range(9):
            for gy in range(7):
                px, py = width * (gx + 0.5) / 9, height * (gy + 0.5) / 7
                closed = ray_forward(dict(perspective, rotate=0), width, height, px, py)
                corrected = corrected_point(perspective, width, height, px, py)
                if corrected is None:
                    continue
                if hypot(closed[0] - corrected[0], closed[1] - corrected[1]) > 1e-6:
                    failures.append(f"closed form vs matrix at {px},{py} for {perspective}")
                # Round trip through the whole chain with an uncropped, unrotated crop: forward to S',
                # then the inverse map of the output point (S' = O here when rotate is 0).
                if perspective.get("rotate", 0) == 0:
                    back = source_point(default_crop(), width, height, corrected[0], corrected[1], perspective)
                    if back is not None:
                        worst = max(worst, hypot(back[0] - px, back[1] - py))
    if worst > 0.05:
        failures.append(f"round trip {worst} px > 0.05")
    # Monotone keystone: the corrected top edge over the corrected bottom edge of the source frame.
    def edge_ratio(vertical):
        top = [corrected_point({"vertical": vertical}, width, height, x, 0) for x in (0, width)]
        bottom = [corrected_point({"vertical": vertical}, width, height, x, height) for x in (0, width)]
        return (top[1][0] - top[0][0]) / (bottom[1][0] - bottom[0][0])
    ratios = [edge_ratio(v) for v in range(-100, 101, 10)]
    if not all(b < a for a, b in zip(ratios, ratios[1:])):
        failures.append(f"keystone not monotone: {ratios}")
    if not ratios[0] > 1 > ratios[-1]:
        failures.append("Vertical -100 must widen the top (the build's stated sign), +100 narrow it")
    # Rotate alone equals the crop angle.
    a = source_point(default_crop(), width, height, 100.5, 200.5, {"rotate": 3.5})
    b = source_point(dict(default_crop(), angle=3.5, constrain=False), width, height, 100.5, 200.5)
    if a is None or hypot(a[0] - b[0], a[1] - b[1]) > 1e-9:
        failures.append("Rotate is not the crop angle")
    # A at the center: scale 150 shows the center at 1/1.5; X = 100 moves the photo right by W/2.
    q = source_point(default_crop(), width, height, width / 2 + 300, height / 2, {"scale": 150})
    if q is None or abs(q[0] - (width / 2 + 200)) > 1e-9:
        failures.append(f"scale 150: {q}")
    q = source_point(default_crop(), width, height, width / 2 + 10, height / 2 + 10, {"x": 100})
    if q is None or abs(q[0] - (10 + 0)) > 1e-9 or abs(q[1] - (height / 2 + 10)) > 1e-9:
        failures.append(f"x 100: {q}")
    q = source_point(default_crop(), width, height, width / 2 + 100, height / 2 + 100, {"aspect": 100})
    if q is None or abs(q[0] - (width / 2 + 100 / math.sqrt(2))) > 1e-9 or abs(q[1] - (height / 2 + 100 * math.sqrt(2))) > 1e-9:
        failures.append(f"aspect 100: {q}")
    # ADR-099.3, version 2 against E-LRP batch 1's Lightroom measurements (source A, 6960 x 4640; each a feature's
    # displacement from the baseline, per_variant.jsonl map_LR): the forward map of the corners and the center.
    lightroom = [
        ({"rotate": -5.0}, [(0, 0, -188.9, 312.1), (width, 0, -215.4, -294.4), (0, height, 215.4, 294.4), (width, height, 189.0, -312.1)]),
        ({"rotate": 5.0}, [(0, 0, 215.4, -294.5), (width, 0, 188.9, 312.1), (0, height, -188.9, -312.1), (width, height, -215.4, 294.4)]),
        ({"x": 10.0}, [(0, 0, 564.8, -0.1), (width / 2, height / 2, 564.7, 0.0), (width, height, 564.7, 0.2)]),
        ({"y": 10.0}, [(0, 0, 0.2, -376.3), (width / 2, height / 2, -0.0, -376.4), (width, height, 0.2, -376.2)]),
    ]
    lightroom_worst = 0.0
    for change, points in lightroom:
        perspective = dict(change, version=2)
        for px, py, dx, dy in points:
            if "rotate" in change:
                # Rotate alone: the output point whose source is (px, py) under theta = the Rotate's angle.
                theta = math.radians(rotate_degrees(perspective))
                ox = width / 2 + math.cos(theta) * (px - width / 2) + math.sin(theta) * (py - height / 2)
                oy = height / 2 - math.sin(theta) * (px - width / 2) + math.cos(theta) * (py - height / 2)
                back = source_point(dict(default_crop(), constrain=False), width, height, ox, oy, perspective)
                if back is None or hypot(back[0] - px, back[1] - py) > 1e-6:
                    failures.append(f"v2 rotate inverse at {px},{py}: {back}")
                moved = (ox, oy)
            else:
                moved = corrected_point(perspective, width, height, px, py)
            miss = hypot(moved[0] - px - dx, moved[1] - py - dy)
            lightroom_worst = max(lightroom_worst, miss)
            if miss > 2.0:
                failures.append(f"v2 {change} at {px},{py}: moved {moved[0] - px:.1f},{moved[1] - py:.1f}, Lightroom {dx},{dy}")
    # Aspect: Lightroom's scales (refined by the direct correspondence; see above): the scale of a step away from the
    # center along x and y, within 3e-4 (about 1 px at the frame's edge).
    for aspect, (lx, ly) in ((-50, (1.048935, 0.953909)), (50, (0.953585, 1.049302))):
        perspective = {"aspect": aspect, "version": 2}
        center = corrected_point(perspective, width, height, width / 2, height / 2)
        right = corrected_point(perspective, width, height, width / 2 + 1000, height / 2)
        down = corrected_point(perspective, width, height, width / 2, height / 2 + 1000)
        sx, sy = (right[0] - center[0]) / 1000, (down[1] - center[1]) / 1000
        lightroom_worst = max(lightroom_worst, abs(sx - lx) * width / 2, abs(sy - ly) * height / 2)
        if abs(sx - lx) > 3e-4 or abs(sy - ly) > 3e-4 or hypot(center[0] - width / 2, center[1] - height / 2) > 1e-9:
            failures.append(f"v2 aspect {aspect}: scales {sx:.6f},{sy:.6f}, Lightroom {lx},{ly}")
    # Version 1 stays the card's model: Rotate +5 turns the content the other way.
    a = source_point(default_crop(), width, height, 100.5, 200.5, {"rotate": 5.0, "version": 2})
    b = source_point(dict(default_crop(), angle=-5.0, constrain=False), width, height, 100.5, 200.5)
    if a is None or hypot(a[0] - b[0], a[1] - b[1]) > 1e-9:
        failures.append("v2 Rotate +5 is not the crop angle -5")
    # Behind the camera: far outside the frame under a strong tilt the output is fill (None).
    far = None
    for distance in range(1, 200):
        point = source_point(dict(default_crop(), constrain=False), width, height, width / 2, height / 2 - distance * 100,
                             {"vertical": 100, "scale": 50})
        if point is None:
            far = distance
            break
    result = {"tool": "s16_oracle.py", "check": "perspective-selftest", "roundTripWorstPx": worst, "keystoneRatios": ratios,
              "v2LightroomWorstPx": lightroom_worst,
              "firstFillRowsAbove": far, "failures": failures, "result": "PASS" if not failures else "FAIL"}
    print(json.dumps(result, indent=1, sort_keys=True))
    return 0 if not failures else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["selftest", "compare", "dihedral", "size", "perspective-selftest"])
    parser.add_argument("file", nargs="?")
    parser.add_argument("--identity")
    parser.add_argument("--output")
    parser.add_argument("--crop", help="the crop operation's params as JSON")
    parser.add_argument("--samples", type=int, default=4000)
    parser.add_argument("--perspective", help="S16b: the perspective operation's params as JSON")
    args = parser.parse_args()
    if args.command == "selftest":
        return selftest()
    if args.command == "perspective-selftest":
        return perspective_selftest()
    if args.command == "size":
        if not args.file:
            parser.error("size needs a file")
        print(" ".join(str(value) for value in image_size(args.file)))
        return 0
    if not (args.identity and args.output and args.crop):
        parser.error(f"{args.command} needs --identity, --output and --crop")
    crop = dict(default_crop(), **json.loads(args.crop))
    if args.command == "dihedral":
        report = dihedral_compare(args.identity, args.output, crop["quarterTurns"], crop["flipH"])
    else:
        perspective = json.loads(args.perspective) if args.perspective else None
        report = compare_exports(args.identity, args.output, crop, samples=args.samples, perspective=perspective)
    print(json.dumps(report, indent=1, sort_keys=True))
    return 0 if report["result"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
