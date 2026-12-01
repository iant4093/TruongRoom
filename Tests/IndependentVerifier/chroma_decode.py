#!/usr/bin/env python3
"""V162's scoring decoder for subsampled-chroma HEIC: the coded Y′CbCr planes with bilinear chroma reconstruction.

Disclosed post-result scoring change (lease 12). After the gui-r25 result (heic/10/srgb pb-canon_eos_r7_01, PSNR 38.61
against the predeclared 39 dB), the user chose on 2026-11-01 option 1, "smooth colour, disclosed": the independent
scoring decoder reconstructs 4:2:0 chroma with bilinear (smooth) upsampling, as real viewers do. The 39 dB floor and
every other limit stay. Before this change V162 scored pillow-heif's RGB output, whose libheif conversion reconstructs
10-bit 4:2:0 chroma close to nearest-neighbour; that decode is kept as a report-only comparison column.

How a HEIC is read here (independent of Apple; ImageIO takes no part in scoring):
  * libheif (the copy bundled with the pinned pillow-heif, via ctypes) decodes the primary image to its coded Y′CbCr
    planes (grid tiles assembled by libheif, libde265 as the HEVC decoder): no colour conversion, no upsampling;
  * the chroma sample location is the file's own when it signals one: a `cloc` property (libheif), else the HEVC SPS
    VUI `chroma_sample_loc_type_top_field` (parsed here from `hvcC`). When none is signalled (ImageIO's HEICs), the
    scored reconstruction is centre-sited, as real viewers do (ADR-114 item 4, the user's wording); the spec-literal
    type 0 that H.265 E.3.1 infers is a report-only column. 4:2:2 chroma is horizontally co-sited (H.265);
  * each chroma plane is upsampled bilinearly to the luma grid at that location (edge samples repeated);
  * Y′CbCr → R′G′B′ with the file's `nclx` matrix coefficients and range (H.273 equations), clipped to [0, 1], kept
    as float32 (no re-quantisation).
AVIF needs no change: Pillow's AVIF decoder (libavif + libyuv) already reconstructs chroma bilinearly
(test_chroma_decode.py asserts it on a chroma step).

  chroma_decode.py <file.heic> …   prints the planes' facts (depth, subsampling, matrix, range, location and its source)
"""

import ctypes
import glob
import json
import os
import struct
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import numpy as np  # noqa: E402

import isobmff_boxes  # noqa: E402

# Chroma sample position inside the 2×2 luma block, in luma samples from its top-left sample (H.273 ChromaSampleLocType).
LOCATION_OFFSETS = {0: (0.0, 0.5), 1: (0.5, 0.5), 2: (0.0, 0.0), 3: (0.5, 0.0), 4: (0.0, 1.0), 5: (0.5, 1.0)}
# nclx matrix_coefficients → (Kr, Kb) (H.273 Table 4).
MATRICES = {1: (0.2126, 0.0722), 5: (0.299, 0.114), 6: (0.299, 0.114), 9: (0.2627, 0.0593)}
# ADR-114 item 4: an unsignalled 4:2:0 chroma location is scored centre-sited (type 1), as real viewers do; the
# spec-literal H.265 E.3.1 inference (type 0) is a report-only column. The two straddle the floor on gui-r25's r7_01
# (38.52 at type 0, 40.16 centre-sited); the choice follows the user's wording ("as real viewers do"), not the result.
UNSIGNALLED_LOCATION = 1
SPEC_INFERRED_LOCATION = 0
HEIF_COLORSPACE_YCBCR = 0
HEIF_CHROMA = {1: (1, 1), 2: (1, 0), 3: (0, 0)}  # heif_chroma_420 / 422 / 444 → (sub_x, sub_y)


class HeifError(ctypes.Structure):
    _fields_ = [("code", ctypes.c_int), ("subcode", ctypes.c_int), ("message", ctypes.c_char_p)]


class Nclx(ctypes.Structure):  # struct heif_color_profile_nclx: the leading fields read here
    _fields_ = [("version", ctypes.c_uint8), ("color_primaries", ctypes.c_int), ("transfer_characteristics", ctypes.c_int),
                ("matrix_coefficients", ctypes.c_int), ("full_range_flag", ctypes.c_uint8)]


_LIB = None


def libheif():
    """The libheif bundled with the pinned pillow-heif (the same library its RGB decode uses)."""
    global _LIB
    if _LIB is not None:
        return _LIB
    import pillow_heif
    found = sorted(glob.glob(os.path.join(os.path.dirname(pillow_heif.__file__), ".dylibs", "libheif*.dylib")) +
                   glob.glob(os.path.join(os.path.dirname(pillow_heif.__file__), "..", "pillow_heif.libs", "libheif*")))
    if not found:
        raise RuntimeError("pillow-heif's bundled libheif not found")
    lib = ctypes.CDLL(found[0])
    for name in ("heif_context_read_from_file", "heif_context_get_primary_image_handle", "heif_decode_image",
                 "heif_image_handle_get_nclx_color_profile", "heif_context_encode_image", "heif_context_write_to_file",
                 "heif_context_get_encoder_for_format", "heif_image_create", "heif_encoder_set_lossless",
                 "heif_image_set_nclx_color_profile", "heif_image_add_plane"):
        getattr(lib, name).restype = HeifError
    lib.heif_get_version.restype = ctypes.c_char_p
    lib.heif_context_alloc.restype = ctypes.c_void_p
    lib.heif_context_free.argtypes = [ctypes.c_void_p]
    lib.heif_context_read_from_file.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p]
    lib.heif_context_get_primary_image_handle.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    lib.heif_decode_image.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p), ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    lib.heif_image_handle_get_nclx_color_profile.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.POINTER(Nclx))]
    lib.heif_nclx_color_profile_free.argtypes = [ctypes.c_void_p]
    lib.heif_image_get_chroma_format.argtypes = [ctypes.c_void_p]
    lib.heif_image_has_chroma_location.argtypes = [ctypes.c_void_p]
    lib.heif_image_get_chroma_location.argtypes = [ctypes.c_void_p]
    lib.heif_image_get_chroma_location.restype = ctypes.c_uint8
    for name in ("heif_image_get_width", "heif_image_get_height", "heif_image_get_bits_per_pixel_range"):
        getattr(lib, name).argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.heif_image_get_plane_readonly2.restype = ctypes.c_void_p
    lib.heif_image_get_plane_readonly2.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)]
    lib.heif_image_get_plane2.restype = ctypes.c_void_p
    lib.heif_image_get_plane2.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)]
    lib.heif_image_release.argtypes = [ctypes.c_void_p]
    lib.heif_image_handle_release.argtypes = [ctypes.c_void_p]
    _LIB = lib
    return lib


def _check(error, what):
    if error.code:
        raise RuntimeError(f"libheif {what}: {(error.message or b'').decode('utf-8', 'replace')}")


# ---- HEVC SPS: chroma_sample_loc_type (H.265 7.3.2.2 and E.2.1), standard library only -------------------------

class _Bits:
    def __init__(self, data):
        self.data, self.at = data, 0

    def u(self, count):
        value = 0
        for _ in range(count):
            if self.at >= len(self.data) * 8:
                raise ValueError("SPS ends early")
            value = (value << 1) | ((self.data[self.at >> 3] >> (7 - (self.at & 7))) & 1)
            self.at += 1
        return value

    def ue(self):
        zeros = 0
        while self.u(1) == 0:
            zeros += 1
            if zeros > 31:
                raise ValueError("Exp-Golomb code too long")
        return (1 << zeros) - 1 + self.u(zeros)

    def se(self):
        code = self.ue()
        return (code + 1) // 2 if code & 1 else -(code // 2)


def _rbsp(nal):
    out, zeros = bytearray(), 0
    for byte in nal:
        if zeros >= 2 and byte == 3:
            zeros = 0
            continue
        out.append(byte)
        zeros = zeros + 1 if byte == 0 else 0
    return bytes(out)


def sps_vui(nal):
    """{chromaFormatIdc, vui, colour: (format, full, primaries, transfer, matrix) or None, chromaLocation: int or None}."""
    bits = _Bits(_rbsp(nal)[2:])
    bits.u(4)
    sub_layers = bits.u(3)
    bits.u(1)
    bits.u(96)  # general profile, tier and level
    if sub_layers:
        present = [(bits.u(1), bits.u(1)) for _ in range(sub_layers)]
        for _ in range(sub_layers, 8):
            bits.u(2)
        for profile, level in present:
            if profile:
                bits.u(88)
            if level:
                bits.u(8)
    bits.ue()
    chroma_format = bits.ue()
    if chroma_format == 3:
        bits.u(1)
    bits.ue()
    bits.ue()
    if bits.u(1):  # conformance window
        for _ in range(4):
            bits.ue()
    bits.ue()
    bits.ue()
    poc_bits = bits.ue() + 4
    ordering = bits.u(1)
    for _ in range(0 if ordering else sub_layers, sub_layers + 1):
        bits.ue()
        bits.ue()
        bits.ue()
    for _ in range(6):
        bits.ue()
    if bits.u(1) and bits.u(1):  # scaling lists enabled, data present
        for size in range(4):
            for _ in range(0, 6, 3 if size == 3 else 1):
                if not bits.u(1):
                    bits.ue()
                else:
                    if size > 1:
                        bits.se()
                    for _ in range(min(64, 1 << (4 + (size << 1)))):
                        bits.se()
    bits.u(1)
    bits.u(1)
    if bits.u(1):  # PCM
        bits.u(8)
        bits.ue()
        bits.ue()
        bits.u(1)
    short_term = bits.ue()
    if short_term:
        raise ValueError(f"{short_term} short-term reference picture sets (not parsed)")
    if bits.u(1):
        for _ in range(bits.ue()):
            bits.u(poc_bits)
            bits.u(1)
    bits.u(1)
    bits.u(1)
    facts = {"chromaFormatIdc": chroma_format, "vui": False, "colour": None, "chromaLocation": None}
    if not bits.u(1):
        return facts
    facts["vui"] = True
    if bits.u(1) and bits.u(8) == 255:
        bits.u(32)
    if bits.u(1):
        bits.u(1)
    if bits.u(1):
        video_format, full = bits.u(3), bits.u(1)
        facts["colour"] = (video_format, full) + ((bits.u(8), bits.u(8), bits.u(8)) if bits.u(1) else ())
    if bits.u(1):
        facts["chromaLocation"] = bits.ue()
        bits.ue()
    return facts


def hvcc_sps_facts(path):
    """The SPS facts of every `hvcC` property in the file (they must agree)."""
    with open(path, "rb") as handle:
        buffer = handle.read()
    found = []

    def walk(start, end, depth):
        for kind, s, e in isobmff_boxes.iter_boxes(buffer, start, end):
            if kind == b"meta" and depth == 0:
                walk(s + 4, e, 1)
            elif kind in (b"iprp", b"ipco") and depth >= 1:
                walk(s, e, depth + 1)
            elif kind == b"hvcC":
                payload, at = buffer[s:e], 23
                for _ in range(payload[22]):
                    nal_type, count = payload[at] & 63, struct.unpack(">H", payload[at + 1:at + 3])[0]
                    at += 3
                    for _ in range(count):
                        length = struct.unpack(">H", payload[at:at + 2])[0]
                        if nal_type == 33:
                            found.append(sps_vui(payload[at + 2:at + 2 + length]))
                        at += 2 + length

    walk(0, len(buffer), 0)
    return found


# ---- planes, upsampling, matrix -----------------------------------------------------------------------------------

def heif_planes(path):
    """The primary image's coded Y′CbCr planes and the facts needed to convert them."""
    lib = libheif()
    context = lib.heif_context_alloc()
    handle, image = ctypes.c_void_p(), ctypes.c_void_p()
    try:
        _check(lib.heif_context_read_from_file(context, path.encode(), None), "read")
        _check(lib.heif_context_get_primary_image_handle(context, ctypes.byref(handle)), "primary image")
        nclx = ctypes.POINTER(Nclx)()
        sps = None
        if lib.heif_image_handle_get_nclx_color_profile(handle, ctypes.byref(nclx)).code == 0:
            matrix, full = nclx.contents.matrix_coefficients, nclx.contents.full_range_flag
            primaries, transfer = nclx.contents.color_primaries, nclx.contents.transfer_characteristics
            lib.heif_nclx_color_profile_free(nclx)
            colour_source = "nclx"
        else:
            # No `colr nclx`: the coded stream's own colour description applies (HEIF; H.265 VUI).
            sps = hvcc_sps_facts(path)
            described = {facts["colour"] for facts in sps if facts["colour"] and len(facts["colour"]) == 5}
            if len(described) != 1:
                raise RuntimeError("no nclx box and no single HEVC VUI colour description")
            _, full, primaries, transfer, matrix = described.pop()
            colour_source = "HEVC SPS VUI"
        _check(lib.heif_decode_image(handle, ctypes.byref(image), HEIF_COLORSPACE_YCBCR, 99, None), "decode to Y′CbCr")
        chroma = lib.heif_image_get_chroma_format(image)
        if chroma not in HEIF_CHROMA:
            raise RuntimeError(f"chroma format {chroma} is not Y′CbCr 4:2:0/4:2:2/4:4:4")
        planes, depth = [], None
        for channel in range(3):
            width, height = lib.heif_image_get_width(image, channel), lib.heif_image_get_height(image, channel)
            bits = lib.heif_image_get_bits_per_pixel_range(image, channel)
            depth = depth or bits
            stride = ctypes.c_size_t()
            pointer = lib.heif_image_get_plane_readonly2(image, channel, ctypes.byref(stride))
            raw = np.ctypeslib.as_array((ctypes.c_uint8 * (stride.value * height)).from_address(pointer)).reshape(height, stride.value)
            planes.append((raw.view("<u2") if bits > 8 else raw)[:, :width].copy())
        if lib.heif_image_has_chroma_location(image):
            location, source = int(lib.heif_image_get_chroma_location(image)), "cloc property"
        else:
            sps = sps if sps is not None else hvcc_sps_facts(path)
            signalled = {facts["chromaLocation"] for facts in sps}
            if len(signalled) > 1:
                raise RuntimeError(f"the hvcC SPSs disagree on the chroma location: {sorted(signalled, key=str)}")
            value = signalled.pop() if signalled else None
            location, source = (value, "HEVC SPS VUI") if value is not None else (None, "not signalled")
    finally:
        if image:
            lib.heif_image_release(image)
        if handle:
            lib.heif_image_handle_release(handle)
        lib.heif_context_free(context)
    sub_x, sub_y = HEIF_CHROMA[chroma]
    return {"planes": planes, "depth": depth, "subsampling": (sub_x, sub_y), "matrix": matrix, "fullRange": bool(full),
            "primaries": primaries, "transfer": transfer, "colourSource": colour_source, "chromaLocation": location, "chromaLocationSource": source,
            "libheif": lib.heif_get_version().decode()}


def _axis_weights(size, chroma_size, factor, offset):
    """Indices and weights so that out[x] = (1 − w)·c[i0] + w·c[i1] with c sampled at luma positions factor·j + offset."""
    if factor == 1:
        index = np.arange(size)
        return index, index, np.zeros(size, dtype=np.float32)
    position = (np.arange(size, dtype=np.float64) - offset) / factor
    first = np.floor(position)
    weight = (position - first).astype(np.float32)
    first = first.astype(np.int64)
    return np.clip(first, 0, chroma_size - 1), np.clip(first + 1, 0, chroma_size - 1), weight


def upsample(plane, height, width, sub_x, sub_y, offset_x, offset_y):
    """Bilinear reconstruction of a chroma plane on the luma grid (separable; edge samples repeated)."""
    plane = plane.astype(np.float32)
    top, bottom, wy = _axis_weights(height, plane.shape[0], 1 + sub_y, offset_y)
    rows = plane[top] * (1 - wy)[:, None] + plane[bottom] * wy[:, None]
    left, right, wx = _axis_weights(width, plane.shape[1], 1 + sub_x, offset_x)
    return rows[:, left] * (1 - wx)[None, :] + rows[:, right] * wx[None, :]


def to_rgb(luma, cb, cr, depth, matrix, full):
    """Y′CbCr (float planes on one grid) → R′G′B′ float32 in [0, 1] (H.273, equations for the nclx matrix)."""
    if matrix not in MATRICES:
        raise RuntimeError(f"matrix_coefficients {matrix} is not supported here")
    kr, kb = MATRICES[matrix]
    kg = 1.0 - kr - kb
    if full:
        peak = float((1 << depth) - 1)
        y = luma / peak
        pb, pr = (cb - (1 << (depth - 1))) / peak, (cr - (1 << (depth - 1))) / peak
    else:
        unit = float(1 << (depth - 8))
        y = (luma - 16 * unit) / (219 * unit)
        pb, pr = (cb - 128 * unit) / (224 * unit), (cr - 128 * unit) / (224 * unit)
    r = y + 2 * (1 - kr) * pr
    b = y + 2 * (1 - kb) * pb
    g = (y - kr * r - kb * b) / kg
    return np.clip(np.stack([r, g, b], axis=-1), 0.0, 1.0).astype(np.float32)


def reconstruct(facts, planes, location):
    """(R′G′B′ float32 H×W×3 in [0, 1], [offset_x, offset_y]): chroma upsampled bilinearly at `location`."""
    luma, cb, cr = planes
    sub_x, sub_y = facts["subsampling"]
    offset_x, offset_y = LOCATION_OFFSETS.get(location, (None, None))
    if offset_x is None:
        raise RuntimeError(f"chroma location {location} is not defined")
    if sub_x and not sub_y:
        offset_x, offset_y = 0.0, 0.0  # 4:2:2: horizontally co-sited (H.265 defines it; no location applies)
    height, width = luma.shape
    cb_full = upsample(cb, height, width, sub_x, sub_y, offset_x, offset_y)
    cr_full = upsample(cr, height, width, sub_x, sub_y, offset_x, offset_y)
    return to_rgb(luma.astype(np.float32), cb_full, cr_full, facts["depth"], facts["matrix"], facts["fullRange"]), [offset_x, offset_y]


def decode_heif_variants(path):
    """[(R′G′B′, facts, reportOnly)] of a HEIC (ADR-114 item 4). The scored reconstruction uses the signalled chroma
    location, or centre siting (type 1) when none is signalled, as real viewers do (ImageIO, libheif's bilinear
    converter, libyuv). When none is signalled, H.265 E.3.1's inferred type 0 is added as a report-only column."""
    facts = heif_planes(path)
    planes = facts.pop("planes")
    sub_x, sub_y = facts["subsampling"]
    facts["chroma"] = {(1, 1): "4:2:0", (1, 0): "4:2:2", (0, 0): "4:4:4"}[(sub_x, sub_y)]
    signalled = facts["chromaLocation"] is not None
    found = []
    for location, role, report_only in ([(facts["chromaLocation"], "signalled", False)] if signalled else
                                        [(UNSIGNALLED_LOCATION, "centre siting (not signalled; as real viewers do)", False),
                                         (SPEC_INFERRED_LOCATION, "type 0 inferred by H.265 E.3.1 (not signalled)", True)]):
        rgb, offsets = reconstruct(facts, planes, location)
        found.append((rgb, dict(facts, location=location, locationRule=role, offsets=offsets), report_only))
    return found


def decode_heif_bilinear(path):
    """The scored reconstruction alone: (R′G′B′ float32 H×W×3 in [0, 1], facts)."""
    rgb, facts, _ = decode_heif_variants(path)[0]
    return rgb, facts


if __name__ == "__main__":
    for name in sys.argv[1:]:
        facts = heif_planes(name)
        planes = facts.pop("planes")
        facts["planeShapes"] = [list(p.shape) for p in planes]
        print(json.dumps({"file": name, **facts}, sort_keys=True))
