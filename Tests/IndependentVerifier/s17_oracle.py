#!/usr/bin/env python3
"""The independent oracle of S17b (lens correction application: OP-LENS-1 lensProfile v1, lensManual v1).

Standard library only. Written from the S17b specification (the S17 brief sections 4, 5 and 12, the
S16 brief section 2, the orchestrator's binding S17b spec text), the public Adobe camera-model
technical report and the Lensfun documentation. It does NOT read the Swift code; it shares only the
specification. It reuses the earlier independent oracles s16_oracle.py (crop/straighten geometry,
Catmull-Rom, the 16-bit TIFF reader, sRGB) and s17_lens_oracle.py (Lensfun DB reader and
interpolation, used only by the selftest's C-1 vectors).

Frames (continuous pixels, upper-left origin, y down, pixel (m, n) centered at (m + 0.5, n + 0.5)):
  S       the oriented full-resolution source, W x H (what the user sees, what exports are made from)
  sensor  the unoriented frame, Ws x Hs (W, H swapped for EXIF orientations 5-8)
Every lens-profile model is evaluated in the sensor frame: p_S -> p_sensor -> model -> back to S.
The orientation is resolved.orientation (spec amendment); lensManual works in S about (W/2, H/2).

Inverse chain of an output point q: p_u = s16 steps 1-4 (crop, straighten, turns/flip);
x_G = Dist_profile(Dist_manual(p_u)) (manual innermost); x_R, x_B = TCA(x_G); each channel is
sampled with Catmull-Rom at its own position; coverage from x_G; vignetting (profile gain^sigma x
manual gain) is a pointwise gain on the source BEFORE the geometry node, evaluated at source pixel
centers in S. The channels are those of the graph's working RGB, linear Rec. 2020 (docs/29 "Shared
definitions", the S16 brief section 2); `compare` converts the sRGB export there before the resample and
skips a sample when any of its taps is clipped (ADR-129 item 5; see compare_rasters).

Commands:
  s17_oracle.py selftest [--db DIR] [--require-db]
  s17_oracle.py map --profile JSON [--manual JSON] [--crop JSON] --width W --height H [--orientation O] --points "x,y;x,y"
  s17_oracle.py lcp-resolve --lcp FILE --focal F --aperture N --image-crop C --width W --height H [--orientation O]
                            [--camera-make M --camera-model M]
  s17_oracle.py compare --off OFF.tif --on ON.tif --profile JSON [--manual JSON] [--orientation O] [--samples 4000] [--tolerance 2]
  s17_oracle.py corner-gain --off OFF.tif --on ON.tif --profile JSON [--manual JSON] [--orientation O]
  s17_oracle.py fixtures                      prints lens-fixtures.json (used by make_lens_fixtures.py)
Exit status: 0 PASS, 1 FAIL, 2 usage error. The selftest exits 0 when nothing FAILED; parts that
need the Lensfun DB report NOT RUN (never PASS) without it, and the overall result is then
"INCOMPLETE" (exit 1 with --require-db).
"""

import argparse
import hashlib
import json
import math
import os
import statistics
import sys
import xml.etree.ElementTree as ET

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import s16_oracle as s16  # noqa: E402
import s17_lens_oracle as lensdb  # noqa: E402

DIAG35 = math.hypot(36.0, 24.0)
OPAQUE_TOLERANCE = 1e-7
EDGE_SAMPLES = 257
# Frame fill of a profile distortion correction (B2-A lease 9 follow-up, orchestrator's direction): the smallest zoom
# z >= 1 about the optical centre that keeps every boundary pixel centre of the full frame FILL_MARGIN beyond half a
# pixel inside the source, under the profile part alone (manual distortion, crop and perspective keep the white fill).
# ADR-142 item 7 (A2): an Adobe LCP (acm) distortion is fitted to the frame both ways, as Lightroom does: z is the
# smallest zoom in [FILL_MIN, FILL_MAX] that keeps the frame covered, so a barrel correction that already covers it is
# zoomed OUT (z < 1) until a boundary pixel touches the margin (measured on A-183, RF-S 18-150 @ 18 mm: Lightroom's
# short-edge middles move 0.05 px). Lensfun models keep z >= 1 (their own normalisation keeps the frame; unchanged).
FILL_MARGIN = 1e-3
FILL_MAX = 2.0
FILL_MIN = 0.5
FILL_ITERATIONS = 60
NEWTON_STEP = 1e-3
NEWTON_ITERATIONS = 30
NEWTON_STOP = 1e-6
ROUND_TRIP_LIMIT = 0.05
def _find_lab_db():
    """The lab's pinned Lensfun DB, found by walking up from this file (repo root or a TestWork worktree)."""
    folder = HERE
    for _ in range(6):
        candidate = os.path.join(folder, "Photo Editor Feasibility Tests", "2026-09-27", "references", "lensfun", "data", "db")
        if os.path.isdir(candidate):
            return candidate
        folder = os.path.dirname(folder)
    return None


LAB_DB = _find_lab_db()


class UsageError(Exception):
    pass


# --- orientation ------------------------------------------------------------------------------

def sensor_size(width, height, orientation):
    """(Ws, Hs) of an S frame W x H."""
    return (height, width) if orientation >= 5 else (width, height)


def sensor_to_display(x, y, ws, hs, orientation):
    """Display (S) point of a sensor point (continuous coordinates)."""
    return {
        1: (x, y), 2: (ws - x, y), 3: (ws - x, hs - y), 4: (x, hs - y),
        5: (y, x), 6: (hs - y, x), 7: (hs - y, ws - x), 8: (y, ws - x),
    }[orientation]


def display_to_sensor(x, y, ws, hs, orientation):
    """Sensor point of a display (S) point: the inverse of sensor_to_display."""
    return {
        1: (x, y), 2: (ws - x, y), 3: (ws - x, hs - y), 4: (x, hs - y),
        5: (y, x), 6: (y, hs - x), 7: (ws - y, hs - x), 8: (ws - y, x),
    }[orientation]


# --- recipe values ----------------------------------------------------------------------------

def default_profile():
    return {"enable": False, "profile": None, "resolved": None,
            "scales": {"distortion": 100, "tca": 100, "vignetting": 100},
            "selection": {"mode": "auto", "ruleID": None},
            "shot": {"apertureSource": "none", "distanceM": None, "fNumber": None, "focalMM": None, "focalSource": "none"}}


def default_manual():
    return {"distortion": 0, "vignetting": {"amount": 0, "midpoint": 50}}


def acm_poly(terms, x, y):
    """The Adobe rectilinear model (technical report, p. 5) on normalized coordinates."""
    k1, k2, k3, k4, k5 = (list(terms) + [0.0] * 5)[:5]
    r2 = x * x + y * y
    radial = 1 + k1 * r2 + k2 * r2 * r2 + k3 * r2 * r2 * r2
    tangential = 2 * (k4 * y + k5 * x)
    return x * radial + tangential * x + k5 * r2, y * radial + tangential * y + k4 * r2


class AcmFrame:
    """Normalization of an Adobe camera model on the target sensor frame (C17-4 as settled):
    u0 = cx * Ws, v0 = cy * Hs, F = focal * Dmax, cross-sensor factor k."""

    def __init__(self, focal, center, ws, hs, k):
        dmax = max(ws, hs)
        self.u0, self.v0 = center[0] * ws, center[1] * hs
        self.fx, self.fy = focal[0] * dmax, focal[1] * dmax
        self.k = k

    def normalize(self, p):
        return (p[0] - self.u0) * self.k / self.fx, (p[1] - self.v0) * self.k / self.fy

    def pixel(self, x, y):
        return self.u0 + x * self.fx / self.k, self.v0 + y * self.fy / self.k


class ProfileModel:
    """The resolved lens profile on the sensor frame (Ws x Hs). Points in and out are sensor-frame
    continuous coordinates. Strengths are applied by LensMap, not here."""

    def __init__(self, profile, resolved, ws, hs):
        self.ws, self.hs = ws, hs
        self.distortion = resolved.get("distortion")
        self.tca = resolved.get("tca")
        self.vignetting = resolved.get("vignetting")
        calib_crop = float(profile["calibCrop"])
        calib_aspect = float(profile["calibAspect"])
        image_crop = float(resolved["imageCrop"])
        real_focal = float(resolved["realFocal"])
        center = resolved.get("center") or [0.0, 0.0]
        # Lensfun normalization (index coordinates i = p - 0.5).
        self.norm = DIAG35 / image_crop / math.hypot(ws, hs) / real_focal
        size = min(ws - 1, hs - 1)
        self.cx = (ws - 1) / 2 + center[0] * size / 2
        self.cy = (hs - 1) / 2 + center[1] * size / 2
        self.s = real_focal / (DIAG35 / calib_crop / math.hypot(calib_aspect, 1) / 2)
        self.s_v = real_focal / (DIAG35 / calib_crop / 2)
        # Adobe camera model cross-sensor factor.
        dmax = max(ws, hs)
        self.k = (calib_crop / image_crop) * (dmax / math.hypot(ws, hs)) / (calib_aspect / math.hypot(calib_aspect, 1))
        self.geometry_frame = None
        if self.distortion is not None and self.distortion["model"] == "acm":
            self.geometry_frame = AcmFrame(self.distortion["focal"], self.distortion["imageCenter"], ws, hs, self.k)
        elif self.tca is not None and self.tca["model"] == "acm":
            red = self.tca["red"]
            self.geometry_frame = AcmFrame(red["focal"], red["imageCenter"], ws, hs, self.k)
        self.vignette_frame = None
        if self.vignetting is not None and self.vignetting["model"] == "acm":
            self.vignette_frame = AcmFrame(self.vignetting["focal"], self.vignetting["imageCenter"], ws, hs, self.k)
        self._prepare_lensfun()

    def _prepare_lensfun(self):
        s = self.s
        self.dist_terms = None
        if self.distortion is not None:
            model, t = self.distortion["model"], [float(v) for v in self.distortion.get("terms", [])]
            if model == "ptlens":
                a, b, c = t
                d = 1 - a - b - c
                self.dist_terms = (a * s ** 3 / d ** 4, b * s ** 2 / d ** 3, c * s / d ** 2)
            elif model == "poly3":
                d = 1 - t[0]
                self.dist_terms = (t[0] * s * s / d ** 3,)
            elif model == "poly5":
                self.dist_terms = (t[0] * s ** 2, t[1] * s ** 4)
            elif model == "acm":
                self.dist_terms = tuple(t)
            else:
                raise UsageError(f"unknown distortion model {model}")
        self.tca_terms = None
        if self.tca is not None:
            model = self.tca["model"]
            if model == "linear":
                self.tca_terms = tuple(float(v) for v in self.tca["terms"])
            elif model == "poly3":
                vr, vb, cr, cb, br, bb = (float(v) for v in self.tca["terms"])
                self.tca_terms = (vr, vb, cr * s, cb * s, br * s * s, bb * s * s)
            elif model != "acm":
                raise UsageError(f"unknown tca model {model}")
        if self.vignetting is not None and self.vignetting["model"] not in ("pa", "acm"):
            raise UsageError(f"unknown vignetting model {self.vignetting['model']}")

    # Lensfun helpers
    def to_u(self, p):
        return (p[0] - 0.5 - self.cx) * self.norm, (p[1] - 0.5 - self.cy) * self.norm

    def from_u(self, u):
        return u[0] / self.norm + self.cx + 0.5, u[1] / self.norm + self.cy + 0.5

    def distort(self, p):
        model = self.distortion["model"]
        if model == "acm":
            frame = self.geometry_frame
            x, y = frame.normalize(p)
            return frame.pixel(*acm_poly(self.dist_terms, x, y))
        u = self.to_u(p)
        r = math.hypot(*u)
        t = self.dist_terms
        if model == "ptlens":
            factor = t[0] * r ** 3 + t[1] * r * r + t[2] * r + 1
        elif model == "poly3":
            factor = 1 + t[0] * r * r
        else:
            factor = 1 + t[0] * r * r + t[1] * r ** 4
        return self.from_u((u[0] * factor, u[1] * factor))

    def chromatic(self, p_green):
        """(red, blue) positions for the distorted green point (full strength)."""
        model = self.tca["model"]
        if model == "acm":
            frame = self.geometry_frame
            x, y = frame.normalize(p_green)
            out = []
            for key in ("red", "blue"):
                part = self.tca[key]
                xr, yr = acm_poly(part["terms"], x, y)
                out.append(frame.pixel(part["scale"] * xr, part["scale"] * yr))
            return out[0], out[1]
        u = self.to_u(p_green)
        t = self.tca_terms
        if model == "linear":
            fr, fb = t[0], t[1]
        else:
            r = math.hypot(*u)
            fr = t[4] * r * r + t[2] * r + t[0]
            fb = t[5] * r * r + t[3] * r + t[1]
        return self.from_u((u[0] * fr, u[1] * fr)), self.from_u((u[0] * fb, u[1] * fb))

    def vignette_gain(self, p):
        """Full-strength gain at the sensor point p (the distorted, observed image)."""
        if self.vignetting["model"] == "acm":
            x, y = self.vignette_frame.normalize(p)
            r2 = x * x + y * y
            a1, a2, a3 = (float(v) for v in self.vignetting["terms"])
            return 1 / (1 + a1 * r2 + a2 * r2 * r2 + a3 * r2 ** 3)
        k1, k2, k3 = (float(v) for v in self.vignetting["terms"])
        r = min(math.hypot(*self.to_u(p)) * self.s_v, 1.0)
        r2 = r * r
        return 1 / (1 + k1 * r2 + k2 * r2 * r2 + k3 * r2 ** 3)

    def vignette_radius(self, p):
        """The unclamped pa radius (diagnostics only)."""
        return math.hypot(*self.to_u(p)) * self.s_v

    def distortion_center(self):
        """The sensor-frame point the distortion model is centred on (its r = 0)."""
        if self.distortion["model"] == "acm":
            return self.geometry_frame.u0, self.geometry_frame.v0
        return self.from_u((0.0, 0.0))


class LensMap:
    """The S17b part of the geometry node plus the vignetting gain, for one photo."""

    def __init__(self, profile_params, manual_params, width, height, orientation=None, crop=None, fill=True):
        params = dict(default_profile(), **(profile_params or {}))
        manual = dict(default_manual(), **(manual_params or {}))
        manual["vignetting"] = dict(default_manual()["vignetting"], **manual.get("vignetting", {}))
        resolved = params.get("resolved")
        resolved_orientation = int(resolved["orientation"]) if resolved and "orientation" in resolved else None
        if orientation is not None and resolved_orientation is not None and int(orientation) != resolved_orientation:
            raise UsageError(f"orientation {orientation} does not match resolved.orientation {resolved_orientation}")
        self.orientation = resolved_orientation or int(orientation or 1)
        if self.orientation not in range(1, 9):
            raise UsageError(f"orientation {self.orientation} outside 1...8")
        self.width, self.height = width, height
        self.ws, self.hs = sensor_size(width, height, self.orientation)
        self.crop = dict(s16.default_crop(), **(crop or {}))
        self.output_size = s16.output_size(self.crop, width, height)
        self.ex, self.ey = s16.edge_scales(self.crop, width, height)
        scales = dict(default_profile()["scales"], **params.get("scales", {}))
        self.sd, self.st, self.sv = scales["distortion"] / 100, scales["tca"] / 100, scales["vignetting"] / 100
        self.model = None
        if params.get("enable") and resolved is not None:
            if params.get("profile") is None:
                raise UsageError("resolved terms need profile.calibCrop and profile.calibAspect")
            self.model = ProfileModel(params["profile"], resolved, self.ws, self.hs)
        self.use_distortion = self.model is not None and self.model.distortion is not None and self.sd != 0
        self.use_tca = self.model is not None and self.model.tca is not None and self.st != 0
        self.use_vignetting = self.model is not None and self.model.vignetting is not None and self.sv != 0
        self.manual_k = -0.15 * manual["distortion"] / 100
        self.manual_amount = manual["vignetting"]["amount"]
        self.manual_q = 2 * 2 ** ((manual["vignetting"]["midpoint"] - 50) / 25)
        self.half_diagonal = math.hypot(width, height) / 2
        self.c = (width / 2, height / 2)
        self._opaque = None
        self.fill = 1.0
        if self.use_distortion:
            self.optical_center = self.to_display(self.model.distortion_center())
            if fill:
                self.fill = self._fill_scale()
        # Affine part of steps 1-3, for the forward map's starting point.
        p0 = s16.source_point(self.crop, width, height, 0.0, 0.0)
        p1 = s16.source_point(self.crop, width, height, 1.0, 0.0)
        p2 = s16.source_point(self.crop, width, height, 0.0, 1.0)
        self.affine = (p0, (p1[0] - p0[0], p1[1] - p0[1]), (p2[0] - p0[0], p2[1] - p0[1]))

    # frames
    def to_sensor(self, p):
        return display_to_sensor(p[0], p[1], self.ws, self.hs, self.orientation)

    def to_display(self, p):
        return sensor_to_display(p[0], p[1], self.ws, self.hs, self.orientation)

    # step 5
    def manual_distort(self, p):
        if self.manual_k == 0:
            return p
        dx, dy = p[0] - self.c[0], p[1] - self.c[1]
        rho2 = (dx * dx + dy * dy) / (self.half_diagonal ** 2)
        f = 1 + self.manual_k * rho2
        return self.c[0] + dx * f, self.c[1] + dy * f

    def profile_distort(self, p, zoom=None):
        """p + sd (Dist(c + (p - c) / z) - p), c the optical centre, z the frame-fill zoom (1: none)."""
        if not self.use_distortion:
            return p
        z = self.fill if zoom is None else zoom
        c = self.optical_center
        q = p if z == 1 else (c[0] + (p[0] - c[0]) / z, c[1] + (p[1] - c[1]) / z)
        d = self.to_display(self.model.distort(self.to_sensor(q)))
        return p[0] + self.sd * (d[0] - p[0]), p[1] + self.sd * (d[1] - p[1])

    def _frame_boundary(self):
        w, h = self.width, self.height
        points = [(0.5, 0.5), (w - 0.5, 0.5), (0.5, h - 0.5), (w - 0.5, h - 0.5)]
        for k in range(EDGE_SAMPLES):
            x = 0.5 + (w - 1) * k / (EDGE_SAMPLES - 1)
            y = 0.5 + (h - 1) * k / (EDGE_SAMPLES - 1)
            points += [(x, 0.5), (x, h - 0.5), (0.5, y), (w - 0.5, y)]
        return points

    def _fill_covers(self, z, points):
        for p in points:
            g = self.profile_distort(p, zoom=z)
            if not (math.isfinite(g[0]) and math.isfinite(g[1])):
                return False
            if min(g[0], self.width - g[0], g[1], self.height - g[1]) < 0.5 + FILL_MARGIN:
                return False
        return True

    def _fill_scale(self):
        """The frame-fill zoom: 1 when the profile part covers the frame, else the covered end of a bisection on [1, FILL_MAX].
        An acm (LCP) distortion that covers at 1 is instead the covered end of a bisection on [FILL_MIN, 1] (FILL_MIN if
        even that covers)."""
        points = self._frame_boundary()
        if self._fill_covers(1.0, points):
            if self.model.distortion.get("model") != "acm":
                return 1.0
            if self._fill_covers(FILL_MIN, points):
                return FILL_MIN
            low, high = FILL_MIN, 1.0
            for _ in range(FILL_ITERATIONS):
                middle = (low + high) / 2
                if self._fill_covers(middle, points):
                    high = middle
                else:
                    low = middle
            return high
        if not self._fill_covers(FILL_MAX, points):
            return FILL_MAX
        low, high = 1.0, FILL_MAX
        for _ in range(FILL_ITERATIONS):
            middle = (low + high) / 2
            if self._fill_covers(middle, points):
                high = middle
            else:
                low = middle
        return high

    def green(self, p_u):
        return self.profile_distort(self.manual_distort(p_u))

    def chromatic(self, green):
        if not self.use_tca:
            return green, green
        red, blue = self.model.chromatic(self.to_sensor(green))
        out = []
        for point in (red, blue):
            d = self.to_display(point)
            out.append((green[0] + self.st * (d[0] - green[0]), green[1] + self.st * (d[1] - green[1])))
        return out[0], out[1]

    def positions(self, qx, qy):
        """(red, green, blue) source positions in S of the output point (qx, qy)."""
        p_u = s16.source_point(self.crop, self.width, self.height, qx, qy)
        g = self.green(p_u)
        r, b = self.chromatic(g)
        return r, g, b

    # vignetting (S-frame source point)
    def profile_gain(self, p):
        if not self.use_vignetting:
            return 1.0
        return self.model.vignette_gain(self.to_sensor(p)) ** self.sv

    def manual_gain(self, p):
        if self.manual_amount == 0:
            return 1.0
        rho = math.hypot(p[0] - self.c[0], p[1] - self.c[1]) / self.half_diagonal
        return 2 ** (1.5 * (self.manual_amount / 100) * rho ** self.manual_q)

    def gain(self, p):
        return self.profile_gain(p) * self.manual_gain(p)

    # step 7
    def distance(self, green):
        return min(min(green[0], self.width - green[0]) / self.ex, min(green[1], self.height - green[1]) / self.ey)

    def opaque(self):
        if self._opaque is None:
            w, h = self.output_size
            points = []
            for k in range(EDGE_SAMPLES):
                x = 0.5 + (w - 1) * k / (EDGE_SAMPLES - 1)
                y = 0.5 + (h - 1) * k / (EDGE_SAMPLES - 1)
                points += [(x, 0.5), (x, h - 0.5), (0.5, y), (w - 0.5, y)]
            points += [(0.5, 0.5), (w - 0.5, 0.5), (0.5, h - 0.5), (w - 0.5, h - 0.5)]
            self._opaque = all(self.distance(self.positions(x, y)[1]) >= 0.5 - OPAQUE_TOLERANCE for x, y in points)
        return self._opaque

    def alpha_at(self, qx, qy, green=None):
        if self.opaque():
            return 1.0
        if green is None:
            green = self.positions(qx, qy)[1]
        return min(max(0.5 + self.distance(green), 0.0), 1.0)

    def evaluate(self, qx, qy):
        red, green, blue = self.positions(qx, qy)
        return {"red": list(red), "green": list(green), "blue": list(blue), "gain": self.gain(green),
                "alpha": self.alpha_at(qx, qy, green)}

    # forward map (S -> output), for overlays
    def forward(self, sx, sy):
        (ox, oy), (ax, ay), (bx, by) = self.affine
        det = ax * by - bx * ay
        dx, dy = sx - ox, sy - oy
        q = [(by * dx - bx * dy) / det, (-ay * dx + ax * dy) / det]
        h = NEWTON_STEP
        for iteration in range(NEWTON_ITERATIONS + 1):
            g = self.positions(q[0], q[1])[1]
            ex, ey = g[0] - sx, g[1] - sy
            if math.hypot(ex, ey) < NEWTON_STOP:
                return q, iteration
            if iteration == NEWTON_ITERATIONS:
                break
            gxp = self.positions(q[0] + h, q[1])[1]
            gxm = self.positions(q[0] - h, q[1])[1]
            gyp = self.positions(q[0], q[1] + h)[1]
            gym = self.positions(q[0], q[1] - h)[1]
            j00, j10 = (gxp[0] - gxm[0]) / (2 * h), (gxp[1] - gxm[1]) / (2 * h)
            j01, j11 = (gyp[0] - gym[0]) / (2 * h), (gyp[1] - gym[1]) / (2 * h)
            d = j00 * j11 - j01 * j10
            q[0] -= (j11 * ex - j01 * ey) / d
            q[1] -= (-j10 * ex + j00 * ey) / d
        return q, NEWTON_ITERATIONS


# --- raster node (tiny fixtures) ----------------------------------------------------------------

def render_raster(pixels, width, height, lens):
    """pixels: row-major linear RGB list. Returns [(r, g, b, alpha)] row-major over the output."""
    gained = []
    for j in range(height):
        for i in range(width):
            g = lens.gain((i + 0.5, j + 0.5))
            start = (j * width + i) * 3
            gained.append(tuple(v * g for v in pixels[start:start + 3]))
    w_o, h_o = lens.output_size
    out = []
    for y in range(h_o):
        for x in range(w_o):
            red, green, blue = lens.positions(x + 0.5, y + 0.5)
            color = []
            for channel, point in enumerate((red, green, blue)):
                value = s16.sample(lambda i, j, c=channel: (gained[j * width + i][c],), width, height, point[0], point[1])
                color.append(value[0])
            out.append((color[0], color[1], color[2], lens.alpha_at(x + 0.5, y + 0.5, green)))
    return out


# --- LCP parsing and sub-profile selection ------------------------------------------------------

RDF = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
PHOTOSHOP = "http://ns.adobe.com/photoshop/1.0/"
STCAMERA = "http://ns.adobe.com/photoshop/1.0/camera-profile"
APEX_F8 = 6.0
APEX_TOLERANCE = 1e-4


class LCPError(Exception):
    pass


def _local(tag, namespace):
    prefix = "{" + namespace + "}"
    return tag[len(prefix):] if tag.startswith(prefix) else None


def resource(element):
    """(simple properties, structured properties) of an RDF resource node in any of the forms
    (child elements, attributes, a nested rdf:Description)."""
    props, models = {}, {}
    for key, value in element.attrib.items():
        name = _local(key, STCAMERA)
        if name is not None:
            props[name] = value.strip()
    for child in element:
        if child.tag == "{" + RDF + "}Description":
            p, m = resource(child)
            props.update(p)
            models.update(m)
            continue
        name = _local(child.tag, STCAMERA)
        if name is None:
            continue
        structured = len(child) > 0 or any(_local(k, STCAMERA) for k in child.attrib)
        if structured:
            models[name] = child
        else:
            props[name] = (child.text or "").strip()
    return props, models


def _num(props, name, default=None):
    if name not in props:
        return default
    try:
        value = float(props[name])
    except ValueError:
        raise LCPError(f"notANumber:{name}")
    if not math.isfinite(value):
        raise LCPError(f"notANumber:{name}")
    return value


def _model_values(element, parent=None, kind="geometry"):
    props, models = resource(element)
    inherited = parent or {}

    def pick(name, default):
        value = _num(props, name)
        if value is None:
            value = inherited.get(name, default)
        return value

    focal_x, focal_y = pick("FocalLengthX", None), pick("FocalLengthY", None)
    if focal_x is None or focal_y is None:
        raise LCPError("modelFocalLengthMissing")
    values = {"FocalLengthX": focal_x, "FocalLengthY": focal_y,
              "ImageXCenter": pick("ImageXCenter", 0.5), "ImageYCenter": pick("ImageYCenter", 0.5),
              "ScaleFactor": _num(props, "ScaleFactor", 1.0)}
    if kind == "vignette":
        values["terms"] = [_num(props, f"VignetteModelParam{i}", 0.0) for i in (1, 2, 3)]
    else:
        values["terms"] = [_num(props, f"RadialDistortParam{i}", 0.0) for i in (1, 2, 3)] + \
                          [_num(props, f"TangentialDistortParam{i}", 0.0) for i in (1, 2)]
    return values, models


def parse_lcp(data):
    """Sub-profiles of an LCP file (bytes). Raises LCPError with a typed reason."""
    try:
        root = ET.fromstring(data)
    except ET.ParseError:
        raise LCPError("malformedXML")
    profiles = root.find(".//{" + PHOTOSHOP + "}CameraProfiles")
    if profiles is None:
        raise LCPError("noCameraProfiles")
    seq = profiles.find("{" + RDF + "}Seq")
    items = [] if seq is None else seq.findall("{" + RDF + "}li")
    if not items:
        raise LCPError("noCameraProfiles")
    subs = []
    for index, item in enumerate(items):
        props, models = resource(item)
        focal = _num(props, "FocalLength")
        av = _num(props, "ApertureValue")
        if focal is None or av is None:
            raise LCPError("subProfileMissingFocalOrAperture")
        sub = {"index": index, "props": props, "FocalLength": focal, "ApertureValue": av,
               "FocusDistance": _num(props, "FocusDistance", 0.0),
               "SensorFormatFactor": _num(props, "SensorFormatFactor"),
               "ImageWidth": _num(props, "ImageWidth"), "ImageLength": _num(props, "ImageLength"),
               "geometry": None, "red": None, "blue": None, "vignette": None, "fisheye": "FisheyeModel" in models}
        container = models
        if "PerspectiveModel" in models:
            geometry, nested = _model_values(models["PerspectiveModel"])
            sub["geometry"] = geometry
            container = dict(models, **nested)
        parent = sub["geometry"]
        if "ChromaticRedGreenModel" in container and "ChromaticBlueGreenModel" in container:
            sub["red"], _ = _model_values(container["ChromaticRedGreenModel"], parent)
            sub["blue"], _ = _model_values(container["ChromaticBlueGreenModel"], parent)
        if "VignetteModel" in container:
            sub["vignette"], _ = _model_values(container["VignetteModel"], parent, kind="vignette")
        subs.append(sub)
    return subs


def _flat(model):
    return [model["FocalLengthX"], model["FocalLengthY"], model["ImageXCenter"], model["ImageYCenter"],
            model["ScaleFactor"]] + list(model["terms"])


def _lerp(a, b, t):
    return [x + (y - x) * t for x, y in zip(a, b)]


def _interpolate_focal(by_focal, focal):
    """(values, outside) linearly in focal between the bracketing calibrated focal lengths."""
    focals = sorted(by_focal)
    if focal <= focals[0]:
        return by_focal[focals[0]], focal < focals[0]
    if focal >= focals[-1]:
        return by_focal[focals[-1]], focal > focals[-1]
    for lo, hi in zip(focals, focals[1:]):
        if lo <= focal <= hi:
            if focal == lo:
                return by_focal[lo], False
            if focal == hi:
                return by_focal[hi], False
            return _lerp(by_focal[lo], by_focal[hi], (focal - lo) / (hi - lo)), False
    raise AssertionError("unreachable")


def _geometry_choice(subs, focal_length):
    """The sub-profile used at one focal length: the largest focus distance, then the aperture
    nearest APEX 6 (f/8), then the smaller aperture value; then document order."""
    return sorted(subs, key=lambda s: (-s["FocusDistance"], abs(s["ApertureValue"] - APEX_F8), s["ApertureValue"], s["index"]))[0]


def resolve_lcp(subs, focal, f_number, image_crop, orientation=1):
    flags = {"lcpConventionUnverified"}  # every LCP resolution (C17-4 conventions are observed, not documented)
    calib_crop = subs[0]["SensorFormatFactor"]
    if calib_crop is None:
        calib_crop = image_crop
        flags.add("lcpSensorUnknown")
    aspect = 1.5
    for sub in subs:
        if sub["ImageWidth"] and sub["ImageLength"]:
            aspect = max(sub["ImageWidth"], sub["ImageLength"]) / min(sub["ImageWidth"], sub["ImageLength"])
            break
    resolved = {"center": [0.0, 0.0], "distortion": None, "imageCrop": image_crop, "orientation": orientation,
                "realFocal": focal, "tca": None, "vignetting": None}
    # Geometry.
    candidates = [s for s in subs if s["geometry"] is not None]
    if candidates:
        by_focal = {}
        for f in sorted({s["FocalLength"] for s in candidates}):
            by_focal[f] = _flat(_geometry_choice([s for s in candidates if s["FocalLength"] == f], f)["geometry"])
        values, outside = _interpolate_focal(by_focal, focal)
        if outside:
            flags.add("distortionOutsideCalibratedRange")
        resolved["distortion"] = {"focal": values[0:2], "imageCenter": values[2:4], "model": "acm", "terms": values[5:10]}
    elif any(s["fisheye"] for s in subs):
        flags.add("unsupportedModel")
    # Lateral CA.
    candidates = [s for s in subs if s["red"] is not None and s["blue"] is not None]
    if candidates:
        by_focal = {}
        for f in sorted({s["FocalLength"] for s in candidates}):
            choice = _geometry_choice([s for s in candidates if s["FocalLength"] == f], f)
            by_focal[f] = _flat(choice["red"]) + _flat(choice["blue"])
        values, outside = _interpolate_focal(by_focal, focal)
        if outside:
            flags.add("chromaticAberrationOutsideCalibratedRange")

        def part(v):
            return {"focal": v[0:2], "imageCenter": v[2:4], "scale": v[4], "terms": v[5:10]}
        resolved["tca"] = {"blue": part(values[10:20]), "model": "acm", "red": part(values[0:10])}
    # Vignetting.
    candidates = [s for s in subs if s["vignette"] is not None]
    if candidates and f_number:
        av = 2 * math.log2(f_number)
        by_focal = {}
        for f in sorted({s["FocalLength"] for s in candidates}):
            at_f = [s for s in candidates if s["FocalLength"] == f]
            far = max(s["FocusDistance"] for s in at_f)
            rows = {}
            for s in sorted((s for s in at_f if s["FocusDistance"] == far), key=lambda s: s["index"]):
                rows.setdefault(s["ApertureValue"], _flat(s["vignette"]))
            # LCP files store APEX values rounded (typically to 6 decimals): a shot within
            # APEX_TOLERANCE of a calibrated aperture uses that aperture (no flag).
            snapped = next((key for key in sorted(rows) if abs(key - av) <= APEX_TOLERANCE), av)
            values, outside = _interpolate_focal(rows, snapped)
            if outside:
                flags.add("vignettingOutsideCalibratedRange")
            by_focal[f] = values
        values, outside = _interpolate_focal(by_focal, focal)
        if outside:
            flags.add("vignettingOutsideCalibratedRange")
        resolved["vignetting"] = {"focal": values[0:2], "imageCenter": values[2:4], "model": "acm", "terms": values[5:8]}
    elif candidates:
        flags.add("noAperture")
    resolved["flags"] = sorted(flags)
    return resolved, {"calibAspect": aspect, "calibCrop": calib_crop}


def _camera_text(text):
    return " ".join((text or "").split()).lower()


def lcp_resolve_bytes(data, focal, f_number, image_crop, orientation=1, camera_make=None, camera_model=None):
    """The lensProfile `profile` and `resolved` for an LCP file's bytes, or {"error": reason}.
    Normative: resolved and profile.calibCrop/calibAspect. key/name/sourceVersion/mountRelation are
    this oracle's illustrative choices (the spec does not define them for LCPs)."""
    try:
        subs = parse_lcp(data)
    except LCPError as error:
        return {"error": str(error)}
    resolved, calibration = resolve_lcp(subs, focal, f_number, image_crop, orientation)
    digest = hashlib.sha256(data).hexdigest()
    first = subs[0]["props"]
    native = camera_make is not None and _camera_text(first.get("Make")) == _camera_text(camera_make) and \
        _camera_text(first.get("Model")) == _camera_text(camera_model)
    profile = dict(calibration, key=digest, mountRelation="native" if native else "otherMount",
                   name=first.get("LensPrettyName") or first.get("Lens") or "", source="userLCP", sourceVersion=digest)
    return {"profile": profile, "resolved": _round_tree(resolved, 12)}


def _round_tree(value, digits):
    if isinstance(value, float):
        rounded = round(value, digits)
        return 0.0 if rounded == 0 else rounded
    if isinstance(value, dict):
        return {k: _round_tree(v, digits) for k, v in value.items()}
    if isinstance(value, list):
        return [_round_tree(v, digits) for v in value]
    return value


# --- export comparisons ---------------------------------------------------------------------------

# The working space of the geometry node. The lens resample is a stage of DevelopGraph v3 and acts on the graph's working RGB,
# linear Rec. 2020 (docs/29-operator-specifications.md "Shared definitions": "Working RGB is linear Rec.2020 (extended)";
# docs/20-rendering-and-buffer-contracts.md; the S16 brief section 2, step 6: "Sample each channel at its own coordinate"; the
# S17 brief section 4). So each channel of the sample is a Rec. 2020 channel, not a channel of the sRGB export (ADR-129 item 5:
# resampling the export's sRGB channels mixes green into red). The matrices are derived here from the published chromaticities
# (ITU-R BT.709 and BT.2020 primaries, D65 white (0.3127, 0.3290)); no external value is shared with the app.
D65 = (0.3127, 0.3290)
BT709_PRIMARIES = ((0.64, 0.33), (0.30, 0.60), (0.15, 0.06))
BT2020_PRIMARIES = ((0.708, 0.292), (0.170, 0.797), (0.131, 0.046))


def _solve3(a, b):
    m = [list(row) + [b[i]] for i, row in enumerate(a)]
    for c in range(3):
        p = max(range(c, 3), key=lambda r: abs(m[r][c]))
        m[c], m[p] = m[p], m[c]
        for r in range(3):
            if r != c:
                f = m[r][c] / m[c][c]
                m[r] = [m[r][k] - f * m[c][k] for k in range(4)]
    return [m[i][3] / m[i][i] for i in range(3)]


def _inverse3(a):
    columns = [_solve3(a, [1.0 if i == j else 0.0 for i in range(3)]) for j in range(3)]
    return [[columns[j][i] for j in range(3)] for i in range(3)]


def _rgb_to_xyz(primaries, white):
    xyz = [[x / y for x, y in primaries], [1.0, 1.0, 1.0], [(1 - x - y) / y for x, y in primaries]]
    xw, yw = white
    scale = _solve3(xyz, [xw / yw, 1.0, (1 - xw - yw) / yw])
    return [[xyz[i][j] * scale[j] for j in range(3)] for i in range(3)]


def _matmul3(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)] for i in range(3)]


def mat_vec3(a, v):
    return [a[i][0] * v[0] + a[i][1] * v[1] + a[i][2] * v[2] for i in range(3)]


SRGB_TO_REC2020 = _matmul3(_inverse3(_rgb_to_xyz(BT2020_PRIMARIES, D65)), _rgb_to_xyz(BT709_PRIMARIES, D65))
REC2020_TO_SRGB = _inverse3(SRGB_TO_REC2020)


def compare_exports(off_path, on_path, profile, manual, orientation=None, samples=4000, tolerance=2):
    off, on = s16.Tiff16(off_path), s16.Tiff16(on_path)
    try:
        return compare_rasters(off, on, profile, manual, orientation, samples, tolerance)
    finally:
        off.close()
        on.close()


def compare_rasters(off, on, profile, manual, orientation=None, samples=4000, tolerance=2):
    """The Enable-off export (OFF) mapped through the lens recipe, against the Enable-on export (ON). `off`/`on` have
    width, height, orientation and texel(i, j) -> (r, g, b) 16-bit sRGB codes (s16.Tiff16).

    Per sample pixel q of ON: OFF's codes are decoded to linear sRGB, multiplied by the vignetting gain at their own centre,
    converted to linear Rec. 2020 (the graph's working space, see SRGB_TO_REC2020); Rec. 2020 channel c is sampled with
    Catmull-Rom at its own position (red x_R, green x_G, blue x_B); composed over linear white with the coverage of x_G;
    converted back to linear sRGB, clipped, encoded and rounded; compared with ON's codes (the largest channel difference
    must be <= `tolerance` codes).
    Excluded and counted (`excludedClipped`): a sample with ANY tap clipped, i.e. a code 0 or 65535 in any of the three
    channels of any of the 4 x 4 taps of any channel's position. The OFF export clipped there, so the working-space value
    can't be reconstructed, and the Rec. 2020 conversion mixes all three channels into each one.
    Samples with coverage strictly between 0 and 1 (the antialiased edge) are counted against a 64-code bound only; samples
    with coverage 0 must be white."""
    width, height = off.width, off.height
    lens = LensMap(profile, manual, width, height, orientation)
    report = {"sourceSize": [width, height], "outputSize": [on.width, on.height], "orientation": lens.orientation,
              "opaque": lens.opaque(), "orientationTags": [off.orientation, on.orientation],
              "resampleSpace": "linear Rec.2020", "clipRule": "any tap of any channel clipped (0 or 65535) -> excluded"}
    report["sizeMatches"] = [on.width, on.height] == [width, height] and on.orientation == 1 and off.orientation == 1
    if not report["sizeMatches"]:
        report["result"] = "FAIL"
        return report
    codes, working = {}, {}

    def code(i, j):
        if (i, j) not in codes:
            codes[(i, j)] = off.texel(i, j)
        return codes[(i, j)]

    def rec2020(i, j):
        if (i, j) not in working:
            g = lens.gain((i + 0.5, j + 0.5))
            working[(i, j)] = mat_vec3(SRGB_TO_REC2020, [s16.srgb_decode(c / 65535) * g for c in code(i, j)])
        return working[(i, j)]

    def tap_clipped(point):
        bx, by = math.floor(point[0] - 0.5), math.floor(point[1] - 0.5)
        for j in range(-1, 3):
            for i in range(-1, 3):
                if any(c in (0, 65535) for c in code(min(max(bx + i, 0), width - 1), min(max(by + j, 0), height - 1))):
                    return True
        return False

    step = max(1, int(math.sqrt(width * height / max(1, samples))))
    points = [(x, y) for y in range(step // 2, height, step) for x in range(step // 2, width, step)]
    points += [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)]
    worst, over, compared, clipped, edge, edge_over, fill_checked, fill_wrong = 0, 0, 0, 0, 0, 0, 0, 0
    worst_sample = None
    for x, y in points:
        positions = lens.positions(x + 0.5, y + 0.5)
        a = lens.alpha_at(x + 0.5, y + 0.5, positions[1])
        actual = on.texel(x, y)
        if a == 0.0:
            fill_checked += 1
            fill_wrong += actual != (65535, 65535, 65535)
            continue
        if any(tap_clipped(point) for point in positions):
            clipped += 1
            continue
        wide = [a * s16.sample(lambda i, j, c=channel: (rec2020(i, j)[c],), width, height, point[0], point[1])[0] + (1 - a)
                for channel, point in enumerate(positions)]
        expected = [round(s16.srgb_encode(v) * 65535) for v in mat_vec3(REC2020_TO_SRGB, wide)]
        difference = max(abs(e - c) for e, c in zip(expected, actual))
        if a < 1.0:
            edge += 1
            edge_over += difference > 64
            continue
        compared += 1
        if difference > worst:
            worst, worst_sample = difference, {"pixel": [x, y], "expected": expected, "actual": list(actual)}
        over += difference > tolerance
    report.update({"samples": len(points), "compared": compared, "worstCodeDifference": worst, "worstSample": worst_sample,
                   "overTolerance": over, "toleranceCodes": tolerance, "excludedClipped": clipped, "edgeSamples": edge,
                   "edgeOver64": edge_over, "fillSamples": fill_checked, "fillNotWhite": fill_wrong})
    report["result"] = "PASS" if compared > 0 and over == 0 and fill_wrong == 0 else "FAIL"
    return report


def corner_gain(off_path, on_path, profile, manual, orientation=None, patch=64, limit_ev=0.02, dark_code=64):
    """Vignetting only: median per-pixel EV error log2(on/off) - log2(predicted gain) over 64 x 64
    patches. Pixels with a clipped code (0 or 65535, either file) or an OFF code below `dark_code`
    are dropped and counted; a patch keeping fewer than half its samples is excluded and counted."""
    off, on = s16.Tiff16(off_path), s16.Tiff16(on_path)
    try:
        width, height = off.width, off.height
        lens = LensMap(profile, manual, width, height, orientation)
        if lens.use_distortion or lens.use_tca or lens.manual_k != 0:
            raise UsageError("corner-gain needs distortion and TCA scales 0 (or absent) and manual distortion 0")
        if [on.width, on.height] != [width, height]:
            return {"result": "FAIL", "reason": "size mismatch"}
        p = min(patch, width // 2, height // 2)
        origins = {"topLeft": (0, 0), "topRight": (width - p, 0), "bottomLeft": (0, height - p),
                   "bottomRight": (width - p, height - p), "top": ((width - p) // 2, 0), "bottom": ((width - p) // 2, height - p),
                   "left": (0, (height - p) // 2), "right": (width - p, (height - p) // 2),
                   "center": ((width - p) // 2, (height - p) // 2)}
        patches, failures, excluded = {}, 0, 0
        for name, (x0, y0) in origins.items():
            errors, dropped = [], 0
            for y in range(y0, y0 + p):
                for x in range(x0, x0 + p):
                    a, b = off.texel(x, y), on.texel(x, y)
                    g = lens.gain((x + 0.5, y + 0.5))
                    for ca, cb in zip(a, b):
                        if ca in (0, 65535) or cb in (0, 65535) or ca < dark_code:
                            dropped += 1
                            continue
                        errors.append(math.log2(s16.srgb_decode(cb / 65535) / s16.srgb_decode(ca / 65535)) - math.log2(g))
            predicted = math.log2(lens.gain((x0 + p / 2, y0 + p / 2)))
            entry = {"origin": [x0, y0], "predictedEVAtPatchCenter": predicted, "samples": len(errors), "dropped": dropped}
            if len(errors) < p * p * 3 / 2:
                entry["result"] = "EXCLUDED"
                excluded += 1
            else:
                median = statistics.median(errors)
                entry["medianEVError"] = median
                entry["result"] = "PASS" if abs(median) <= limit_ev else "FAIL"
                failures += entry["result"] == "FAIL"
            patches[name] = entry
        compared = len(patches) - excluded
        return {"patches": patches, "patchSize": p, "limitEV": limit_ev, "excludedPatches": excluded, "comparedPatches": compared,
                "result": "PASS" if compared > 0 and failures == 0 else "FAIL"}
    finally:
        off.close()
        on.close()


# --- fixtures --------------------------------------------------------------------------------------

def lensfun_params(name, *, calib_crop, calib_aspect, real_focal, image_crop, orientation=1, center=(0.0, 0.0),
                   distortion=None, tca=None, vignetting=None, scales=(100, 100, 100), source="lensfun", f_number=5.6,
                   focal=None, flags=()):
    return {"enable": True,
            "profile": {"calibAspect": calib_aspect, "calibCrop": calib_crop, "key": "Synthetic|" + name,
                        "mountRelation": "native", "name": name, "source": source, "sourceVersion": "synthetic-1"},
            "resolved": {"center": list(center), "distortion": distortion, "flags": sorted(flags), "imageCrop": image_crop,
                         "orientation": orientation, "realFocal": real_focal, "tca": tca, "vignetting": vignetting},
            "scales": {"distortion": scales[0], "tca": scales[1], "vignetting": scales[2]},
            "selection": {"mode": "auto", "ruleID": None},
            "shot": {"apertureSource": "exif", "distanceM": None, "fNumber": f_number,
                     "focalMM": focal if focal is not None else real_focal, "focalSource": "exif"}}


PTLENS_40 = {"model": "ptlens", "terms": [-0.003, 0.02, -0.001]}
TCA_POLY3 = {"model": "poly3", "terms": [1.0002, 0.9998, 0.0003, -0.0002, -0.0001, 0.0002]}
PA = {"model": "pa", "terms": [-0.8, 0.3, -0.1]}
ACM_DIST = {"focal": [1.7, 1.7], "imageCenter": [0.502, 0.497], "model": "acm", "terms": [-0.12, 0.15, -0.07, 0.0004, -0.0003]}
ACM_TCA = {"blue": {"focal": [1.7, 1.7], "imageCenter": [0.502, 0.497], "scale": 0.9995, "terms": [-0.0006, 0.0015, -0.0008, -0.0001, 0.00005]},
           "model": "acm",
           "red": {"focal": [1.7, 1.7], "imageCenter": [0.502, 0.497], "scale": 1.0004, "terms": [0.0008, -0.002, 0.001, 0.0001, -0.0001]}}
ACM_VIG = {"focal": [1.7, 1.7], "imageCenter": [0.501, 0.498], "model": "acm", "terms": [-0.9, 0.35, -0.08]}


def _acm_params(name, orientation=1, distortion=ACM_DIST, tca=ACM_TCA, vignetting=ACM_VIG, scales=(100, 100, 100)):
    p = lensfun_params(name, calib_crop=1.5, calib_aspect=1.5, real_focal=40, image_crop=1.613, orientation=orientation,
                       distortion=distortion, tca=tca, vignetting=vignetting, scales=scales, source="userLCP", f_number=2.8)
    p["profile"]["mountRelation"] = "otherMount"
    return p


def _combo(name, orientation, scales=(100, 100, 100), center=(0.1, -0.05)):
    return lensfun_params(name, calib_crop=1.6, calib_aspect=1.5, real_focal=40, image_crop=1.613, orientation=orientation,
                          center=center, distortion=PTLENS_40, tca=TCA_POLY3, vignetting=PA, scales=scales)


def _manual(distortion=0, amount=0, midpoint=50):
    return {"distortion": distortion, "vignetting": {"amount": amount, "midpoint": midpoint}}


def fixture_cases():
    """(id, width, height, orientation, profile, manual, crop) — S-frame sizes."""
    r7, r7p = (6960, 4640), (4640, 6960)
    cases = [
        ("ptlens-40mm-r7", *r7, 1, lensfun_params("17-40-like ptlens", calib_crop=1.6, calib_aspect=1.5, real_focal=40,
                                                   image_crop=1.613, distortion=PTLENS_40), None, None),
        ("poly3-r7", *r7, 1, lensfun_params("poly3 18mm", calib_crop=1.534, calib_aspect=1.5, real_focal=18, image_crop=1.613,
                                             distortion={"model": "poly3", "terms": [-0.015]}), None, None),
        ("poly5-6000x4000", 6000, 4000, 1, lensfun_params("poly5 24mm", calib_crop=1.5, calib_aspect=1.5, real_focal=24,
                                                           image_crop=1.5, distortion={"model": "poly5", "terms": [-0.04, 0.008]}),
         None, None),
        ("tca-linear", *r7, 1, lensfun_params("tca linear", calib_crop=1.6, calib_aspect=1.5, real_focal=30, image_crop=1.613,
                                               distortion={"model": "poly3", "terms": [-0.01]},
                                               tca={"model": "linear", "terms": [1.0004, 0.9997]}), None, None),
        ("tca-poly3", *r7, 1, lensfun_params("tca poly3", calib_crop=1.6, calib_aspect=1.5, real_focal=40, image_crop=1.613,
                                              distortion=PTLENS_40, tca=TCA_POLY3), None, None),
        ("pa-vignetting", *r7, 1, lensfun_params("pa", calib_crop=1.6, calib_aspect=1.5, real_focal=40, image_crop=1.613,
                                                  vignetting=PA), None, None),
        ("pa-clamp-center", *r7, 1, lensfun_params("pa clamp", calib_crop=1.6, calib_aspect=1.5, real_focal=40, image_crop=1.613,
                                                    center=(0.1, -0.05), vignetting=PA), None, None),
        ("acm-r7-k", *r7, 1, _acm_params("synthetic acm"), None, None),
        ("acm-r7-o6", *r7p, 6, _acm_params("synthetic acm portrait", orientation=6), None, None),
        ("acm-tca-only", *r7, 1, _acm_params("synthetic acm tca only", distortion=None, vignetting=None), None, None),
        ("manual-distortion+100", *r7, 1, None, _manual(distortion=100), None),
        ("manual-distortion-100", *r7, 1, None, _manual(distortion=-100), None),
    ]
    for amount in (100, -100):
        for midpoint in (0, 50, 100):
            cases.append((f"manual-vignetting{amount:+d}-m{midpoint}", *r7, 1, None, _manual(amount=amount, midpoint=midpoint), None))
    for scale in (0, 50, 100, 200):
        cases.append((f"scales-{scale}", *r7, 1, _combo(f"scales {scale}", 1, (scale, scale, scale), (0.0, 0.0)), None, None))
    for orientation in (1, 6, 8, 3):
        size = r7p if orientation >= 5 else r7
        cases.append((f"orientation-{orientation}-center", *size, orientation, _combo(f"orientation {orientation}", orientation),
                      _manual(distortion=30, amount=40, midpoint=30), None))
    cases.append(("crop-straighten-lens", *r7, 1, _combo("crop", 1, center=(0.0, 0.0)), _manual(distortion=-20),
                  {"angle": 2.5, "left": 0.05, "right": 0.93, "top": 0.06, "bottom": 0.94, "quarterTurns": 1}))
    cases.append(("small-40x30", 40, 30, 1, lensfun_params("small", calib_crop=1.5, calib_aspect=1.5, real_focal=20, image_crop=1.5,
                                                          distortion={"model": "ptlens", "terms": [0.01, -0.03, 0.02]},
                                                          tca={"model": "linear", "terms": [1.004, 0.997]}, vignetting=PA),
                  _manual(distortion=10, amount=-30, midpoint=60), None))
    return cases


def _r(value):
    v = round(value, 9)
    return 0.0 if v == 0 else v


def _pt(p):
    return [_r(p[0]), _r(p[1])]


def _case_points(w, h):
    return [(0.5, 0.5), (w - 0.5, 0.5), (0.5, h - 0.5), (w - 0.5, h - 0.5), (w / 2, h / 2), (w / 2, 0.5), (0.5, h / 2),
            (round(w * 0.3) + 0.25, round(h * 0.7) + 0.75)]


def raster_source(width=24, height=16):
    return [((7 * x + 3 * y + 11 * c) % 17) / 16 for y in range(height) for x in range(width) for c in range(3)]


def raster_cases():
    tca = lensfun_params("raster tca", calib_crop=1.5, calib_aspect=1.5, real_focal=20, image_crop=1.5,
                         distortion={"model": "ptlens", "terms": [0.01, -0.03, 0.02]},
                         tca={"model": "linear", "terms": [1.08, 0.93]}, vignetting={"model": "pa", "terms": [-0.5, 0.0, 0.0]})
    acm = _acm_params("raster acm", orientation=8)
    return [("raster-tca", 24, 16, 1, tca, None, None),
            ("raster-acm-o8", 16, 24, 8, acm, _manual(distortion=50, amount=30, midpoint=50), None)]


def fixture_document():
    cases_out, round_trips, gain_maps = [], [], []
    trip_ids = {"ptlens-40mm-r7", "acm-r7-k", "manual-distortion-100", "orientation-6-center", "crop-straighten-lens",
                "small-40x30", "poly5-6000x4000"}
    gain_ids = {"pa-vignetting", "pa-clamp-center", "acm-r7-k", "acm-r7-o6", "orientation-6-center", "small-40x30",
                "scales-200"} | {c[0] for c in fixture_cases() if c[0].startswith("manual-vignetting")}
    for cid, w, h, o, profile, manual, crop in fixture_cases():
        lens = LensMap(profile, manual, w, h, o, crop)
        w_o, h_o = lens.output_size
        points = []
        for qx, qy in _case_points(w_o, h_o):
            red, green, blue = lens.positions(qx, qy)
            points.append({"p": _pt((qx, qy)), "red": _pt(red), "green": _pt(green), "blue": _pt(blue),
                           "gainAtGreen": _r(lens.gain(green)), "alpha": _r(lens.alpha_at(qx, qy, green))})
        cases_out.append({"id": cid, "width": w, "height": h, "orientation": o, "profile": profile, "manual": manual,
                          "crop": crop, "points": points, "opaque": lens.opaque(), "outputSize": [w_o, h_o]})
        if cid in trip_ids:
            for fx, fy in ((0.37, 0.41), (0.5, 0.5), (0.83, 0.22), (0.12, 0.9), (0.66, 0.71)):
                q = (fx * w_o, fy * h_o)
                source = lens.positions(*q)[1]
                round_trips.append({"case": cid, "source": _pt(source), "output": _pt(q)})
        if cid in gain_ids:
            grid = []
            for j in range(7):
                for i in range(9):
                    p = (0.5 + (w - 1) * i / 8, 0.5 + (h - 1) * j / 6)
                    grid.append({"p": _pt(p), "profile": _r(lens.profile_gain(p)), "manual": _r(lens.manual_gain(p)),
                                 "total": _r(lens.gain(p))})
            gain_maps.append({"case": cid, "grid": grid})
    rasters = []
    for cid, w, h, o, profile, manual, crop in raster_cases():
        lens = LensMap(profile, manual, w, h, o, crop)
        pixels = render_raster(raster_source(w, h), w, h, lens)
        rasters.append({"id": cid, "width": w, "height": h, "orientation": o, "profile": profile, "manual": manual, "crop": crop,
                        "outputSize": list(lens.output_size), "opaque": lens.opaque(),
                        "source": "value(x, y, c) = ((7x + 3y + 11c) mod 17) / 16, linear, row-major RGB",
                        "pixels": [[_r(v) for v in px] for px in pixels]})
    return {"schemaVersion": 1, "generator": "Tests/IndependentVerifier/s17_oracle.py fixtures",
            "notes": "Project-made synthetic terms (MIT). Points are S-frame continuous coordinates; color is the node's "
                     "unpremultiplied RGB before the compose over white; values rounded to 1e-9.",
            "cases": cases_out, "roundTrip": round_trips, "raster": rasters, "gainMaps": gain_maps}


def fixture_text():
    return json.dumps(fixture_document(), indent=1, sort_keys=True) + "\n"


# --- selftest ----------------------------------------------------------------------------------------

def _record(results, identifier, status, detail=None):
    results.append({"id": identifier, "result": status, "detail": detail})


def c1_vectors(db_dir, results):
    if not db_dir or not os.path.isdir(db_dir):
        for name in ("C-1 17-40 at 40 mm corner", "C-1 RF100-400 at 100 mm corner shift", "C-1 RF100-400 R-G", "C-1 RF100-400 B-G",
                     "C-1 RF100-400 devignetting EV"):
            _record(results, name, "NOT RUN", f"Lensfun database not found ({db_dir!r}); pass --db or set TR_LENS_DATABASE")
        return
    db = lensdb.load_database(db_dir)

    def params_for(lens, focal, f_number):
        distortion = lensdb.interpolate_distortion(lens, focal)
        tca = lensdb.interpolate_tca(lens, focal)
        vignetting = lensdb.interpolate_vignetting(lens, focal, f_number, 1000)
        resolved_d = None
        if distortion:
            count = {"ptlens": 3, "poly3": 1, "poly5": 2}[distortion["model"]]
            resolved_d = {"model": distortion["model"], "terms": distortion["terms"][:count]}
        resolved_t = None
        if tca:
            resolved_t = {"model": tca["model"], "terms": tca["terms"][:2 if tca["model"] == "linear" else 6]}
        resolved_v = {"model": "pa", "terms": vignetting["terms"]} if vignetting else None
        return lensfun_params(lens["models"][0], calib_crop=lens["crop"], calib_aspect=lens["aspect"],
                              real_focal=distortion["real"] if distortion else focal, image_crop=1.613, center=lens["center"],
                              distortion=resolved_d, tca=resolved_t, vignetting=resolved_v, f_number=f_number, focal=focal)

    sigma = lensdb.find_lens(db, "Sigma 17-40mm F1.8 DC | Art 025")
    if sigma is None:
        _record(results, "C-1 17-40 at 40 mm corner", "FAIL", "lens missing from the database")
    else:
        # The C-1 vectors are the model formulas: evaluated without the frame fill (fill=False).
        lens = LensMap(params_for(sigma, 40, 5.6), None, 6960, 4640, 1, fill=False)
        green = lens.positions(0.5, 0.5)[1]
        index = (green[0] - 0.5, green[1] - 0.5)
        ok = abs(index[0] + 200.366) <= 1e-3 and abs(index[1] + 133.568) <= 1e-3
        _record(results, "C-1 17-40 at 40 mm corner", "PASS" if ok else "FAIL",
                {"sourceIndex": index, "expected": [-200.366, -133.568], "continuous": green})
    rf = lensdb.find_lens(db, "Canon RF 100-400mm F5.6-8 IS USM")
    if rf is None:
        for name in ("C-1 RF100-400 at 100 mm corner shift", "C-1 RF100-400 R-G", "C-1 RF100-400 B-G", "C-1 RF100-400 devignetting EV"):
            _record(results, name, "FAIL", "lens missing from the database")
        return
    lens = LensMap(params_for(rf, 100, 5.6), None, 6960, 4640, 1, fill=False)
    red, green, blue = lens.positions(0.5, 0.5)
    shift = (green[0] - 0.5, green[1] - 0.5)
    rg, bg = (red[0] - green[0], red[1] - green[1]), (blue[0] - green[0], blue[1] - green[1])

    def pair(name, value, expected):
        ok = abs(value[0] - expected[0]) <= 1e-3 and abs(value[1] - expected[1]) <= 1e-3
        _record(results, name, "PASS" if ok else "FAIL", {"value": value, "expected": expected})
    pair("C-1 RF100-400 at 100 mm corner shift", shift, (-31.187, -20.790))
    pair("C-1 RF100-400 R-G", rg, (-0.573, -0.382))
    pair("C-1 RF100-400 B-G", bg, (0.308, 0.205))
    ev = math.log2(lens.gain((0.5, 0.5)))
    radius = lens.model.vignette_radius(lens.to_sensor((0.5, 0.5)))
    # The brief prints 0.330 (three decimals) with a 1e-4 EV tolerance; a three-decimal value only
    # determines the true value to +-5e-4, so the check is |ev - 0.330| <= 5e-4 (reported exactly).
    _record(results, "C-1 RF100-400 devignetting EV", "PASS" if abs(ev - 0.330) <= 5e-4 else "FAIL",
            {"ev": ev, "expected": 0.330, "differenceEV": ev - 0.330, "paRadiusAtCorner": radius,
             "note": "evaluated at the source pixel center (0.5, 0.5); the brief's 1e-4 EV tolerance is finer than its printed precision"})
    # Frame fill (B2-A lease 9: a thin white margin on RF 100-400 photos): both kit pincushion corrections leave the frame
    # uncovered without the fill and are opaque with it; the fill is the smallest covering zoom (the corner is binding).
    fills = {}
    for name, lens_entry, focal in (("RF100-400 at 100 mm", rf, 100), ("17-40 at 40 mm", sigma, 40)):
        if lens_entry is None:
            continue
        params = params_for(lens_entry, focal, 5.6)
        bare, filled = LensMap(params, None, 6960, 4640, 1, fill=False), LensMap(params, None, 6960, 4640, 1)
        points = filled._frame_boundary()
        nearest = min(min(g[0], 6960 - g[0], g[1], 4640 - g[1]) for g in (filled.positions(*q)[1] for q in points))
        fills[name] = {"fill": filled.fill, "opaqueWithout": bare.opaque(), "opaqueWith": filled.opaque(), "nearestPx": nearest,
                       "coversJustBelow": filled._fill_covers(filled.fill - 1e-9, points)}
    ok = bool(fills) and all(f["fill"] > 1 and not f["opaqueWithout"] and f["opaqueWith"] and not f["coversJustBelow"]
                             and 0.5 + FILL_MARGIN <= f["nearestPx"] <= 0.5 + FILL_MARGIN + 1e-6 for f in fills.values())
    _record(results, "frame fill: the kit pincushion corrections are zoomed to the smallest covering factor", "PASS" if ok else "FAIL", fills)


def selftest(db_dir, require_db=False):
    results = []
    c1_vectors(db_dir, results)

    # (o) the continuous orientation formulas against s16's grid definitions of the 8 EXIF orientations.
    ws, hs = 5, 3
    grid = [[(x, y) for x in range(ws)] for y in range(hs)]
    bad = []
    for o in range(1, 9):
        shown = s16.apply_exif(grid, o)
        for Y, row in enumerate(shown):
            for X, (x, y) in enumerate(row):
                if sensor_to_display(x + 0.5, y + 0.5, ws, hs, o) != (X + 0.5, Y + 0.5):
                    bad.append((o, X, Y))
                if display_to_sensor(X + 0.5, Y + 0.5, ws, hs, o) != (x + 0.5, y + 0.5):
                    bad.append((o, X, Y, "inverse"))
    _record(results, "orientation formulas vs EXIF grid (8 orientations)", "PASS" if not bad else "FAIL", bad[:8])

    # (b) round trip on a grid for every model, orientations 1/3/6/8 with a nonzero center.
    models = {
        "ptlens": dict(distortion=PTLENS_40),
        "poly3": dict(distortion={"model": "poly3", "terms": [-0.015]}),
        "poly5": dict(distortion={"model": "poly5", "terms": [-0.04, 0.008]}),
        "tca-linear": dict(distortion={"model": "poly3", "terms": [-0.01]}, tca={"model": "linear", "terms": [1.0004, 0.9997]}),
        "tca-poly3": dict(distortion=PTLENS_40, tca=TCA_POLY3),
    }
    worst, worst_case, iterations = 0.0, None, 0
    for o in (1, 3, 6, 8):
        w, h = (4640, 6960) if o >= 5 else (6960, 4640)
        variants = [(name, lensfun_params(name, calib_crop=1.6, calib_aspect=1.5, real_focal=40, image_crop=1.613, orientation=o,
                                          center=(0.1, -0.05), **kw), None) for name, kw in models.items()]
        variants.append(("acm", _acm_params("acm", orientation=o), None))
        variants.append(("acm-tca-only", _acm_params("acm", orientation=o, distortion=None), None))
        variants += [("manual+100", None, _manual(distortion=100)), ("manual-100", None, _manual(distortion=-100)),
                     ("ptlens+manual", lensfun_params("m", calib_crop=1.6, calib_aspect=1.5, real_focal=40, image_crop=1.613,
                                                      orientation=o, center=(0.1, -0.05), distortion=PTLENS_40), _manual(distortion=-60))]
        for name, profile, manual in variants:
            lens = LensMap(profile, manual, w, h, o)
            for i in range(9):
                for j in range(7):
                    q = (w * (i + 0.5) / 9, h * (j + 0.5) / 7)
                    s = lens.positions(*q)[1]
                    back, n = lens.forward(*s)
                    iterations = max(iterations, n)
                    error = math.hypot(back[0] - q[0], back[1] - q[1])
                    if error > worst:
                        worst, worst_case = error, (name, o, q)
    lens = LensMap(_combo("crop", 1, center=(0.0, 0.0)), _manual(distortion=-20), 6960, 4640, 1,
                   {"angle": 2.5, "left": 0.05, "right": 0.93, "top": 0.06, "bottom": 0.94, "quarterTurns": 1})
    for i in range(9):
        for j in range(7):
            q = (lens.output_size[0] * (i + 0.5) / 9, lens.output_size[1] * (j + 0.5) / 7)
            back, n = lens.forward(*lens.positions(*q)[1])
            iterations = max(iterations, n)
            error = math.hypot(back[0] - q[0], back[1] - q[1])
            if error > worst:
                worst, worst_case = error, ("crop-straighten-lens", 1, q)
    _record(results, "C-3 round trip <= 0.05 px (all models, orientations 1/3/6/8, crop)",
            "PASS" if worst <= ROUND_TRIP_LIMIT and iterations < NEWTON_ITERATIONS else "FAIL",
            {"worstPx": worst, "worstCase": worst_case, "maxIterations": iterations})

    # (c) strengths.
    identity_bad = 0
    for o in (1, 6):
        w, h = (4640, 6960) if o >= 5 else (6960, 4640)
        for profile in (_combo("zero", o, (0, 0, 0)), _acm_params("zero", orientation=o, scales=(0, 0, 0))):
            lens = LensMap(profile, None, w, h, o)
            for q in _case_points(w, h):
                red, green, blue = lens.positions(*q)
                identity_bad += not (red == green == blue == q and lens.gain(q) == 1.0)
    _record(results, "C-4 scale 0 is the identity map and gain 1", "PASS" if identity_bad == 0 else "FAIL", {"mismatches": identity_bad})
    monotone = {}
    for label, factory in (("lensfun", lambda s: _combo("s", 1, (s, s, s))), ("acm", lambda s: _acm_params("s", scales=(s, s, s)))):
        displacement, separation, ev = [], [], []
        for scale in (0, 50, 100, 200):
            lens = LensMap(factory(scale), None, 6960, 4640, 1)
            red, green, blue = lens.positions(0.5, 0.5)
            displacement.append(math.hypot(green[0] - 0.5, green[1] - 0.5))
            separation.append(math.hypot(red[0] - blue[0], red[1] - blue[1]))
            ev.append(abs(math.log2(lens.gain((0.5, 0.5)))))
        monotone[label] = {"cornerDisplacement": displacement, "redBlueSeparation": separation, "absCornerEV": ev}
    strictly = all(all(b > a for a, b in zip(v, v[1:])) for m in monotone.values() for v in m.values())
    _record(results, "C-4 monotone corner changes for scales 0/50/100/200", "PASS" if strictly else "FAIL", monotone)
    # Displacement blend equals the radial-factor blend 1 + sigma (f - 1) (radial models).
    lens50 = LensMap(_combo("s", 1, (50, 100, 100), (0.0, 0.0)), None, 6960, 4640, 1, fill=False)
    lens100 = LensMap(_combo("s", 1, (100, 100, 100), (0.0, 0.0)), None, 6960, 4640, 1, fill=False)
    g50, g100 = lens50.positions(0.5, 0.5)[1], lens100.positions(0.5, 0.5)[1]
    blend_error = math.hypot(g50[0] - (0.5 + 0.5 * (g100[0] - 0.5)), g50[1] - (0.5 + 0.5 * (g100[1] - 0.5)))
    _record(results, "C-4 displacement blend at scale 50", "PASS" if blend_error < 1e-9 else "FAIL", {"errorPx": blend_error})
    # Frame fill on the synthetic models (orientations 1 and 6, centre offset, amounts 50/100/200): z = 1 exactly when the
    # unfilled profile part already covers the frame; otherwise z > 1, the filled map covers it and z - 1e-9 does not; the
    # manual distortion is not part of the fill (a manual-only map is never zoomed).
    fill_bad, fill_seen = [], {"one": 0, "zoomed": 0}
    for o in (1, 6):
        w, h = (4640, 6960) if o >= 5 else (6960, 4640)
        candidates = [(name, scale, lensfun_params(name, calib_crop=1.6, calib_aspect=1.5, real_focal=40, image_crop=1.613, orientation=o,
                                                   center=(0.1, -0.05), scales=(scale, 100, 100), **kw))
                      for name, kw in models.items() for scale in (50, 100, 200)]
        candidates += [("acm", scale, _acm_params("acm", orientation=o, scales=(scale, 100, 100))) for scale in (50, 100, 200)]
        candidates += [("acm-pincushion", scale, _acm_params("acm", orientation=o, scales=(scale, 100, 100),
                                                             distortion=dict(ACM_DIST, terms=[0.05, 0.02, 0.0, 0.0004, -0.0003])))
                       for scale in (50, 100, 200)]
        for name, scale, params in candidates:
            lens = LensMap(params, None, w, h, o)
            points = lens._frame_boundary()
            covered_bare = lens._fill_covers(1.0, points)
            if covered_bare and name.startswith("acm"):
                # A2: an LCP correction that covers is zoomed out to the smallest covering z (< 1).
                fill_seen["shrunk"] = fill_seen.get("shrunk", 0) + 1
                if not (FILL_MIN <= lens.fill < 1 and lens._fill_covers(lens.fill, points)
                        and (lens.fill == FILL_MIN or not lens._fill_covers(lens.fill - 1e-9, points)) and lens.opaque()):
                    fill_bad.append((name, o, scale, "acm not zoomed out to the smallest covering z", lens.fill))
            elif covered_bare:
                fill_seen["one"] += 1
                if lens.fill != 1.0:
                    fill_bad.append((name, o, scale, "zoomed although covered"))
            else:
                fill_seen["zoomed"] += 1
                if not (lens.fill > 1 and lens._fill_covers(lens.fill, points) and not lens._fill_covers(lens.fill - 1e-9, points)
                        and lens.opaque()):
                    fill_bad.append((name, o, scale, lens.fill))
        manual_only = LensMap(None, _manual(distortion=-100), w, h, o)
        if manual_only.fill != 1.0 or manual_only.opaque():
            fill_bad.append(("manual-100", o, "the manual distortion keeps the white fill"))
    _record(results, "frame fill: z = 1 when a Lensfun profile covers the frame, an LCP is zoomed out to the smallest covering z, "
            "else the smallest covering z >= 1; manual not filled",
            "PASS" if not fill_bad and fill_seen["one"] and fill_seen["zoomed"] and fill_seen.get("shrunk") else "FAIL",
            {"bad": fill_bad[:8], "seen": fill_seen})

    # C-5: the pa radius beyond 1 is clamped (gain constant beyond it).
    lens = LensMap(lensfun_params("clamp", calib_crop=1.6, calib_aspect=1.5, real_focal=40, image_crop=1.613, center=(0.1, -0.05),
                                  vignetting=PA), None, 6960, 4640, 1)
    corner = (0.5, 4639.5)
    radius = lens.model.vignette_radius(lens.to_sensor(corner))
    k1, k2, k3 = PA["terms"]
    expected_gain = 1 / (1 + k1 + k2 + k3)
    _record(results, "C-5 pa vignetting not evaluated beyond r = 1", "PASS" if radius > 1 and abs(lens.gain(corner) - expected_gain) < 1e-12 else "FAIL",
            {"radius": radius, "gain": lens.gain(corner), "gainAtR1": expected_gain})

    # (d) portrait (o = 6, center (0.1, -0.05)) equals the landscape evaluation transported by the orientation.
    worst_d = 0.0
    for o in range(2, 9):
        landscape = LensMap(_combo("l", 1), _manual(distortion=30, amount=40, midpoint=30), 6960, 4640, 1)
        w, h = (4640, 6960) if o >= 5 else (6960, 4640)
        oriented = LensMap(_combo("p", o), _manual(distortion=30, amount=40, midpoint=30), w, h, o)
        # The transport is the affine map derived from s16's EXIF grid definitions on a small frame
        # (_affine_from_grid): an independent derivation of the continuous orientation map.
        for i in range(7):
            for j in range(5):
                q = (w * (i + 0.5) / 7, h * (j + 0.5) / 5)
                sensor_q = _grid_transport_to_sensor(q, o, 6960, 4640)
                l_red, l_green, l_blue = landscape.positions(*sensor_q)
                p_red, p_green, p_blue = oriented.positions(*q)
                for a, b in ((p_red, l_red), (p_green, l_green), (p_blue, l_blue)):
                    t = _grid_transport_to_display(b, o, 6960, 4640)
                    worst_d = max(worst_d, math.hypot(a[0] - t[0], a[1] - t[1]))
                gain_diff = abs(oriented.gain(p_green) - landscape.gain(l_green))
                worst_d = max(worst_d, gain_diff * 1e3)
    _record(results, "orientation equivariance (o = 2...8, center (0.1, -0.05), with manual)", "PASS" if worst_d < 1e-6 else "FAIL",
            {"worstPx": worst_d})
    # Mismatched orientation is refused.
    try:
        LensMap(_combo("x", 6), None, 4640, 6960, 1)
        _record(results, "orientation mismatch refused", "FAIL")
    except UsageError:
        _record(results, "orientation mismatch refused", "PASS")

    failed = [r for r in results if r["result"] == "FAIL"]
    not_run = [r for r in results if r["result"] == "NOT RUN"]
    overall = "FAIL" if failed else ("INCOMPLETE" if not_run else "PASS")
    report = {"tool": "Tests/IndependentVerifier/s17_oracle.py", "check": "selftest", "databaseFound": bool(db_dir and os.path.isdir(db_dir)),
              "assertions": results, "result": overall}
    return report, (1 if failed or (require_db and not_run) else 0)


def _affine_from_grid(o, ws, hs):
    """The display-from-sensor affine map derived from s16.apply_exif on a 3 x 2 grid, scaled to
    (ws, hs): pixel centers of the small grid give the linear part and the flips."""
    gw, gh = 3, 2
    shown = s16.apply_exif([[(x, y) for x in range(gw)] for y in range(gh)], o)
    where = {cell: (X, Y) for Y, row in enumerate(shown) for X, cell in enumerate(row)}
    (x0, y0), (x1, y1), (x2, y2) = where[(0, 0)], where[(1, 0)], where[(0, 1)]
    ax, ay = x1 - x0, y1 - y0  # display step per sensor x step
    bx, by = x2 - x0, y2 - y0  # per sensor y step
    disp_w, disp_h = (gw, gh) if len(shown[0]) == gw else (gh, gw)
    big_w, big_h = (ws, hs) if disp_w == gw else (hs, ws)
    # Continuous: sensor pixel center (0.5, 0.5) goes to the center of display cell (x0, y0) after scaling
    # each display axis that is reversed.
    def to_display(px, py):
        X = (px - 0.5) * ax + (py - 0.5) * bx
        Y = (px - 0.5) * ay + (py - 0.5) * by
        X += 0.5 if x0 == 0 else big_w - 0.5
        Y += 0.5 if y0 == 0 else big_h - 0.5
        return X, Y
    return to_display


def _grid_transport_to_display(p, o, ws, hs):
    return _affine_from_grid(o, ws, hs)(*p)


def _grid_transport_to_sensor(q, o, ws, hs):
    f = _affine_from_grid(o, ws, hs)
    (ox, oy), (ux, uy), (vx, vy) = f(0, 0), f(1, 0), f(0, 1)
    ax, ay, bx, by = ux - ox, uy - oy, vx - ox, vy - oy
    det = ax * by - bx * ay
    dx, dy = q[0] - ox, q[1] - oy
    return (by * dx - bx * dy) / det, (-ay * dx + ax * dy) / det


# --- command line -------------------------------------------------------------------------------------

def _json_arg(text, name):
    if text is None:
        return None
    try:
        return json.loads(text)
    except json.JSONDecodeError as error:
        raise UsageError(f"--{name} is not JSON: {error}")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["selftest", "map", "lcp-resolve", "compare", "corner-gain", "fixtures"])
    parser.add_argument("--db", default=os.environ.get("TR_LENS_DATABASE") or LAB_DB)
    parser.add_argument("--require-db", action="store_true")
    parser.add_argument("--profile")
    parser.add_argument("--manual")
    parser.add_argument("--crop")
    parser.add_argument("--width", type=int)
    parser.add_argument("--height", type=int)
    parser.add_argument("--orientation", type=int)
    parser.add_argument("--points")
    parser.add_argument("--lcp")
    parser.add_argument("--focal", type=float)
    parser.add_argument("--aperture", type=float)
    parser.add_argument("--image-crop", type=float)
    parser.add_argument("--camera-make")
    parser.add_argument("--camera-model")
    parser.add_argument("--off")
    parser.add_argument("--on")
    parser.add_argument("--samples", type=int, default=4000)
    parser.add_argument("--tolerance", type=int, default=2)
    args = parser.parse_args(argv)
    try:
        if args.command == "selftest":
            report, code = selftest(args.db, args.require_db)
            print(json.dumps(report, indent=1, sort_keys=True, default=str))
            return code
        if args.command == "fixtures":
            sys.stdout.write(fixture_text())
            return 0
        if args.command == "map":
            if not (args.width and args.height and args.points):
                raise UsageError("map needs --width, --height and --points")
            lens = LensMap(_json_arg(args.profile, "profile"), _json_arg(args.manual, "manual"), args.width, args.height,
                           args.orientation, _json_arg(args.crop, "crop"))
            out = []
            for item in args.points.split(";"):
                x, y = (float(v) for v in item.split(","))
                out.append(dict(lens.evaluate(x, y), point=[x, y]))
            print(json.dumps({"orientation": lens.orientation, "opaque": lens.opaque(), "outputSize": list(lens.output_size),
                              "points": out}, indent=1, sort_keys=True))
            return 0
        if args.command == "lcp-resolve":
            if not (args.lcp and args.focal and args.image_crop and args.width and args.height):
                raise UsageError("lcp-resolve needs --lcp, --focal, --aperture, --image-crop, --width, --height")
            with open(args.lcp, "rb") as handle:
                data = handle.read()
            result = lcp_resolve_bytes(data, args.focal, args.aperture, args.image_crop, args.orientation or 1,
                                       args.camera_make, args.camera_model)
            print(json.dumps(result, indent=1, sort_keys=True))
            return 1 if "error" in result else 0
        if not (args.off and args.on and args.profile):
            raise UsageError(f"{args.command} needs --off, --on and --profile")
        profile, manual = _json_arg(args.profile, "profile"), _json_arg(args.manual, "manual")
        if args.command == "compare":
            report = compare_exports(args.off, args.on, profile, manual, args.orientation, args.samples, args.tolerance)
        else:
            report = corner_gain(args.off, args.on, profile, manual, args.orientation)
        print(json.dumps(report, indent=1, sort_keys=True))
        return 0 if report["result"] == "PASS" else 1
    except UsageError as error:
        print(f"usage error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
