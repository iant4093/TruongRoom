"""The output size of an export under schema-2 `resize` settings (S21 brief 3.2), standard library only.

Written from the brief, separately from the Swift code (PhotoDomain/Export/ResizeSpec.swift), in
exact rational arithmetic. The independent verifier computes every expected output size with it
(V159), from the frozen job intent and the original's oriented size:

  long edge L           s = L / long            short edge S     s = S / short
  width & height W x H  s = min(W / w, H / h)   (fit inside)
  dimensions A x B      s = min(max(A, B) / long, min(A, B) / short)   (orientation-free)
  megapixels M          s = sqrt(M * 10^6 / (w * h)), 1 MP = 1,000,000 px
  percentage p          s = p / 100

With Don't enlarge, s >= 1 keeps the photo's own size. Otherwise the constrained side is exact and
the other is floor(d * s + 1/2), at least 1 and never above its bound; megapixels floor both sides
(so w * h <= M * 10^6); a percentage rounds both. Lengths in inches and centimetres are converted
with the settings' ppi (1 in = ppi px; 1 cm = ppi / 2.54 px), rounded half up. Enlarging beyond 4x
or a side over 16,384 px is refused, never reduced. ADR-115 area review D-3 (2026-11-02): there is
no output megapixel limit any more (S21b's 62 MP cap predated ADR-102's any-size export).
"""

from fractions import Fraction
import math
import sys

sys.dont_write_bytecode = True

MAXIMUM_SIDE = 16_384
MAXIMUM_ENLARGEMENT = 4



class ResizeRefused(Exception):
    """The settings cannot be applied to a photo of this size (never silently reduced)."""


def _fraction(value):
    """A settings number (int, str, Decimal or float as written in canonical JSON) as a Fraction."""
    if isinstance(value, Fraction):
        return value
    if isinstance(value, float):
        return Fraction(repr(value))
    return Fraction(str(value))


def _round_half_up(value):
    return math.floor(value + Fraction(1, 2))


def to_pixels(value, unit, ppi):
    """A length in `unit` (px, in, cm) as whole pixels at `ppi`, rounded half up, at least 1."""
    amount = _fraction(value)
    if unit == "px":
        pixels = amount
    elif unit == "in":
        pixels = amount * ppi
    elif unit == "cm":
        pixels = amount * ppi * Fraction(100, 254)
    else:
        raise ValueError(f"unknown unit {unit!r}")
    return max(1, _round_half_up(pixels))


def target_size(width, height, resize):
    """The output size of a `width` x `height` photo under a schema-2 `resize` object.

    `resize` is {"mode", "a", "b", "unit", "dontEnlarge", "ppi"}. Returns (w, h). Raises
    ResizeRefused when the result would be enlarged beyond 4x or exceed 16,384 px a side.
    """
    mode = resize.get("mode", "none")
    if mode == "none":
        return width, height
    unit = resize.get("unit", "px")
    ppi = int(resize.get("ppi", 240))
    dont_enlarge = bool(resize.get("dontEnlarge", True))
    a, b = resize.get("a"), resize.get("b")
    long0, short0 = max(width, height), min(width, height)
    landscape = width >= height

    def clamp(value, upper=None):
        value = max(1, value)
        return value if upper is None else min(value, upper)

    if mode == "longEdge":
        bound = to_pixels(a, unit, ppi)
        scale = Fraction(bound, long0)
        long1, short1 = bound, clamp(_round_half_up(short0 * scale), bound)
        w, h = (long1, short1) if landscape else (short1, long1)
    elif mode == "shortEdge":
        bound = to_pixels(a, unit, ppi)
        scale = Fraction(bound, short0)
        short1, long1 = bound, clamp(_round_half_up(long0 * scale))
        w, h = (long1, short1) if landscape else (short1, long1)
    elif mode == "widthHeight":
        box_w, box_h = to_pixels(a, unit, ppi), to_pixels(b, unit, ppi)
        scale_w, scale_h = Fraction(box_w, width), Fraction(box_h, height)
        if scale_w <= scale_h:
            scale = scale_w
            w, h = box_w, clamp(_round_half_up(height * scale), box_h)
        else:
            scale = scale_h
            w, h = clamp(_round_half_up(width * scale), box_w), box_h
    elif mode == "dimensions":
        first, second = to_pixels(a, unit, ppi), to_pixels(b, unit, ppi)
        box_long, box_short = max(first, second), min(first, second)
        scale_long, scale_short = Fraction(box_long, long0), Fraction(box_short, short0)
        if scale_long <= scale_short:
            scale = scale_long
            long1, short1 = box_long, clamp(_round_half_up(short0 * scale), box_short)
        else:
            scale = scale_short
            long1, short1 = clamp(_round_half_up(long0 * scale), box_long), box_short
        w, h = (long1, short1) if landscape else (short1, long1)
    elif mode == "megapixels":
        if unit != "px":
            raise ValueError("megapixels has no unit")
        target = _fraction(a) * 1_000_000
        scale = None
        if target >= width * height and dont_enlarge:
            return width, height
        if target > MAXIMUM_ENLARGEMENT * MAXIMUM_ENLARGEMENT * width * height:
            raise ResizeRefused("enlarging more than 4x is not offered")
        w = clamp(math.isqrt(math.floor(target * width / height)))
        h = clamp(math.isqrt(math.floor(target * height / width)))
    elif mode == "percent":
        if unit != "px":
            raise ValueError("percent has no unit")
        scale = _fraction(a) / 100
        w, h = clamp(_round_half_up(width * scale)), clamp(_round_half_up(height * scale))
    else:
        raise ValueError(f"unknown resize mode {mode!r}")

    if scale is not None:
        if scale >= 1 and dont_enlarge:
            return width, height
        if scale > MAXIMUM_ENLARGEMENT:
            raise ResizeRefused("enlarging more than 4x is not offered")
    if w > MAXIMUM_SIDE or h > MAXIMUM_SIDE:
        raise ResizeRefused("a side would exceed 16,384 px")
    return w, h


if __name__ == "__main__":
    import json

    for line in sys.stdin:
        line = line.strip()
        if line:
            case = json.loads(line)
            try:
                print(json.dumps(list(target_size(case["width"], case["height"], case["resize"]))))
            except ResizeRefused as refusal:
                print(json.dumps({"refused": str(refusal)}))
