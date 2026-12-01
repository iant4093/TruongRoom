#!/usr/bin/env python3
"""Independent reader, evaluator and fixture generator of camera look files (S18a).

Written from the specification (S18 operator sheet sections 0-2 and 4: `truongroom.cameralook`
format 1 and OP-LOOK-1 v1), not from the Swift code. Standard library only; reads no image and
nothing private. Every fixture it writes is synthetic and project-made.

  s18_look.py self-test                 app-free checks of this file: the published TR-C values, the
                                        sheet's indicative TEST-LOOK-A outputs, neutral invariance,
                                        fixed points, continuity (also across the luminance floor, rule G),
                                        the fold check's three sheet cases,
                                        the Jacobian rule inside the cube and in the 26 regions outside it
                                        (the valid looks, the hue twist, the face bump, the two marginal
                                        pairs, T-LK-7 on generated looks the reader accepts),
                                        every hostile fixture's outcome; exit 0 when they pass
  s18_look.py generate --root <repo>    (re)writes Tests/Fixtures/camera-looks/** and the fuzz seeds
                                        Tests/Fixtures/fuzz-seeds/camera-look/**; `--check` compares
                                        instead of writing (exit 1 on any difference)
  s18_look.py read <file>               prints the reader's outcome for one look file as JSON
  s18_look.py test-folder --out <dir> --make M --model N [--provider P] [--decoders 8]
                                        writes a test-launch look folder (camera-looks.json and
                                        TEST-LOOK-A/B for that camera) for a real-use run
  s18_look.py tamper <in> <out>         copies a look file with one byte changed (RU-8)

Reader outcomes (the same names as PhotoParsers' CameraLookFileFailure.outcome): `ok`, `tooLarge`,
`malformed`, `missing`, `badNumber`, `limitExceeded`, `unsupportedVersion`, `invalidTable:<rule>`.
The Swift reader and this one must agree on every committed fixture (Tests/Fixtures/camera-looks/
expected.json lists the outcome, the SHA-256 and, for valid looks, sample evaluations).
"""

import argparse
import hashlib
import json
import math
import os
import struct
import sys

# ---------------------------------------------------------------- constants of the sheet

FORMAT = "truongroom.cameralook"
MAX_BYTES = 2 << 20
MAX_DEPTH = 6
MAX_VALUES = 110_000
MAX_NUMBER_LENGTH = 32
MAX_SIGNIFICANT_DIGITS = 9
TONE_SAMPLES = 1025
RESIDUAL_SIZES = (9, 17, 33)
TONE_MODES = ("perChannel", "luminance")
SOURCES = ("project-made", "public-domain", "user-made")
STATUSES = ("qualified", "unqualified")
MATRIX_RANGE = (-1.0, 2.0)
ROW_SUM_TOLERANCE = 1e-9
TONE_SLOPE_RANGE = (0.25, 4.0)
RESIDUAL_LIMIT = 0.25
FOLD_RANGE = (0.10, 10.0)
JACOBIAN_MARGIN = 0.10      # (tune) the smallest eigenvalue of the symmetric part of the residual stage's Jacobian
LUMINANCE_FLOOR = 2.0 ** -20
LUMA = (0.2627, 0.6780, 0.0593)

# TR-C (S10-S15 operator sheet 0.5): the sRGB shape with the toe slope chosen so the pieces meet.
TRC_BREAK = 0.0031308
TRC_SCALE = 1.055
TRC_OFFSET = 0.055
TRC_GAMMA = 2.4
TRC_BREAK_ENCODED = TRC_SCALE * TRC_BREAK ** (1 / TRC_GAMMA) - TRC_OFFSET
TRC_TOE = TRC_BREAK_ENCODED / TRC_BREAK

TOP_KEYS = {"algorithm", "applicability", "displayName", "format", "formatVersion", "id", "matrix", "neutralConstrained",
            "provenance", "qualification", "residual", "style", "toneCurve", "version"}

TETRAHEDRA = (((1, 0, 0), (1, 1, 0)), ((1, 0, 0), (1, 0, 1)), ((0, 0, 1), (1, 0, 1)),
              ((0, 0, 1), (0, 1, 1)), ((0, 1, 0), (0, 1, 1)), ((0, 1, 0), (1, 1, 0)))


def f32(value):
    """The nearest binary32 value, as a Python float."""
    return struct.unpack("<f", struct.pack("<f", value))[0]


def encode(v):
    return TRC_TOE * v if v <= TRC_BREAK else TRC_SCALE * v ** (1 / TRC_GAMMA) - TRC_OFFSET


def decode(e):
    return e / TRC_TOE if e <= TRC_BREAK_ENCODED else ((e + TRC_OFFSET) / TRC_SCALE) ** TRC_GAMMA


# ---------------------------------------------------------------- strict JSON (the StrictJSON rules)

class LookError(Exception):
    def __init__(self, outcome, detail=""):
        super().__init__(f"{outcome}: {detail}")
        self.outcome = outcome
        self.detail = detail


class Number:
    __slots__ = ("text", "value", "is_integer")

    def __init__(self, text):
        self.text = text
        self.is_integer = not any(c in text for c in ".eE")
        self.value = float(text)


class StrictParser:
    """RFC 8259 with the project's extra rules: well-formed UTF-8, no BOM, no duplicate keys, no
    leading zeros, finite numbers, integers within Int64, nothing after the value, and the depth,
    value-count and number-length limits."""

    WS = b" \t\n\r"

    def __init__(self, data):
        self.d = data
        self.i = 0
        self.depth = 0
        self.values = 0

    def fail(self, what):
        raise LookError("malformed", what)

    def limit(self, what):
        raise LookError("limitExceeded", what)

    def ws(self):
        d, n = self.d, len(self.d)
        while self.i < n and d[self.i] in self.WS:
            self.i += 1

    def document(self):
        if not self.d:
            self.fail("empty input")
        if self.d[:3] == b"\xef\xbb\xbf":
            self.fail("byte order mark")
        try:
            self.d.decode("utf-8", errors="strict")
        except UnicodeDecodeError:
            self.fail("invalid UTF-8")
        self.ws()
        value = self.value()
        self.ws()
        if self.i != len(self.d):
            self.fail("trailing bytes")
        return value

    def value(self):
        self.values += 1
        if self.values > MAX_VALUES:
            self.limit("too many values")
        if self.i >= len(self.d):
            self.fail("unexpected end")
        c = self.d[self.i:self.i + 1]
        if c == b"{":
            return self.object()
        if c == b"[":
            return self.array()
        if c == b'"':
            return self.string()
        for literal, result in ((b"true", True), (b"false", False), (b"null", None)):
            if c == literal[:1]:
                if self.d[self.i:self.i + len(literal)] != literal:
                    self.fail("invalid literal")
                self.i += len(literal)
                return result
        if c == b"-" or c.isdigit():
            return self.number()
        self.fail("unexpected byte")

    def enter(self):
        self.depth += 1
        if self.depth > MAX_DEPTH:
            self.limit("nesting too deep")

    def object(self):
        self.enter()
        self.i += 1
        members = {}
        self.ws()
        if self.d[self.i:self.i + 1] == b"}":
            self.i += 1
            self.depth -= 1
            return members
        while True:
            self.ws()
            if self.d[self.i:self.i + 1] != b'"':
                self.fail("object key must be a string")
            key = self.string()
            if key in members:
                self.fail("duplicate object key")
            self.ws()
            if self.d[self.i:self.i + 1] != b":":
                self.fail("expected ':'")
            self.i += 1
            self.ws()
            members[key] = self.value()
            self.ws()
            c = self.d[self.i:self.i + 1]
            if c == b",":
                self.i += 1
                continue
            if c == b"}":
                self.i += 1
                break
            self.fail("expected ',' or '}'")
        self.depth -= 1
        return members

    def array(self):
        self.enter()
        self.i += 1
        elements = []
        self.ws()
        if self.d[self.i:self.i + 1] == b"]":
            self.i += 1
            self.depth -= 1
            return elements
        while True:
            self.ws()
            elements.append(self.value())
            self.ws()
            c = self.d[self.i:self.i + 1]
            if c == b",":
                self.i += 1
                continue
            if c == b"]":
                self.i += 1
                break
            self.fail("expected ',' or ']'")
        self.depth -= 1
        return elements

    def hex4(self):
        chunk = self.d[self.i:self.i + 4]
        if len(chunk) != 4 or any(c not in b"0123456789abcdefABCDEF" for c in chunk):
            self.fail("invalid \\u escape")
        self.i += 4
        return int(chunk, 16)

    def string(self):
        d = self.d
        self.i += 1
        out = []
        start = self.i
        while True:
            if self.i >= len(d):
                self.fail("unterminated string")
            c = d[self.i]
            if c == 0x22:
                out.append(d[start:self.i].decode("utf-8"))
                self.i += 1
                return "".join(out)
            if c < 0x20:
                self.fail("control character in a string")
            if c != 0x5C:
                self.i += 1
                continue
            out.append(d[start:self.i].decode("utf-8"))
            if self.i + 1 >= len(d):
                self.fail("unterminated escape")
            code = d[self.i + 1:self.i + 2]
            self.i += 2
            simple = {b'"': '"', b"\\": "\\", b"/": "/", b"b": "\b", b"f": "\f", b"n": "\n", b"r": "\r", b"t": "\t"}
            if code in simple:
                out.append(simple[code])
            elif code == b"u":
                unit = self.hex4()
                if 0xD800 <= unit <= 0xDBFF:
                    if d[self.i:self.i + 2] != b"\\u":
                        self.fail("lone high surrogate")
                    self.i += 2
                    low = self.hex4()
                    if not 0xDC00 <= low <= 0xDFFF:
                        self.fail("bad surrogate pair")
                    out.append(chr(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)))
                elif 0xDC00 <= unit <= 0xDFFF:
                    self.fail("lone low surrogate")
                else:
                    out.append(chr(unit))
            else:
                self.fail("invalid escape")
            start = self.i

    def number(self):
        d, n = self.d, len(self.d)
        start = self.i
        if d[self.i:self.i + 1] == b"-":
            self.i += 1
        if self.i >= n or not d[self.i:self.i + 1].isdigit():
            self.fail("a number needs a digit")
        if d[self.i:self.i + 1] == b"0":
            self.i += 1
            if self.i < n and d[self.i:self.i + 1].isdigit():
                self.fail("leading zero")
        else:
            while self.i < n and d[self.i:self.i + 1].isdigit():
                self.i += 1
        if d[self.i:self.i + 1] == b".":
            self.i += 1
            if self.i >= n or not d[self.i:self.i + 1].isdigit():
                self.fail("a fraction needs a digit")
            while self.i < n and d[self.i:self.i + 1].isdigit():
                self.i += 1
        if d[self.i:self.i + 1] in (b"e", b"E"):
            self.i += 1
            if d[self.i:self.i + 1] in (b"+", b"-"):
                self.i += 1
            if self.i >= n or not d[self.i:self.i + 1].isdigit():
                self.fail("an exponent needs a digit")
            while self.i < n and d[self.i:self.i + 1].isdigit():
                self.i += 1
        if self.i - start > MAX_NUMBER_LENGTH:
            self.limit("number too long")
        number = Number(d[start:self.i].decode("ascii"))
        if not math.isfinite(number.value):
            self.limit("number is not finite")
        if number.is_integer and not -(1 << 63) <= int(number.text) < (1 << 63):
            self.limit("integer outside 64 bits")
        return number


# ---------------------------------------------------------------- the look reader

def _require(obj, keys, context):
    missing = sorted(set(keys) - set(obj))
    if missing:
        raise LookError("missing", f"{context}.{missing[0]}")
    if set(obj) - set(keys):
        raise LookError("malformed", f"{context} has an unknown key")


def _obj(parent, key, context):
    if key not in parent:
        raise LookError("missing", f"{context}.{key}")
    if not isinstance(parent[key], dict):
        raise LookError("malformed", f"{key} must be an object")
    return parent[key]


def _str(parent, key, context, maximum):
    if key not in parent:
        raise LookError("missing", f"{context}.{key}")
    value = parent[key]
    if not isinstance(value, str):
        raise LookError("malformed", f"{key} must be a string")
    if len(value.encode("utf-8")) > maximum:
        raise LookError("limitExceeded", f"{key} is too long")
    return value


def _text(parent, key, context, maximum, allow_empty=False):
    value = _str(parent, key, context, maximum)
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in value):
        raise LookError("malformed", f"{key} has a control character")
    if not allow_empty and all(c == " " for c in value):
        raise LookError("malformed", f"{key} is blank")
    return value


def _int(parent, key, context, low, high):
    if key not in parent:
        raise LookError("missing", f"{context}.{key}")
    value = parent[key]
    if not isinstance(value, Number) or not value.is_integer:
        raise LookError("malformed", f"{key} must be an integer")
    number = int(value.text)
    if not low <= number <= high:
        raise LookError("malformed", f"{key} is out of range")
    return number


def _is_token(text):
    raw = text.encode("utf-8")
    return 1 <= len(raw) <= 64 and all(0x20 < b < 0x7F for b in raw)


def is_look_id(text):
    raw = text.encode("utf-8")
    return 1 <= len(raw) <= 64 and all(chr(b) in "abcdefghijklmnopqrstuvwxyz0123456789.-" for b in raw)


def _tokens(parent, key, context, maximum):
    if key not in parent:
        raise LookError("missing", f"{context}.{key}")
    value = parent[key]
    if not isinstance(value, list):
        raise LookError("malformed", f"{key} must be an array")
    if len(value) > maximum:
        raise LookError("limitExceeded", f"{key} has too many entries")
    result = []
    for element in value:
        if not isinstance(element, str) or not _is_token(element):
            raise LookError("malformed", f"{key} entries must be tokens")
        if element in result:
            raise LookError("malformed", f"{key} has a duplicate")
        result.append(element)
    return result


def significant_digits(text):
    count, leading = 0, True
    for c in text:
        if c in "eE":
            break
        if not c.isdigit():
            continue
        if leading and c == "0":
            continue
        leading = False
        count += 1
    return count


def _number(value, context):
    if not isinstance(value, Number):
        raise LookError("badNumber", f"{context} has a value that is not a number")
    if significant_digits(value.text) > MAX_SIGNIFICANT_DIGITS:
        raise LookError("badNumber", f"{context} has too many significant digits")
    return value.value


def fold_ratios(residual, n):
    """(min, max) of mapped/source tetrahedron volume over all 6 (N-1)^3 tetrahedra."""
    h = 1.0 / (n - 1)

    def mapped(i, j, k):
        base = ((i * n + j) * n + k) * 3
        return (i * h + residual[base], j * h + residual[base + 1], k * h + residual[base + 2])

    def det(a, b, c):
        return a[0] * (b[1] * c[2] - b[2] * c[1]) - a[1] * (b[0] * c[2] - b[2] * c[0]) + a[2] * (b[0] * c[1] - b[1] * c[0])

    def sub(p, q):
        return (p[0] - q[0], p[1] - q[1], p[2] - q[2])

    low, high = math.inf, -math.inf
    for i in range(n - 1):
        for j in range(n - 1):
            for k in range(n - 1):
                p0, p3 = mapped(i, j, k), mapped(i + 1, j + 1, k + 1)
                for a, b in TETRAHEDRA:
                    p1 = mapped(i + a[0], j + a[1], k + a[2])
                    p2 = mapped(i + b[0], j + b[1], k + b[2])
                    source = det(tuple(x * h for x in a), tuple((y - x) * h for x, y in zip(a, b)), tuple((1 - y) * h for y in b))
                    ratio = det(sub(p1, p0), sub(p2, p1), sub(p3, p2)) / source
                    low, high = min(low, ratio), max(high, ratio)
    return low, high


def _inverse3(m):
    """The inverse of a 3x3 matrix given as three rows (adjugate over determinant)."""
    (a, b, c), (d, e, f), (g, h, i) = m
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return ((( e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det),
            ((f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det),
            ((d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det))


def symmetric_min_eigenvalue(m00, m11, m22, m01, m02, m12):
    """The smallest eigenvalue of a real symmetric 3x3 matrix (the trigonometric closed form). Accurate to about
    1e-8 of the matrix's spread when two eigenvalues coincide, far inside the 1e-3 the marginal fixtures use."""
    off = m01 * m01 + m02 * m02 + m12 * m12
    if off == 0.0:
        return min(m00, m11, m22)
    q = (m00 + m11 + m22) / 3
    p = math.sqrt(((m00 - q) ** 2 + (m11 - q) ** 2 + (m22 - q) ** 2 + 2 * off) / 6)
    b00, b11, b22, b01, b02, b12 = (m00 - q) / p, (m11 - q) / p, (m22 - q) / p, m01 / p, m02 / p, m12 / p
    half_det = (b00 * (b11 * b22 - b12 * b12) - b01 * (b01 * b22 - b12 * b02) + b02 * (b01 * b12 - b11 * b02)) / 2
    phi = math.acos(min(1.0, max(-1.0, half_det))) / 3
    return q + 2 * p * math.cos(phi + 2 * math.pi / 3)


def jacobian_min_eigenvalue(residual, n):
    """The smallest eigenvalue, over all 6 (N-1)^3 tetrahedra, of the symmetric part of the Jacobian of the residual
    stage u(q) = q + R(q) in table coordinates (q in [0, 1]^3; R is linear on each tetrahedron, so its Jacobian J is
    one constant matrix per tetrahedron). Here J is solved from the tetrahedron's four vertices, J = U E^-1 with
    E = [p1 - p0, p2 - p0, p3 - p0] and U the same differences of the mapped vertices, and the eigenvalue of
    (J + J^T) / 2 comes from the closed form: a formulation chosen to differ from the Swift reader's (edge columns
    and leading minors). A positive value means <u(a) - u(b), a - b> > 0 for every two points of the cube."""
    h = 1.0 / (n - 1)

    def position(i, j, k):
        return (i * h, j * h, k * h)

    def value(i, j, k):
        base = ((i * n + j) * n + k) * 3
        return residual[base:base + 3]

    lowest = math.inf
    for i in range(n - 1):
        for j in range(n - 1):
            for k in range(n - 1):
                p0, r0 = position(i, j, k), value(i, j, k)
                for a, b in TETRAHEDRA:
                    corners = ((i + a[0], j + a[1], k + a[2]), (i + b[0], j + b[1], k + b[2]), (i + 1, j + 1, k + 1))
                    edges, moved = [], []
                    for corner in corners:
                        p, r = position(*corner), value(*corner)
                        edges.append([p[c] - p0[c] for c in range(3)])
                        moved.append([p[c] + r[c] - p0[c] - r0[c] for c in range(3)])
                    # E and U hold the three differences as columns; J = U E^-1.
                    e = tuple(tuple(edges[col][row] for col in range(3)) for row in range(3))
                    u = tuple(tuple(moved[col][row] for col in range(3)) for row in range(3))
                    inv = _inverse3(e)
                    jac = [[sum(u[row][m] * inv[m][col] for m in range(3)) for col in range(3)] for row in range(3)]
                    eig = symmetric_min_eigenvalue(jac[0][0], jac[1][1], jac[2][2], (jac[0][1] + jac[1][0]) / 2,
                                                   (jac[0][2] + jac[2][0]) / 2, (jac[1][2] + jac[2][1]) / 2)
                    if not eig == eig:
                        return -math.inf
                    lowest = min(lowest, eig)
    return lowest


AXIS_NAMES = "rgb"


def boundary_region_eigenvalues(residual, n):
    """The Jacobian rule outside the unit cube. Outside it the evaluator adds the residual of the clamped point, so
    the stage is u(t) = t + R(clamp(t)): for each of the 26 regions around the cube (a non-empty set of axes, each
    clamped low or high) its Jacobian is I + (dR/dq along the free axes, on the cube's boundary; the clamped axes'
    columns are 0). Returns {region: the smallest eigenvalue of the symmetric part over that region's matrices}:

      6 faces    "b1" (blue clamped high), "r0", ...: 2 (N-1)^2 matrices each, the two free axes' derivatives along
                 each triangle of the face (a cell face split by its diagonal, as the tetrahedra split it);
      12 edges   "r0g1", ...: N-1 matrices each, the one free axis' derivative along each grid edge of the cube edge;
      8 corners  "r0g0b0", ...: the identity (the residual is constant there), eigenvalue 1.

    12 (N-1)^2 + 12 (N-1) + 8 matrices in all. Written from the definition, with the closed-form eigenvalue; the
    Swift reader decides the same matrices by leading minors."""
    scale = float(n - 1)

    def value(node):
        base = ((node[0] * n + node[1]) * n + node[2]) * 3
        return residual[base:base + 3]

    def eigenvalue(columns):
        # columns: {axis: dR/dq_axis}; the other axes are clamped (zero columns).
        jac = [[(1.0 if row == col else 0.0) + (columns[col][row] if col in columns else 0.0) for col in range(3)] for row in range(3)]
        return symmetric_min_eigenvalue(jac[0][0], jac[1][1], jac[2][2], (jac[0][1] + jac[1][0]) / 2, (jac[0][2] + jac[2][0]) / 2,
                                        (jac[1][2] + jac[2][1]) / 2)

    def step(node, axis):
        moved = list(node)
        moved[axis] += 1
        return moved

    def slope(start, end):
        a, b = value(start), value(end)
        return [(b[c] - a[c]) * scale for c in range(3)]

    def name(sides):
        return "".join(f"{AXIS_NAMES[axis]}{0 if sides[axis] == 0 else 1}" for axis in sorted(sides))

    regions = {}
    for clamped in range(3):
        first, second = [axis for axis in range(3) if axis != clamped]
        for side in (0, n - 1):
            lowest = math.inf
            for i in range(n - 1):
                for j in range(n - 1):
                    origin = [0, 0, 0]
                    origin[clamped], origin[first], origin[second] = side, i, j
                    far = step(step(origin, first), second)
                    lowest = min(lowest, eigenvalue({first: slope(origin, step(origin, first)), second: slope(step(origin, first), far)}),
                                 eigenvalue({second: slope(origin, step(origin, second)), first: slope(step(origin, second), far)}))
            regions[name({clamped: side})] = lowest
    for free in range(3):
        one, two = [axis for axis in range(3) if axis != free]
        for side_one in (0, n - 1):
            for side_two in (0, n - 1):
                lowest = math.inf
                for i in range(n - 1):
                    origin = [0, 0, 0]
                    origin[one], origin[two], origin[free] = side_one, side_two, i
                    lowest = min(lowest, eigenvalue({free: slope(origin, step(origin, free))}))
                regions[name({one: side_one, two: side_two})] = lowest
    for corner in range(8):
        regions[name({axis: (n - 1 if corner >> axis & 1 else 0) for axis in range(3)})] = 1.0
    return regions


def clamped_min_eigenvalue(residual, n):
    """The smallest eigenvalue of the symmetric part over every region outside the cube."""
    return min(boundary_region_eigenvalues(residual, n).values())


def read_look(data):
    """The parsed, validated look as a dict, or raises LookError(outcome)."""
    if len(data) > MAX_BYTES:
        raise LookError("tooLarge", str(len(data)))
    root = StrictParser(data).document()
    if not isinstance(root, dict):
        raise LookError("malformed", "not an object")
    if "format" not in root:
        raise LookError("missing", "look.format")
    if not isinstance(root["format"], str):
        raise LookError("malformed", "format must be a string")
    if root["format"] != FORMAT:
        raise LookError("malformed", "another format")
    if _int(root, "formatVersion", "look", 1, 2 ** 31 - 1) != 1:
        raise LookError("unsupportedVersion", "format version")
    _require(root, TOP_KEYS, "look")
    look_id = _str(root, "id", "look", 64)
    if not is_look_id(look_id):
        raise LookError("malformed", "id")
    version = _int(root, "version", "look", 1, 65535)
    display_name = _text(root, "displayName", "look", 64)
    style = _text(root, "style", "look", 32)

    algorithm = _obj(root, "algorithm", "look")
    _require(algorithm, {"operator", "toneMode", "version"}, "algorithm")
    if _str(algorithm, "operator", "algorithm", 32) != "OP-LOOK-1":
        raise LookError("unsupportedVersion", "operator")
    if _int(algorithm, "version", "algorithm", 1, 2 ** 31 - 1) != 1:
        raise LookError("unsupportedVersion", "operator version")
    tone_mode = _str(algorithm, "toneMode", "algorithm", 32)
    if tone_mode not in TONE_MODES:
        raise LookError("malformed", "toneMode")

    applicability = _obj(root, "applicability", "look")
    _require(applicability, {"decoderVersions", "make", "model", "providerID", "sourceKinds"}, "applicability")
    make = _text(applicability, "make", "applicability", 256)
    model = _text(applicability, "model", "applicability", 256)
    provider = _str(applicability, "providerID", "applicability", 64)
    if not _is_token(provider):
        raise LookError("malformed", "providerID")
    decoders = _tokens(applicability, "decoderVersions", "applicability", 16)
    if not decoders:
        raise LookError("malformed", "decoderVersions is empty")
    kinds = _tokens(applicability, "sourceKinds", "applicability", 4)
    if kinds != ["raw"]:
        raise LookError("malformed", "sourceKinds")

    if not isinstance(root["neutralConstrained"], bool):
        raise LookError("malformed", "neutralConstrained")
    neutral = root["neutralConstrained"]

    provenance = _obj(root, "provenance", "look")
    _require(provenance, {"contains", "fitReport", "license", "method", "osRawIdentity", "source"}, "provenance")
    source = _str(provenance, "source", "provenance", 32)
    if source not in SOURCES:
        raise LookError("malformed", "source")
    license_name = _text(provenance, "license", "provenance", 64)

    qualification = _obj(root, "qualification", "look")
    _require(qualification, {"evidence", "status"}, "qualification")
    status = _str(qualification, "status", "qualification", 32)
    if status not in STATUSES:
        raise LookError("malformed", "status")
    evidence = qualification["evidence"]
    if evidence is not None:
        if not isinstance(evidence, str):
            raise LookError("malformed", "evidence")
        evidence = _text(qualification, "evidence", "qualification", 256)
    if status == "qualified" and evidence is None:
        raise LookError("malformed", "qualified without evidence")

    rows = root["matrix"]
    if not isinstance(rows, list) or len(rows) != 3:
        raise LookError("malformed", "matrix rows")
    matrix = []
    for row in rows:
        if not isinstance(row, list) or len(row) != 3:
            raise LookError("malformed", "matrix row")
        matrix.extend(_number(entry, "matrix") for entry in row)
    tone_values = root["toneCurve"]
    if not isinstance(tone_values, list):
        raise LookError("malformed", "toneCurve")
    if len(tone_values) != TONE_SAMPLES:
        raise LookError("malformed", "toneCurve count")
    tone = [f32(_number(value, "toneCurve")) for value in tone_values]

    residual_object = _obj(root, "residual", "look")
    _require(residual_object, {"size", "values"}, "residual")
    size = residual_object["size"]
    if not isinstance(size, Number) or not size.is_integer or int(size.text) not in RESIDUAL_SIZES:
        raise LookError("malformed", "residual size")
    n = int(size.text)
    values = residual_object["values"]
    if not isinstance(values, list):
        raise LookError("malformed", "residual values")
    if len(values) != n * n * n * 3:
        raise LookError("malformed", "residual count")
    residual = [f32(_number(value, "residual")) for value in values]

    # Numeric rules, in the sheet's order.
    if any(not math.isfinite(m) or not MATRIX_RANGE[0] <= m <= MATRIX_RANGE[1] for m in matrix):
        raise LookError("invalidTable:matrixRange")
    for row in range(3):
        if abs(matrix[row * 3] + matrix[row * 3 + 1] + matrix[row * 3 + 2] - 1) > ROW_SUM_TOLERANCE:
            raise LookError("invalidTable:matrixRowSum")
    if tone[0] != 0 or tone[-1] != 1:
        raise LookError("invalidTable:toneEndpoints")
    for index in range(TONE_SAMPLES - 1):
        if not tone[index + 1] > tone[index]:
            raise LookError("invalidTable:toneMonotone")
        slope = (tone[index + 1] - tone[index]) * (TONE_SAMPLES - 1)
        if not TONE_SLOPE_RANGE[0] <= slope <= TONE_SLOPE_RANGE[1]:
            raise LookError("invalidTable:toneSlope")
    if any(not math.isfinite(v) or abs(v) > RESIDUAL_LIMIT for v in residual):
        raise LookError("invalidTable:residualRange")
    if neutral:
        for d in range(n):
            base = ((d * n + d) * n + d) * 3
            if residual[base] != 0 or residual[base + 1] != 0 or residual[base + 2] != 0:
                raise LookError("invalidTable:residualNeutral")
    low, high = fold_ratios(residual, n)
    if not (low >= FOLD_RANGE[0] and high <= FOLD_RANGE[1]):
        raise LookError("invalidTable:residualFold")
    eigenvalue = jacobian_min_eigenvalue(residual, n)
    if not eigenvalue > JACOBIAN_MARGIN:
        raise LookError("invalidTable:residualJacobian")
    outside = clamped_min_eigenvalue(residual, n)
    if not outside > JACOBIAN_MARGIN:
        raise LookError("invalidTable:residualJacobianOutside")

    for key in ("contains", "fitReport", "method", "osRawIdentity"):
        _text(provenance, key, "provenance", 512, allow_empty=True)
    return {
        "id": look_id, "version": version, "displayName": display_name, "style": style, "toneMode": tone_mode,
        "make": make, "model": model, "providerID": provider, "decoderVersions": decoders, "sourceKinds": kinds,
        "matrix": matrix, "neutralConstrained": neutral, "tone": tone, "residualSize": n, "residual": residual,
        "source": source, "license": license_name, "qualificationStatus": status, "evidence": evidence,
        "osRawIdentity": provenance["osRawIdentity"], "sha256": hashlib.sha256(data).hexdigest(), "minimumFoldRatio": low,
        "minimumSymmetricEigenvalue": eigenvalue, "minimumBoundaryEigenvalue": outside,
    }


def outcome_of(data):
    try:
        read_look(data)
        return "ok"
    except LookError as error:
        return error.outcome


# ---------------------------------------------------------------- OP-LOOK-1 v1 (Float64, Float32 tables)

def tone_eval(e, table):
    c = min(max(e, 0.0), 1.0)
    p = c * (len(table) - 1)
    i = min(int(math.floor(p)), len(table) - 2)
    f = p - i
    return table[i] * (1 - f) + table[i + 1] * f + (e - c)


def residual_eval(q, residual, n):
    scaled = [min(max(x, 0.0), 1.0) * (n - 1) for x in q]
    index = [min(int(math.floor(x)), n - 2) for x in scaled]
    r, g, b = (scaled[c] - index[c] for c in range(3))

    def node(dr, dg, db):
        base = (((index[0] + dr) * n + (index[1] + dg)) * n + (index[2] + db)) * 3
        return residual[base:base + 3]

    c000, c111 = node(0, 0, 0), node(1, 1, 1)

    def blend(x, a, y, bb, z):
        return [c000[c] + x * (a[c] - c000[c]) + y * (bb[c] - a[c]) + z * (c111[c] - bb[c]) for c in range(3)]

    if r >= g:
        if g >= b:
            return blend(r, node(1, 0, 0), g, node(1, 1, 0), b)
        if r >= b:
            return blend(r, node(1, 0, 0), b, node(1, 0, 1), g)
        return blend(b, node(0, 0, 1), r, node(1, 0, 1), g)
    if b >= g:
        return blend(b, node(0, 0, 1), g, node(0, 1, 1), r)
    if b >= r:
        return blend(g, node(0, 1, 0), b, node(0, 1, 1), r)
    return blend(g, node(0, 1, 0), r, node(1, 1, 0), b)


def luminance_rule_g(w, y, lam):
    """The luminance mode of OP-LOOK-1 for every Y: rule G (ADR-086; the binding correction of the operator
    sheet), written here from the rule's text:

        Y_c = max(Y, F);  t = Lambda(Y_c);  RGB' = RGB * max(t, 0) / Y_c + min(t, 0),   F = 2^-20

    Above the floor it is the ratio-preserving map it always was. At or below the floor the gain of the floor
    goes on (Y_c = F), so the map is continuous at Y = F for every pixel, neutrals stay neutral, black is
    exactly 0 whenever Lambda(F) >= 0, and a negative luminance keeps its sign."""
    y_c = max(y, LUMINANCE_FLOOR)
    t = lam(y_c)
    return [x * (max(t, 0.0) / y_c) + min(t, 0.0) for x in w]


def luminance_floor_branch(w, lam):
    """Rule G at or below the floor (Y <= F): the one named place of the floor rule in this reference, as
    CameraLookEvaluator.luminanceFloorBranch and trLookFloorBranch are in the app."""
    return luminance_rule_g(w, LUMINANCE_FLOOR, lam)


def stages_after_matrix(w, look):
    """Steps 2 and 3 on a linear triple that is already through the matrix: the encoded output u."""
    table = look["tone"]
    if look["toneMode"] == "perChannel":
        t = [tone_eval(encode(x), table) for x in w]
    else:
        y = LUMA[0] * w[0] + LUMA[1] * w[1] + LUMA[2] * w[2]
        t = [encode(x) for x in luminance_rule_g(w, y, lambda value: decode(tone_eval(encode(value), table)))]
    delta = residual_eval(t, look["residual"], look["residualSize"])
    return [t[c] + delta[c] for c in range(3)]


def look_encoded(v, look):
    m = look["matrix"]
    return stages_after_matrix([m[row * 3] * v[0] + m[row * 3 + 1] * v[1] + m[row * 3 + 2] * v[2] for row in range(3)], look)


def look_apply(v, look):
    return [decode(u) for u in look_encoded(v, look)]


def table_stages(e, look):
    """Steps 2 (perChannel form) and 3 on an already encoded triple: u = T(e) + R(clamp(T(e))).
    The domain T-LK-4 is stated in ("at e = 0 and e = 1 and across every tetrahedron face")."""
    t = [tone_eval(x, look["tone"]) for x in e]
    delta = residual_eval(t, look["residual"], look["residualSize"])
    return [t[c] + delta[c] for c in range(3)]


def luminance(w):
    return LUMA[0] * w[0] + LUMA[1] * w[1] + LUMA[2] * w[2]


# ---------------------------------------------------------------- synthetic looks (sheet section 4)

TEST_MATRIX = [[1.10, -0.06, -0.04], [-0.05, 1.08, -0.03], [-0.02, -0.08, 1.10]]
IDENTITY_MATRIX = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]


def number_text(value):
    """Decimal text with at most 9 significant digits ("0" and "1" stay exact)."""
    if value == 0:
        return "0"
    text = format(value, ".9g")
    if "e" in text or "E" in text:
        mantissa, exponent = text.lower().split("e")
        text = f"{mantissa}e{int(exponent)}"
    return text


def test_tone():
    out = []
    for i in range(TONE_SAMPLES):
        e = i / (TONE_SAMPLES - 1)
        out.append(e + 0.25 * e * (1 - e) * (e - 0.5))
    out[0], out[-1] = 0.0, 1.0
    return out


def identity_tone():
    return [i / (TONE_SAMPLES - 1) for i in range(TONE_SAMPLES)]


def test_residual(n, scale=1.0):
    """R(t) = 0.2 (t - mu) 4 mu (1 - mu), mu the mean coordinate; exactly 0 on the diagonal."""
    out = []
    for r in range(n):
        for g in range(n):
            for b in range(n):
                t = (r / (n - 1), g / (n - 1), b / (n - 1))
                if r == g == b:
                    out.extend((0.0, 0.0, 0.0))
                    continue
                mu = (t[0] + t[1] + t[2]) / 3
                out.extend(scale * 0.2 * (x - mu) * 4 * mu * (1 - mu) for x in t)
    return out


def twist_residual(n, peak_degrees=150.0, radius=0.14, scale=1.0):
    """A hue twist: each node's chroma vector c = t - mean(t) is rotated about the neutral axis by
    peak * exp(-(|c| / radius)^2), and R = scale * (rotated - c). Exactly 0 on the diagonal. At scale 1 with the
    default angle and radius it passes every rule of the sheet's section 1 (range, neutral diagonal, fold ratio)
    and still doubles back (the pre-build review's counter-example); R is linear in scale, so the smallest
    eigenvalue of the symmetric part is 1 + scale * (that eigenvalue at scale 1, minus 1)."""
    out = []
    peak = math.radians(peak_degrees)
    root3 = math.sqrt(3.0)
    for r in range(n):
        for g in range(n):
            for b in range(n):
                if r == g == b:
                    out.extend((0.0, 0.0, 0.0))
                    continue
                t = (r / (n - 1), g / (n - 1), b / (n - 1))
                mu = (t[0] + t[1] + t[2]) / 3
                c = (t[0] - mu, t[1] - mu, t[2] - mu)
                rho = math.sqrt(c[0] * c[0] + c[1] * c[1] + c[2] * c[2])
                theta = peak * math.exp(-(rho / radius) ** 2)
                cross = ((c[2] - c[1]) / root3, (c[0] - c[2]) / root3, (c[1] - c[0]) / root3)
                out.extend(scale * (c[x] * math.cos(theta) + cross[x] * math.sin(theta) - c[x]) for x in range(3))
    return out


def windowed_twist_residual(n, peak_degrees=150.0, radius=0.20, window=0.30, scale=1.0):
    """The hue twist kept to the midtones: multiplied by max(0, 1 - ((mu - 1/2) / window)^2), mu the mean
    coordinate. Chroma is small on the cube's boundary only near the two neutral corners, where the window is 0,
    so the table is (almost) 0 on the boundary and its smallest eigenvalue is inside the cube."""
    out = []
    twist = twist_residual(n, peak_degrees, radius, scale)
    for index in range(n * n * n):
        r, g, b = index // (n * n), (index // n) % n, index % n
        mu = (r + g + b) / (3.0 * (n - 1))
        weight = max(0.0, 1.0 - ((mu - 0.5) / window) ** 2)
        out.extend(weight * x for x in twist[index * 3:index * 3 + 3])
    return out


def face_bump_residual(n, red_profile, green_profile, scale=1.0):
    """A table that is fine inside the cube and not outside it: only the blue component, only on the nodes of the
    face blue = 1, R_blue = scale * h * red_profile[red index] * green_profile[green index] (h = 1 / (N - 1); 0
    where a profile has no entry). Inside the cube the steep fall of R_blue along red is balanced by its rise
    along blue (the node below is 0, the face node high); outside the cube beyond blue = 1 the blue axis is clamped,
    that balance is gone and the stage shears: region "b1". Nothing reaches the face's border or the diagonal."""
    h = 1.0 / (n - 1)
    out = [0.0] * (n * n * n * 3)
    for red, across in red_profile.items():
        for green, along in green_profile.items():
            out[((red * n + green) * n + (n - 1)) * 3 + 2] = scale * h * across * along
    return out


BUMP_GREEN = {2: 0.5, 3: 1.0, 4: 1.0, 5: 1.0, 6: 0.5}
BUMP_RED = {3: 1.0, 4: 2.0}                      # N = 9, in units of h: 0, 1, 2, 0 along red: slopes +1, +1, -2


def look_document(look_id, display_name, tone_mode, matrix, tone, residual, n, *, make="Canon", model="Canon EOS R7",
                  provider="apple.cirawfilter", decoders=("8",), neutral=True, version=1, style="Test",
                  method="synthetic formulas of the S18 operator sheet, section 4; not fitted to any camera",
                  extra=None, drop=None, status="unqualified", evidence=None, format_version=1):
    """The JSON text of a look file, keys sorted, numbers with at most 9 significant digits."""
    parts = {
        "algorithm": '{"operator":"OP-LOOK-1","toneMode":%s,"version":1}' % json.dumps(tone_mode),
        "applicability": '{"decoderVersions":%s,"make":%s,"model":%s,"providerID":%s,"sourceKinds":["raw"]}' % (
            json.dumps(list(decoders), separators=(",", ":")), json.dumps(make), json.dumps(model), json.dumps(provider)),
        "displayName": json.dumps(display_name),
        "format": json.dumps(FORMAT),
        "formatVersion": str(format_version),
        "id": json.dumps(look_id),
        "matrix": "[" + ",".join("[" + ",".join(number_text(x) for x in row) + "]" for row in matrix) + "]",
        "neutralConstrained": "true" if neutral else "false",
        "provenance": '{"contains":"no Canon or Adobe data; synthetic test data","fitReport":"","license":"MIT","method":%s,'
                      '"osRawIdentity":"none","source":"project-made"}' % json.dumps(method),
        "qualification": '{"evidence":%s,"status":%s}' % (json.dumps(evidence), json.dumps(status)),
        "residual": '{"size":%d,"values":[%s]}' % (n, ",".join(number_text(x) for x in residual)),
        "style": json.dumps(style),
        "toneCurve": "[" + ",".join(number_text(x) for x in tone) + "]",
        "version": str(version),
    }
    for key in drop or ():
        del parts[key]
    parts.update(extra or {})
    return ("{" + ",".join(f"{json.dumps(key)}:{parts[key]}" for key in sorted(parts)) + "}\n").encode("utf-8")


def look_a(n=17, **kw):
    return look_document("test.synthetic.a", "TEST LOOK A (synthetic)", "perChannel", TEST_MATRIX, test_tone(), test_residual(n), n, **kw)


def look_b(n=17, **kw):
    return look_document("test.synthetic.b", "TEST LOOK B (synthetic)", "luminance", TEST_MATRIX, test_tone(), test_residual(n), n, **kw)


def identity_look(n=9, **kw):
    return look_document("test.synthetic.identity", "TEST IDENTITY (synthetic)", "perChannel", IDENTITY_MATRIX, identity_tone(),
                         [0.0] * (n * n * n * 3), n, **kw)


def hostile_looks():
    """One hostile file per rule: name -> (bytes, expected outcome). N = 9 keeps them small."""
    n = 9
    tone, residual = test_tone(), test_residual(n)
    out = {}

    def add(name, data, outcome):
        out[name] = (data, outcome)

    def variant(**kw):
        defaults = dict(look_id="test.hostile", display_name="TEST HOSTILE (synthetic)", tone_mode="perChannel", matrix=TEST_MATRIX,
                        tone=tone, residual=residual, n=n)
        defaults.update(kw)
        args = [defaults.pop(key) for key in ("look_id", "display_name", "tone_mode", "matrix", "tone", "residual", "n")]
        return look_document(*args, **defaults)

    add("matrix-range.trlook.json", variant(matrix=[[2.5, -1.0, -0.5], [0, 1, 0], [0, 0, 1]]), "invalidTable:matrixRange")
    add("matrix-row-sum.trlook.json", variant(matrix=[[1.10, -0.06, -0.03], [-0.05, 1.08, -0.03], [-0.02, -0.08, 1.10]]),
        "invalidTable:matrixRowSum")
    bad = list(tone)
    bad[0] = 0.001
    add("tone-endpoint.trlook.json", variant(tone=bad), "invalidTable:toneEndpoints")
    bad = list(tone)
    bad[500], bad[501] = bad[501], bad[500]
    add("tone-not-monotone.trlook.json", variant(tone=bad), "invalidTable:toneMonotone")
    bad = list(tone)
    bad[600] = bad[599] + 0.00001          # a nearly flat segment: slope 0.01
    add("tone-slope.trlook.json", variant(tone=bad), "invalidTable:toneSlope")
    bad = list(residual)
    bad[7] = 0.3
    add("residual-range.trlook.json", variant(residual=bad), "invalidTable:residualRange")
    bad = list(residual)
    bad[((4 * n + 4) * n + 4) * 3 + 1] = 0.01
    add("residual-not-neutral.trlook.json", variant(residual=bad), "invalidTable:residualNeutral")
    # The sheet's folded case: -6 x the test residual (chroma collapses and inverts in the midtones).
    add("residual-folded.trlook.json", variant(residual=[max(-0.25, min(0.25, -6 * x)) for x in residual]), "invalidTable:residualFold")
    # The pre-build review's counter-example: a 150 degree hue twist at chroma radius 0.14 (N = 17). It passes the
    # range, neutral and fold rules and doubles back; the Jacobian rule refuses it.
    add("residual-twist.trlook.json", variant(residual=twist_residual(17), n=17), "invalidTable:residualJacobian")
    # Fine inside the cube, folding outside it: the bump on the face blue = 1. The in-cube rule passes (0.275);
    # beyond blue = 1 the stage doubles back (region b1, eigenvalue -0.118).
    add("residual-outside-cube.trlook.json", variant(residual=face_bump_residual(n, BUMP_RED, BUMP_GREEN)), "invalidTable:residualJacobianOutside")
    add("residual-wrong-count.trlook.json", variant(residual=residual[:-3]), "malformed")
    add("tone-wrong-count.trlook.json", variant(tone=tone[:-1] ), "malformed")
    add("residual-size-unsupported.trlook.json", variant(extra={"residual": '{"size":10,"values":[0]}'}), "malformed")
    add("unknown-key.trlook.json", variant(extra={"amount": "50"}), "malformed")
    add("missing-matrix.trlook.json", variant(drop=["matrix"]), "missing")
    add("duplicate-key.trlook.json", variant().replace(b'"style":', b'"id":"test.other","style":', 1), "malformed")
    add("newer-format.trlook.json", variant(format_version=2), "unsupportedVersion")
    add("too-many-digits.trlook.json", variant().replace(b'"matrix":[[1.1,', b'"matrix":[[1.1000000001,', 1), "badNumber")
    add("number-as-string.trlook.json", variant().replace(b'"matrix":[[1.1,', b'"matrix":[["1.1",', 1), "badNumber")
    add("qualified-without-evidence.trlook.json", variant(status="qualified"), "malformed")
    add("bad-id.trlook.json", variant(look_id="Test Look"), "malformed")
    add("deep-nesting.trlook.json", variant(extra={"style": "[[[[[[[1]]]]]]]"}), "limitExceeded")
    add("not-utf8.trlook.json", variant().replace(b"TEST HOSTILE", b"TEST \xff\xfeSTILE", 1), "malformed")
    add("trailing-bytes.trlook.json", variant() + b"{}", "malformed")
    add("nan-token.trlook.json", variant().replace(b'"matrix":[[1.1,', b'"matrix":[[NaN,', 1), "malformed")
    add("too-large.trlook.json", b"{" + b" " * (MAX_BYTES + 8) + b"}", "tooLarge")
    return out


MARGIN_OFFSET = 0.001


def stored(values):
    """The Float32 values a reader holds after these numbers were written with number_text."""
    return [f32(float(number_text(x))) for x in values]


def margin_looks():
    """The Jacobian rule's two marginal pairs (N = 9): name -> (bytes, expected outcome, the region that decides,
    the eigenvalue aimed at there). Every matrix of a table is I + scale * (something), so each region's smallest
    eigenvalue is 1 + scale * (its value at scale 1, minus 1): the scale is solved for the deciding region.

      cube   the hue twist kept to the midtones: its smallest eigenvalue is inside the cube; outside it stays
             near 1. Accepted at JACOBIAN_MARGIN + MARGIN_OFFSET, refused (residualJacobian) at - MARGIN_OFFSET.
      face   the bump on the face blue = 1: inside the cube it stays well above the margin; the region "b1" is
             accepted at + MARGIN_OFFSET and refused (residualJacobianOutside) at - MARGIN_OFFSET.

    The accepted one of each pair is above the margin everywhere; the refused one is below it in exactly one of
    the 27 regions (the cube, 6 faces, 12 edges, 8 corners). Every other rule passes for all four."""
    n = 9
    out = {}
    twist = windowed_twist_residual(n, 150.0, 0.20, 0.25)
    bump = face_bump_residual(n, BUMP_RED, BUMP_GREEN)
    for kind, base, region, refusal, slope in (
            ("cube", twist, "cube", "invalidTable:residualJacobian", jacobian_min_eigenvalue(stored(twist), n) - 1.0),
            ("face", bump, "b1", "invalidTable:residualJacobianOutside", boundary_region_eigenvalues(stored(bump), n)["b1"] - 1.0)):
        for side, target, outcome in (("accepted", JACOBIAN_MARGIN + MARGIN_OFFSET, "ok"), ("refused", JACOBIAN_MARGIN - MARGIN_OFFSET, refusal)):
            scale = (target - 1.0) / slope
            data = look_document("test.margin", "TEST MARGIN (synthetic)", "perChannel", TEST_MATRIX, test_tone(), [scale * x for x in base], n,
                                 method="synthetic table scaled to the Jacobian rule's margin; not fitted to any camera")
            out[f"jacobian-{kind}-{side}.trlook.json"] = (data, outcome, region, target)
    return out


def region_eigenvalues(residual, n):
    """{region: smallest eigenvalue} for all 27 regions: "cube" and the 26 outside it."""
    regions = boundary_region_eigenvalues(residual, n)
    regions["cube"] = jacobian_min_eigenvalue(residual, n)
    return regions


def residual_of(data):
    """The stored residual table and its size, read straight from a look document this file wrote."""
    document = json.loads(data.decode("utf-8"))
    return [f32(x) for x in document["residual"]["values"]], document["residual"]["size"]


def manifest_document(rows):
    """camera-looks.json (schema 1) for these (path, look bytes, substitutes) rows."""
    looks = []
    for path, data, substitutes in rows:
        look = read_look(data)
        looks.append({
            "applicability": {"decoderVersions": look["decoderVersions"], "make": look["make"], "model": look["model"],
                              "providerID": look["providerID"], "sourceKinds": look["sourceKinds"]},
            "displayName": look["displayName"], "id": look["id"], "license": look["license"], "path": path,
            "qualification": {"evidence": look["evidence"], "status": look["qualificationStatus"]}, "sha256": look["sha256"],
            "source": look["source"], "style": look["style"], "substitutes": substitutes, "version": look["version"],
        })
    return (json.dumps({"looks": looks, "schemaVersion": 1}, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")


SAMPLE_INPUTS = [
    [0.18, 0.18, 0.18], [0.45, 0.30, 0.22], [0.60, 0.05, 0.03], [0.03, 0.06, 0.40], [-0.02, 0.50, 1.30],
    [1.0, 1.0, 1.0], [0.0, 0.0, 0.0], [0.002, 0.001, 0.0005], [0.9, 0.95, 0.2], [1.2, 1.1, 1.05], [-0.05, -0.01, 0.02],
    [0.25, 0.25, 0.75], [0.5, 0.25, 0.25], [0.3, 0.6, 0.6], [1e-7, 2e-7, 5e-8],
]

# The sheet's indicative outputs for TEST-LOOK-A (operator sheet section 4; Float64 tables there).
SHEET_FIXTURES = [
    ([0.18, 0.18, 0.18], [0.177997941, 0.177997941, 0.177997941]),
    ([0.45, 0.30, 0.22], [0.520393736, 0.296650249, 0.190535956]),
    ([0.60, 0.05, 0.03], [0.846035918, 0.011934496, 0.007353220]),
    ([0.03, 0.06, 0.40], [0.005566194, 0.039425693, 0.545211634]),
    ([-0.02, 0.50, 1.30], [-0.112772956, 0.571018118, 1.624795069]),
    ([1.0, 1.0, 1.0], [1.0, 1.0, 1.0]),
    ([0.0, 0.0, 0.0], [0.0, 0.0, 0.0]),
]


def hostile_twist_n9():
    """The twist on the 9-node grid (150 degrees at radius 0.20): refused by the Jacobian rule alone. A fuzz seed."""
    return look_document("test.hostile", "TEST HOSTILE (synthetic)", "perChannel", TEST_MATRIX, test_tone(), twist_residual(9, 150.0, 0.20), 9)


def fixture_files():
    """relative path under Tests/Fixtures -> bytes, for every committed look fixture."""
    files = {}
    a17, b17, a9, ident = look_a(17), look_b(17), look_a(9, version=2), identity_look(9)
    files["camera-looks/valid/test.synthetic.a/1.trlook.json"] = a17
    files["camera-looks/valid/test.synthetic.b/1.trlook.json"] = b17
    files["camera-looks/valid/test.synthetic.a/2.trlook.json"] = a9
    files["camera-looks/valid/test.synthetic.identity/1.trlook.json"] = ident
    files["camera-looks/valid/camera-looks.json"] = manifest_document([
        ("test.synthetic.a/1.trlook.json", a17, []), ("test.synthetic.b/1.trlook.json", b17, []),
        ("test.synthetic.a/2.trlook.json", a9, []), ("test.synthetic.identity/1.trlook.json", ident, []),
    ])
    hostile = hostile_looks()
    expected = {"valid": {}, "hostile": {}, "margin": {}}
    for name, (data, outcome) in sorted(hostile.items()):
        if name != "too-large.trlook.json":          # generated in the tests; 2 MiB of spaces is not committed
            files[f"camera-looks/hostile/{name}"] = data
        expected["hostile"][name] = outcome
    for path in ("test.synthetic.a/1.trlook.json", "test.synthetic.b/1.trlook.json", "test.synthetic.a/2.trlook.json",
                 "test.synthetic.identity/1.trlook.json"):
        data = files[f"camera-looks/valid/{path}"]
        look = read_look(data)
        expected["valid"][path] = {
            "sha256": look["sha256"], "bytes": len(data), "id": look["id"], "version": look["version"],
            "toneMode": look["toneMode"], "residualSize": look["residualSize"], "minimumFoldRatio": look["minimumFoldRatio"],
            "minimumSymmetricEigenvalue": look["minimumSymmetricEigenvalue"],
            "minimumBoundaryEigenvalue": look["minimumBoundaryEigenvalue"],
            "samples": [{"in": v, "encoded": look_encoded(v, look), "out": look_apply(v, look)} for v in SAMPLE_INPUTS],
        }
    margins = margin_looks()
    for name, (data, outcome, region, _) in sorted(margins.items()):
        files[f"camera-looks/margin/{name}"] = data
        residual, size = residual_of(data)
        low, high = fold_ratios(residual, size)
        regions = region_eigenvalues(residual, size)
        expected["margin"][name] = {
            "outcome": outcome, "region": region, "regionEigenvalue": regions[region],
            "minimumSymmetricEigenvalue": regions["cube"],
            "minimumBoundaryEigenvalue": min(value for key, value in regions.items() if key != "cube"),
            "failingRegions": sorted(key for key, value in regions.items() if not value > JACOBIAN_MARGIN),
            "minimumFoldRatio": low, "maximumFoldRatio": high}
    files["camera-looks/expected.json"] = (json.dumps(expected, indent=1, sort_keys=True) + "\n").encode("utf-8")
    files["camera-looks/README.txt"] = (
        "Synthetic, project-made camera look fixtures (S18a). Made by Tests/IndependentVerifier/s18_look.py generate\n"
        "from the formulas of the S18 operator sheet, section 4 (TEST-LOOK-A/B and the identity look) and one hostile\n"
        "file per validation rule; margin/ holds the Jacobian rule's two pairs (inside the cube, and outside it on\n"
        "the face blue = 1), each one look just above the margin (accepted) and one just below (refused). They contain no camera, Canon or Adobe data and are never bundled in the app:\n"
        "the app loads a look folder only when launched with -TRCameraLookTestDirectory <path> together with a\n"
        "uitest preferences suite (ADR-083 item 2). expected.json holds the independent reader's outcome for each\n"
        "file and, for the valid looks, OP-LOOK-1 evaluations computed by the Python reference (Float64, Float32\n"
        "tables). The Swift reader and evaluator must agree with it.\n").encode("utf-8")
    # Fuzz seeds: the identity look, TEST-LOOK-A at N = 9, and three hostile files (wrong counts,
    # a non-monotone curve, a folded residual), all small.
    files["fuzz-seeds/camera-look/01-identity-n9.json"] = ident
    files["fuzz-seeds/camera-look/02-test-look-a-n9.json"] = a9
    files["fuzz-seeds/camera-look/03-wrong-count.json"] = hostile["residual-wrong-count.trlook.json"][0]
    files["fuzz-seeds/camera-look/04-tone-not-monotone.json"] = hostile["tone-not-monotone.trlook.json"][0]
    files["fuzz-seeds/camera-look/05-residual-folded.json"] = hostile["residual-folded.trlook.json"][0]
    files["fuzz-seeds/camera-look/06-test-look-b-n9.json"] = look_b(9)
    files["fuzz-seeds/camera-look/07-residual-twist-n9.json"] = hostile_twist_n9()
    files["fuzz-seeds/camera-look/08-jacobian-inside-n9.json"] = margins["jacobian-cube-accepted.trlook.json"][0]
    files["fuzz-seeds/camera-look/09-outside-cube-n9.json"] = hostile["residual-outside-cube.trlook.json"][0]
    files["fuzz-seeds/camera-look/10-jacobian-face-accepted-n9.json"] = margins["jacobian-face-accepted.trlook.json"][0]
    return files


# ---------------------------------------------------------------- the luminance floor (ADR-086, rule G)

def _solve_for_luminance(w, channel, target):
    """w with its `channel` replaced so that the luminance is `target`."""
    out = list(w)
    out[channel] = 0.0
    out[channel] = (target - luminance(out)) / LUMA[channel]
    return out


def luminance_floor_checks(look, rnd, check):
    """TEST-LOOK-B (toneMode luminance) at the floor F = 2^-20, on triples that are already through the matrix.
    T-LK-4 in the encoded domain (pairs 1e-6 apart, limit 1e-5) with the pairs straddling Y = F; dark out-of-gamut
    pairs 1e-9 linear apart straddling F; the sign of a negative luminance; the bit-identity above the floor."""
    f = LUMINANCE_FLOOR

    def lam(value):
        return decode(tone_eval(encode(value), look["tone"]))

    # T-LK-4 across Y = F. Bases have Y = F (to rounding): near-neutral dark triples and dark out-of-gamut ones
    # (red and blue drawn in [-0.05, 0.6], green solved); each has two partners within 1e-6 encoded per
    # channel, one on each side of the base.
    worst, straddling, pairs = 0.0, 0, 0
    for index in range(3000):
        if index % 2 == 0:
            base = _solve_for_luminance([f * (1.0 + (rnd() - 0.5) * 8.0) for _ in range(3)], int(rnd() * 3), f)
        else:
            # Red and blue drawn, green (the heaviest weight) solved: every channel stays within about [-0.3, 0.6].
            base = _solve_for_luminance([rnd() * 0.65 - 0.05 for _ in range(3)], 1, f)
        encoded = [encode(x) for x in base]
        step = [(rnd() - 0.5) * 2e-6 for _ in range(3)]
        u = stages_after_matrix(base, look)
        for sign in (1.0, -1.0):
            partner = [decode(encoded[c] + sign * step[c]) for c in range(3)]
            pairs += 1
            straddling += (luminance(partner) > f) != (luminance(base) > f)
            worst = max(worst, max(abs(p - q) for p, q in zip(u, stages_after_matrix(partner, look))))
    check("T-LK-4 (luminance) across Y = F: encoded pairs 1e-6 apart stay within 1e-5", worst <= 1e-5 and straddling >= pairs // 4,
          f"worst {worst:.3e} encoded over {pairs} pairs, {straddling} of them on opposite sides of the floor")

    # Dark out-of-gamut pairs 1e-9 linear apart, one just below and one just above the floor (the review's case:
    # the old shift rule stepped by up to 0.42 encoded here).
    worst, old_worst = 0.0, 0.0
    for _ in range(20000):
        below = _solve_for_luminance([rnd() * 0.65 - 0.05 for _ in range(3)], 1, f - 0.5e-9)
        above = [x + 1e-9 for x in below]
        if not (luminance(below) <= f < luminance(above)):
            continue
        jump = max(abs(p - q) for p, q in zip(stages_after_matrix(below, look), stages_after_matrix(above, look)))
        worst = max(worst, jump)
        # The replaced rule (every channel shifted by Lambda(F) - F below the floor), for the size of what changed.
        shifted = [encode(x + lam(f) - f) for x in below]
        target = lam(luminance(above))
        kept = [encode(x * (max(target, 0.0) / luminance(above)) + min(target, 0.0)) for x in above]
        old_worst = max(old_worst, max(abs(p - q) for p, q in zip(shifted, kept)))
    check("dark out-of-gamut pairs 1e-9 apart straddling F: continuous (limit 1e-5 encoded)", worst <= 1e-5,
          f"worst jump {worst:.3e} encoded (the replaced shift rule: {old_worst:.3e} before the residual)")

    # A negative luminance keeps its sign: below the floor the luminance is scaled by the floor's gain.
    gain = max(lam(f), 0.0) / f
    kept, worst = True, 0.0
    for _ in range(2000):
        w = _solve_for_luminance([rnd() * 0.6 - 0.3 for _ in range(3)], 1, -rnd() * 0.2 - 1e-9)
        y = luminance(w)
        mapped = luminance_rule_g(w, y, lam)
        kept = kept and y < 0 and luminance(mapped) < 0 and mapped == luminance_floor_branch(w, lam)
        worst = max(worst, abs(luminance(mapped) - gain * y))
    check("rule G keeps the sign of a negative luminance (Y' = gain(F) Y below the floor)", kept and worst <= 1e-15 and gain > 0,
          f"gain at the floor {gain:.9f}, worst |Y' - gain Y| {worst:.1e}")

    # Above the floor the rule is the expression it always was, bit for bit; at the floor the two sides meet.
    same = True
    for _ in range(4000):
        w = [rnd() * 1.4 - 0.2 for _ in range(3)]
        y = luminance(w)
        if y <= f:
            continue
        target = lam(y)
        scale, offset = max(target, 0.0) / y, min(target, 0.0)
        same = same and luminance_rule_g(w, y, lam) == [x * scale + offset for x in w]
    check("above the floor rule G is the former ratio-preserving expression bit for bit", same)
    neutral = stages_after_matrix([0.0, 0.0, 0.0], look)
    check("black is exactly 0 after the luminance mode and the residual", neutral == [0.0, 0.0, 0.0], f"{neutral}")


# ---------------------------------------------------------------- T-LK-7 helpers

GENERATED_LOOKS = 100


def _stage(table, n, q):
    delta = residual_eval(q, table, n)
    return [q[c] + delta[c] for c in range(3)]


def line_reversals(table, n, p, q, steps):
    """(count, lowest) of the residual stage's steps along p -> q whose projection on the line's direction is
    below -1e-6, and the lowest such projection."""
    d = [q[c] - p[c] for c in range(3)]
    length = math.sqrt(sum(x * x for x in d)) or 1.0
    count, lowest, previous = 0, math.inf, None
    for step in range(steps + 1):
        u = _stage(table, n, [p[c] + d[c] * step / steps for c in range(3)])
        if previous is not None:
            projection = sum((u[c] - previous[c]) * d[c] for c in range(3)) / length
            lowest = min(lowest, projection)
            count += projection < -1e-6
        previous = u
    return count, lowest


def line_margin_violations(table, n, p, q, steps):
    """The steps along p -> q that break <u(b) - u(a), b - a> >= JACOBIAN_MARGIN |b - a|^2 (1e-12 of slack)."""
    d = [q[c] - p[c] for c in range(3)]
    squared = sum(x * x for x in d) / (steps * steps)
    count, previous = 0, None
    for step in range(steps + 1):
        u = _stage(table, n, [p[c] + d[c] * step / steps for c in range(3)])
        if previous is not None:
            count += sum((u[c] - previous[c]) * d[c] for c in range(3)) / steps < JACOBIAN_MARGIN * squared - 1e-12
        previous = u
    return count


def generated_residual(index, rnd):
    """One of five families of N = 9 residual tables, exactly 0 on the diagonal, from the seeded generator: a hue
    twist, the sheet's test residual scaled, a smooth low-frequency chroma field, node noise, and the bump on
    the face blue = 1 (the family the rule outside the cube decides)."""
    n = 9
    family = index % 5
    if family == 4:
        return face_bump_residual(n, BUMP_RED, BUMP_GREEN, 0.3 + rnd() * 0.7)
    if family == 0:
        return twist_residual(n, 60.0 + rnd() * 120.0, 0.08 + rnd() * 0.22, 0.5 + rnd() * 0.5)
    if family == 1:
        scale = rnd() * 9.0 - 6.0
        return [max(-RESIDUAL_LIMIT, min(RESIDUAL_LIMIT, scale * x)) for x in test_residual(n)]
    out = []
    amplitude = rnd() * (0.25 if family == 2 else 0.08)
    phase = [rnd() * 2 * math.pi for _ in range(9)]
    frequency = [1 + int(rnd() * 3) for _ in range(9)]
    for r in range(n):
        for g in range(n):
            for b in range(n):
                if r == g == b:
                    out.extend((0.0, 0.0, 0.0))
                    continue
                t = (r / (n - 1), g / (n - 1), b / (n - 1))
                if family == 2:
                    mu = sum(t) / 3
                    chroma = math.sqrt(sum((x - mu) ** 2 for x in t))
                    value = [amplitude * chroma * math.sin(frequency[c * 3] * math.pi * t[0] + phase[c * 3])
                             * math.cos(frequency[c * 3 + 1] * math.pi * t[1] + phase[c * 3 + 1])
                             * math.sin(frequency[c * 3 + 2] * math.pi * t[2] + phase[c * 3 + 2]) for c in range(3)]
                else:
                    value = [amplitude * (rnd() - 0.5) for _ in range(3)]
                out.extend(max(-RESIDUAL_LIMIT, min(RESIDUAL_LIMIT, x)) for x in value)
    return out


# ---------------------------------------------------------------- self-test

def self_test():
    failures = []

    def check(name, ok, detail=""):
        print(("PASS " if ok else "FAIL ") + name + (f" ({detail})" if detail else ""))
        if not ok:
            failures.append(name)

    check("TR-C published values", abs(TRC_TOE - 12.919990891366) < 1e-9 and abs(encode(0.18) - 0.461356129500) < 1e-11
          and abs(encode(1.0) - 1.0) < 1e-15 and abs(TRC_BREAK_ENCODED - 0.040449907483) < 1e-11)
    worst = max(abs(decode(encode(x / 1000.0 - 0.2)) - (x / 1000.0 - 0.2)) for x in range(1801))
    check("TR-C round trip on [-0.2, 1.6]", worst < 1e-14, f"{worst:.1e}")

    a = read_look(look_a(17))
    b = read_look(look_b(17))
    ident = read_look(identity_look(9))
    worst = max(abs(got - want) for v, expect in SHEET_FIXTURES for got, want in zip(look_apply(v, a), expect))
    check("T-LK-1 TEST-LOOK-A equals the sheet's indicative outputs within 1e-6 linear", worst <= 1e-6, f"worst {worst:.2e}")
    check("fold ratio of TEST-LOOK-A (sheet: 1.0488)", abs(a["minimumFoldRatio"] - 1.0488) < 5e-4, f"{a['minimumFoldRatio']:.4f}")
    r17 = test_residual(17)
    check("fold ratio of the -6x residual is below 0 (sheet: -0.0024)", abs(fold_ratios([-6 * x for x in r17], 17)[0] + 0.0024) < 5e-4)
    check("fold ratio of the -2x residual (sheet: 0.3479)", abs(fold_ratios([-2 * x for x in r17], 17)[0] - 0.3479) < 5e-4)

    ulp = 2.0 ** -23
    worst = 0.0
    for look in (a, b):
        for step in range(3001):
            t = -0.1 + 1.5 * step / 3000
            out = look_apply([t, t, t], look)
            worst = max(worst, (max(out) - min(out)) / max(abs(out[0]), 2.0 ** -126))
    check("T-LK-2 neutral ramp stays neutral within 2 Float32 ulp (relative)", worst <= 2 * ulp, f"worst relative spread {worst:.2e}")
    white, black = look_apply([1.0, 1.0, 1.0], a), look_apply([0.0, 0.0, 0.0], a)
    check("T-LK-3 white and black are fixed points (TEST-LOOK-A, perChannel)",
          max(abs(x - 1) for x in white) <= ulp and max(abs(x) for x in black) == 0.0, f"{white} {black}")
    white, black = look_apply([1.0, 1.0, 1.0], b), look_apply([0.0, 0.0, 0.0], b)
    check("T-LK-3 white and black are fixed points (TEST-LOOK-B, luminance; black exactly 0 under rule G, ADR-086)",
          max(abs(x - 1) for x in white) <= ulp and max(abs(x) for x in black) == 0.0, f"{white} {black}")
    worst = max(abs(got - want) / max(abs(want), 2.0 ** -126) for v in SAMPLE_INPUTS for got, want in zip(look_apply(v, ident), v))
    check("T-LK-3 the identity look returns its input within 1 Float32 ulp", worst <= ulp, f"{worst:.2e}")

    # T-LK-4: continuity across e = 0, e = 1 and tetrahedron faces (pairs 1e-6 apart, deterministic).
    state = 18

    def rnd():
        nonlocal state
        state = (state * 6364136223846793005 + 1442695040888963407) % (1 << 64)
        return (state >> 11) / float(1 << 53)

    worst = 0.0
    for _ in range(8000):
        base = [rnd() * 1.6 - 0.3 for _ in range(3)]
        kind = int(rnd() * 5)
        if kind == 0:
            base[int(rnd() * 3)] = 0.0                       # the range end e = 0
        elif kind == 1:
            base[int(rnd() * 3)] = 1.0                       # the range end e = 1
        elif kind == 2:
            first = int(rnd() * 3)
            base[(first + 1) % 3] = base[first]              # a tetrahedron face (two equal coordinates)
        elif kind == 3:
            base[int(rnd() * 3)] = int(rnd() * 17) / 16.0    # a cell boundary of the 17-node table
        other = [x + (rnd() - 0.5) * 2e-6 for x in base]
        worst = max(worst, max(abs(p - q) for p, q in zip(table_stages(base, a), table_stages(other, a))))
    check("T-LK-4 continuity at e = 0, e = 1, across faces and cells (encoded pairs 1e-6 apart)", worst <= 1e-5,
          f"worst {worst:.2e} encoded")

    # T-LK-7 (projection form): along 200 random lines in the unit cube of the residual stage (q -> q + R(q)) the
    # output moves continuously and never doubles back: its projection on the line's direction does not reverse
    # by more than 1e-6. With the Jacobian rule this is a theorem for every accepted look, in the stronger form
    # <u(b) - u(a), b - a> >= margin |b - a|^2 for consecutive samples, which is what is asserted. (The sheet's
    # first wording, "no channel reverses", holds only for separable maps: a channel the line barely moves in
    # follows the other two through the residual. Its count on TEST-LOOK-A is printed as a NOTE.)
    def residual_stage(q):
        delta = residual_eval(q, a["residual"], a["residualSize"])
        return [q[c] + delta[c] for c in range(3)]

    violations, literal, jump = 0, 0, 0.0
    for _ in range(200):
        p, q = [rnd() for _ in range(3)], [rnd() for _ in range(3)]
        d = [q[c] - p[c] for c in range(3)]
        length = math.sqrt(sum(x * x for x in d)) or 1.0
        previous = None
        for step in range(201):
            u = residual_stage([p[c] + d[c] * step / 200 for c in range(3)])
            if previous is not None:
                jump = max(jump, max(abs(x - y) for x, y in zip(u, previous)))
                advance = sum((u[c] - previous[c]) * d[c] for c in range(3)) / 200
                if advance / (length / 200) < -1e-6 or advance < JACOBIAN_MARGIN * (length / 200) ** 2 - 1e-12:
                    violations += 1
                literal += sum(1 for c in range(3) if (u[c] - previous[c]) * (1 if d[c] >= 0 else -1) < -1e-6)
            previous = u
    # T-LK-4, the table's own planes. Cell boundaries and tetrahedron faces are planes of the residual table's
    # coordinates (t, after the tone table); a base set in e (above) lands on a node plane only at e = 0, 0.5 and 1,
    # and on a face only in cells of the diagonal. So they are straddled here in q: a point on a node plane k/(N - 1),
    # or with two equal fractions in any cell, and a partner within 1e-6. Same limit.
    cells = a["residualSize"] - 1
    worst = 0.0
    for index in range(8000):
        q = [rnd() for _ in range(3)]
        axis = int(rnd() * 3)
        if index % 2 == 0:
            q[axis] = int(rnd() * (cells + 1)) / cells
        else:
            other_axis = (axis + 1) % 3
            fraction = q[axis] * cells - math.floor(q[axis] * cells)
            q[other_axis] = (math.floor(q[other_axis] * cells) + fraction) / cells
        partner = [min(1.0, max(0.0, x + (rnd() - 0.5) * 2e-6)) for x in q]
        worst = max(worst, max(abs(p - r) for p, r in zip(residual_stage(q), residual_stage(partner))))
    check("T-LK-4 the residual stage across its own cell boundaries and tetrahedron faces (q pairs 1e-6 apart)", worst <= 1e-5,
          f"worst {worst:.2e} encoded")
    check("T-LK-7 along 200 lines the output never doubles back (projection on the line, 1e-6; and the margin form)", violations == 0,
          f"{violations}")
    check("T-LK-7 along 200 lines the output moves continuously (step of 1/200 of a line)", jump <= 0.02, f"largest step {jump:.4f}")
    print(f"NOTE T-LK-7 the sheet's first wording (every channel, each in its own direction): {literal} reversals above 1e-6 on TEST-LOOK-A")
    luminance_floor_checks(b, rnd, check)

    # The Jacobian rule (section 1): the four valid looks, the counter-example and the marginal pair.
    for label, look in (("TEST-LOOK-A (N = 17)", a), ("TEST-LOOK-B (N = 17)", b), ("the identity look", ident), ("TEST-LOOK-A (N = 9)", read_look(look_a(9, version=2)))):
        check(f"Jacobian rule: {label} is far inside the margin", look["minimumSymmetricEigenvalue"] > 0.9,
              f"smallest eigenvalue {look['minimumSymmetricEigenvalue']:.6f}")
    check("Jacobian rule: TEST-LOOK-A's smallest eigenvalue is the review's 0.977", abs(a["minimumSymmetricEigenvalue"] - 0.9773) < 5e-4)
    twist, size = residual_of(hostile_looks()["residual-twist.trlook.json"][0])
    low, high = fold_ratios(twist, size)
    eigenvalue = jacobian_min_eigenvalue(twist, size)
    check("the hue twist passes the range, neutral and fold rules (review: fold 0.441...1.502)",
          max(abs(x) for x in twist) <= RESIDUAL_LIMIT and abs(low - 0.441) < 1e-3 and abs(high - 1.502) < 1e-3
          and all(twist[((d * size + d) * size + d) * 3 + c] == 0 for d in range(size) for c in range(3)), f"fold {low:.4f}...{high:.4f}")
    check("the hue twist's smallest eigenvalue is the review's -0.714 (refused by the Jacobian rule)", abs(eigenvalue + 0.714) < 1e-3, f"{eigenvalue:.6f}")
    reversals, lowest = line_reversals(twist, size, [0.5 - 0.12, 0.5 + 0.12, 0.5], [0.5 + 0.12, 0.5 - 0.12, 0.5], 400)
    check("the hue twist doubles back along the review's line through it", reversals > 0 and lowest < -1e-4, f"{reversals} reversals, lowest step {lowest:.2e}")
    for label, look in (("TEST-LOOK-A (N = 17)", a), ("TEST-LOOK-B (N = 17)", b), ("the identity look", ident), ("TEST-LOOK-A (N = 9)", read_look(look_a(9, version=2)))):
        check(f"Jacobian rule outside the cube: {label} is far inside the margin", look["minimumBoundaryEigenvalue"] > 0.9,
              f"smallest eigenvalue over the 26 regions {look['minimumBoundaryEigenvalue']:.6f}")
    regions = boundary_region_eigenvalues(a["residual"], 17)
    check("the 26 regions outside the cube: 6 faces, 12 edges, 8 corners (corners are the identity)",
          len(regions) == 26 and sorted(len(key) // 2 for key in regions) == [1] * 6 + [2] * 12 + [3] * 8
          and all(value == 1.0 for key, value in regions.items() if len(key) == 6))
    check("the hue twist is refused inside the cube first (and would be refused outside too)",
          outcome_of(hostile_looks()["residual-twist.trlook.json"][0]) == "invalidTable:residualJacobian" and clamped_min_eigenvalue(twist, 17) < 0,
          f"outside {clamped_min_eigenvalue(twist, 17):.4f}")

    # Fine inside the cube, folding outside it: the bump on the face blue = 1.
    bump, size = residual_of(hostile_looks()["residual-outside-cube.trlook.json"][0])
    regions = region_eigenvalues(bump, size)
    low, high = fold_ratios(bump, size)
    failing = sorted(key for key, value in regions.items() if not value > JACOBIAN_MARGIN)
    check("the face bump passes every rule inside the cube and fails outside it on the region b1 only",
          regions["cube"] > JACOBIAN_MARGIN and failing == ["b1"] and regions["b1"] < 0 and FOLD_RANGE[0] <= low and high <= FOLD_RANGE[1]
          and max(abs(x) for x in bump) <= RESIDUAL_LIMIT
          and outcome_of(hostile_looks()["residual-outside-cube.trlook.json"][0]) == "invalidTable:residualJacobianOutside",
          f"cube {regions['cube']:.4f}, b1 {regions['b1']:.4f}, fold {low:.3f}...{high:.3f}")
    inside_reversals = sum(line_reversals(bump, size, [0.3 + rnd() * 0.5, 0.2 + rnd() * 0.6, rnd()], [0.3 + rnd() * 0.5, 0.2 + rnd() * 0.6, rnd()], 80)[0]
                           for _ in range(300))
    outside_lines = [([0.4 + rnd() * 0.3, 0.2 + rnd() * 0.6, 1.02 + rnd() * 0.4], [0.4 + rnd() * 0.3, 0.2 + rnd() * 0.6, 1.02 + rnd() * 0.4])
                     for _ in range(600)]
    outside = [line_reversals(bump, size, p, q, 80) for p, q in outside_lines]
    check("the face bump never doubles back inside the cube and does beyond blue = 1",
          inside_reversals == 0 and sum(count for count, _ in outside) > 0,
          f"inside 0 reversals on 300 lines; outside {sum(1 for count, _ in outside if count)} of 600 lines reverse, lowest step "
          f"{min(lowest for _, lowest in outside):.2e}")

    for name, (data, outcome, region, target) in sorted(margin_looks().items()):
        residual, size = residual_of(data)
        low, high = fold_ratios(residual, size)
        regions = region_eigenvalues(residual, size)
        failing = sorted(key for key, value in regions.items() if not value > JACOBIAN_MARGIN)
        others = min(value for key, value in regions.items() if key != region)
        check(f"margin {name}: region {region} is at {target:.3f} within 2e-5, every other region is above the margin, outcome {outcome}",
              abs(regions[region] - target) <= 2e-5 and others > JACOBIAN_MARGIN + 0.05 and failing == ([] if outcome == "ok" else [region])
              and FOLD_RANGE[0] <= low and high <= FOLD_RANGE[1] and max(abs(x) for x in residual) <= RESIDUAL_LIMIT
              and outcome_of(data) == outcome,
              f"{region} {regions[region]:.6f}; inside the cube {regions['cube']:.6f}; outside "
              f"{min(value for key, value in regions.items() if key != 'cube'):.6f}; fold {low:.4f}...{high:.4f}; {outcome_of(data)}")

    # T-LK-7 for every accepted look: generated residual tables (N = 9) go through the reader; each accepted one
    # must keep the margin form on random lines whose ends are drawn in [-0.5, 1.5]^3, so most of them leave the
    # cube. Tables the other rules accept and a Jacobian rule refuses are counted, with how many of them show a
    # reversal on the same lines (why the rules are needed).
    accepted, refused_inside, refused_outside, refused_other, reversing, broken, leaving = 0, 0, 0, 0, 0, 0, 0
    for index in range(GENERATED_LOOKS):
        residual = generated_residual(index, rnd)
        outcome = outcome_of(look_document("test.generated", "TEST GENERATED (synthetic)", "perChannel", TEST_MATRIX, test_tone(), residual, 9))
        table = stored(residual)
        lines = [([rnd() * 2 - 0.5 for _ in range(3)], [rnd() * 2 - 0.5 for _ in range(3)]) for _ in range(24)]
        if outcome == "ok":
            accepted += 1
            for p, q in lines:
                leaving += any(not 0 <= x <= 1 for x in p + q)
                if line_margin_violations(table, 9, p, q, 60) > 0:
                    broken += 1
        elif outcome in ("invalidTable:residualJacobian", "invalidTable:residualJacobianOutside"):
            refused_inside += outcome == "invalidTable:residualJacobian"
            refused_outside += outcome == "invalidTable:residualJacobianOutside"
            if any(line_reversals(table, 9, p, q, 60)[0] > 0 for p, q in lines):
                reversing += 1
        else:
            refused_other += 1
    check(f"T-LK-7 holds for every accepted generated look, on lines that leave the cube too ({accepted} accepted of {GENERATED_LOOKS})",
          broken == 0 and accepted >= GENERATED_LOOKS // 5 and refused_inside >= 1 and refused_outside >= 1 and leaving >= accepted * 12,
          f"{broken} lines broke the margin form ({leaving} of {accepted * 24} lines leave the cube); refused by the Jacobian rule inside "
          f"the cube {refused_inside}, outside it {refused_outside} ({reversing} of those reverse on 24 random lines); refused by "
          f"another rule {refused_other}")

    files = fixture_files()
    hostile = hostile_looks()
    for name, (data, outcome) in sorted(hostile.items()):
        got = outcome_of(data)
        check(f"T-LK-6 hostile {name} -> {outcome}", got == outcome, got)
    for path, data in sorted(files.items()):
        if "/valid/" in path and path.endswith(".trlook.json"):
            check(f"valid fixture {path}", outcome_of(data) == "ok" and len(data) <= MAX_BYTES, f"{len(data)} bytes")
    sizes = [len(data) for path, data in files.items() if path.startswith("fuzz-seeds/")]
    check("fuzz seeds fit the libFuzzer max length (65,536 bytes)", max(sizes) <= 65536, f"largest {max(sizes)}")
    tampered = tamper_bytes(files["camera-looks/valid/test.synthetic.a/1.trlook.json"])
    check("a look altered by one byte has another SHA-256",
          hashlib.sha256(tampered).hexdigest() != a["sha256"] and len(tampered) == len(files["camera-looks/valid/test.synthetic.a/1.trlook.json"]))
    print("s18_look self-test:", "FAIL" if failures else "PASS", f"({len(failures)} failed)")
    return 1 if failures else 0


def tamper_bytes(data):
    """The same file with one digit of the tone curve changed (still JSON; another hash)."""
    marker = data.index(b'"toneCurve":[') + len(b'"toneCurve":[') + 40
    index = next(i for i in range(marker, len(data)) if data[i:i + 1].isdigit() and data[i:i + 1] != b"9")
    return data[:index] + bytes([data[index] + 1]) + data[index + 1:]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("self-test")
    generate = sub.add_parser("generate")
    generate.add_argument("--root", required=True)
    generate.add_argument("--check", action="store_true")
    read = sub.add_parser("read")
    read.add_argument("file")
    folder = sub.add_parser("test-folder")
    folder.add_argument("--out", required=True)
    folder.add_argument("--make", required=True)
    folder.add_argument("--model", required=True)
    folder.add_argument("--provider", default="apple.cirawfilter")
    folder.add_argument("--decoders", default="8")
    tamper = sub.add_parser("tamper")
    tamper.add_argument("source")
    tamper.add_argument("destination")
    args = parser.parse_args()

    if args.command == "self-test":
        return self_test()
    if args.command == "generate":
        base = os.path.join(args.root, "Tests", "Fixtures")
        different = 0
        for relative, data in sorted(fixture_files().items()):
            path = os.path.join(base, relative)
            if args.check:
                try:
                    with open(path, "rb") as handle:
                        same = handle.read() == data
                except OSError:
                    same = False
                if not same:
                    different += 1
                    print("DIFFERENT", relative)
                continue
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "wb") as handle:
                handle.write(data)
            print("wrote", relative, len(data))
        return 1 if different else 0
    if args.command == "read":
        with open(args.file, "rb") as handle:
            data = handle.read()
        try:
            look = read_look(data)
            print(json.dumps({"outcome": "ok", "sha256": look["sha256"], "id": look["id"], "version": look["version"],
                              "minimumFoldRatio": look["minimumFoldRatio"]}, sort_keys=True))
        except LookError as error:
            print(json.dumps({"outcome": error.outcome, "detail": error.detail}, sort_keys=True))
        return 0
    if args.command == "test-folder":
        decoders = tuple(part for part in args.decoders.split(",") if part)
        a = look_a(17, make=args.make, model=args.model, provider=args.provider, decoders=decoders)
        b = look_b(17, make=args.make, model=args.model, provider=args.provider, decoders=decoders)
        rows = [("test.synthetic.a/1.trlook.json", a, []), ("test.synthetic.b/1.trlook.json", b, [])]
        for path, data, _ in rows:
            target = os.path.join(args.out, path)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as handle:
                handle.write(data)
        with open(os.path.join(args.out, "camera-looks.json"), "wb") as handle:
            handle.write(manifest_document(rows))
        print(json.dumps({"folder": os.path.basename(os.path.normpath(args.out)),
                          "looks": {path: hashlib.sha256(data).hexdigest() for path, data, _ in rows}}, sort_keys=True))
        return 0
    if args.command == "tamper":
        with open(args.source, "rb") as handle:
            data = handle.read()
        with open(args.destination, "wb") as handle:
            handle.write(tamper_bytes(data))
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
