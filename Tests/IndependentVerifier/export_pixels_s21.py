#!/usr/bin/env python3
"""V162: pixel agreement of S21 exports against an independent oracle (S21 brief section 6.5).

Runs in the pinned test-only venv (numpy, Pillow with its AVIF plugin, tifffile, and pillow-heif
when installed; never shipped). For every selected succeeded export item it:

1. reads the item, its configuration's settings (export_intent.py, either intent schema), its
   frozen revision's recipe (parsed here: EV from the `exposure` operation, the pinned decoder),
   the catalog orientation and the original's location, with read-only SQL;
2. renders the original with `export_oracle <spec>` (Tests/ExportOracle: CIRAWFilter at defaults,
   float32 extended linear Rec.2020, oriented by the provider) in its own process, once per
   original, and applies 2^EV;
3. applies the output stage of the item's frozen settings with output_stage_reference.py (numpy,
   written separately from the Swift code): the output size from the resize rule; OP-RESIZE-1
   (the Lanczos-3 taps of Pillow's float mode, checked against Pillow itself once per run, with
   the V1 anti-ringing clamp chosen by E-RS1), then OP-OUTPUT-SHARPEN-1. Original size without
   sharpening is the identity. S21c: a watermarked item's mark is masked out here (the layer
   recorded in its provenance, whose placement and composite verify_watermark_s21c.py checks
   against an unwatermarked export: V110, V111);
4. converts to the item's output space **analytically**: the Rec.2020 → target matrix from the
   published chromaticities (Bradford to D50 for ProPhoto), a per-channel clip to [0, 1], and the
   transfer curve — the inverse of the file's own embedded ICC curve when it has one (V160 has
   already asserted that this profile is the declared space), else the declared curve (sRGB for
   an sRGB AVIF and for every enumerated JPEG XL);
5. quantizes round-half-to-even to the raster depth and compares with what the second decoders
   read, in 512-row chunks.

Second decoders and their stated limits:
  JPEG   Pillow (libjpeg-turbo)                                   independent of ImageIO
  TIFF   tifffile                                                 independent
  PNG    8-bit: Pillow (libpng); 16-bit: png_reader.py (standard library) on the top 256 rows,
         exactly, plus ImageIO in a separate process for the whole frame (Apple's decoder)
  HEIC   the coded Y′CbCr planes (libheif + libde265 from the pinned pillow-heif, via chroma_decode.py) with
         bilinear chroma reconstruction at the file's chroma location and the nclx matrix; pillow-heif's own RGB
         decode is a report-only column (see the scoring change below); without pillow-heif the item is NOT RUN
         ("independent decoder missing", ADR-114 item 1, ADR-115 D-8): ImageIO no longer stands in for it
  AVIF   Pillow (libavif + dav1d), which returns 8 bits, and ImageIO in a separate process for the
         10-bit precision; the two disagree by 0.7–0.96/255 on 10-bit files (Q17), reported per item
  JXL    djxl from the pinned build (not independent of libjxl) and ImageIO in a separate process

PREDECLARED tolerances (S21 brief 6.5; from Q17 and S06; fixed before any S21a output existed):
  lossless 16-bit (TIFF, PNG, JPEG XL)   max |Δ| ≤ 64 LSB16, mean |Δ| ≤ 8, |bias| ≤ 4 per channel
  lossless 8-bit                         max |Δ| ≤ 1, ≤ 1 % of samples at 1, |bias| ≤ 0.05/255
  JPEG q90                               PSNR ≥ 35 dB, mean ΔE00 ≤ 3.0
  HEIC q90 8-bit / 10-bit                PSNR ≥ 36 / ≥ 39 dB
  AVIF q90 8-bit / 10-bit                PSNR ≥ 36 / ≥ 38 dB
  JPEG XL quality 90 (distance 1.0)      PSNR ≥ 36 dB, mean ΔE00 ≤ 2.5
  every lossy file                       |bias| ≤ 1.0/255 per channel
DISCLOSED POST-RESULT SCORING CHANGE (lease 12; made after the gui-r25 result, user-approved): after heic/10/srgb
pb-canon_eos_r7_01 scored PSNR 38.61 against the predeclared 39 dB, the user chose on 2026-11-01 option 1, "smooth
colour, disclosed": the independent scoring decoder reconstructs 4:2:0 chroma with bilinear (smooth) upsampling, as
real viewers do; the 39 dB floor and every other limit stay. It applies to every subsampled-chroma file V162 decodes:
HEIC 4:2:0/4:2:2 is scored on chroma_decode.py's bilinear reconstruction (before: pillow-heif's RGB, whose libheif
conversion reconstructs 10-bit 4:2:0 chroma close to nearest-neighbour; kept as a report-only column). ADR-114 item 4:
a signalled chroma location is honoured; an unsignalled one (ImageIO's HEICs) is reconstructed centre-sited, as real
viewers do, with H.265's inferred type 0 as a second report-only column; the two readings straddle the floor on
gui-r25's r7_01 (38.52 vs 40.16) and the choice follows the user's wording, not the result. AVIF needs no
change: Pillow's decoder (libavif + libyuv) already reconstructs chroma bilinearly (test_chroma_decode.py). ImageIO
takes no new part in scoring.
PSNR is on the 8-bit scale; ΔE00 is on a stride-4 subsample (declared). The lossy thresholds are
for quality 90: an item at another quality is reported with `scored: false` for PSNR and ΔE00 and
judged on bias only. A tolerance that cannot be measured is BLOCKED, never re-scored.
Stated limitation: the CIRAWFilter decode is shared with the app.
Output size (ADR-115 D-10): every item's file size (this parser) must equal the oracle render's size put through the
resize rule (`outputSize`), else the item FAILs; the hook takes V159's expected size for a RAW without a crop tag from
it. An item NOT RUN (above) makes the run NOT RUN unless another item FAILs.
DISCLOSED POST-RESULT SCORING CHANGE ADR-122 (user decision 2026-11-03, after S21b RU-4's resized R7 portrait JPEG q90 scored
31.05 dB / ΔE00 4.19 against the full-size lines): a RESIZED lossy item (JPEG, HEIC, AVIF, lossy JPEG XL) is judged
against a reference encode of the verifier's own expected codes (the oracle through the output stage and the item's
encoding, quantized exactly as compare() does), written with the app's encoder implementation (ImageIO via `export_oracle
encode`; libjxl via `--jxl-reference`), quality, subsampling and profile, decoded by the same scored decoders:
PSNR(app) ≥ PSNR(reference) − 0.5 dB, mean ΔE00(app) ≤ mean ΔE00(reference) + 0.5, PSNR(app) ≥ 28 dB, bias unchanged.
The absolute lines above stay for full-size items and are report-only columns for resized rows. A reference that cannot
be made, or whose profile/nclx/subsampling differ from the app file's, makes the item NOT RUN (adr122_reference.py).

  export_pixels_s21.py --oracle <export_oracle> --package <catalog.trcat> --root <folder> [--root …]
                       --source-root NAME=PATH … --evidence <dir> [--djxl <ThirdParty/bin/djxl>]
                       [--jxl-reference <jxl_reference>] [--job <uuid>] [--limit N] [--keep] [--oracle-cache <dir>]

`--oracle-cache` keeps each original's oracle render (388 MB of float32 for a 32 MP frame) in
<dir>, keyed by the original's SHA-256, orientation and decoder, so a run of many jobs over the
same two photos renders each once. The caller owns and removes that folder.

Exit status: 0 PASS, 1 FAIL, 2 setup error, 3 NOT RUN (an item could not be judged and none failed). Writes
<evidence>/verification-v104.json.
"""

import argparse
import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import uuid

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import adr122_reference  # noqa: E402  (ADR-122: standard library only at import)
import export_intent  # noqa: E402
import builtin_lens  # noqa: E402  (ADR-101: the frozen revision's recorded built-in lens correction)
import export_output_size  # noqa: E402
import isobmff_boxes  # noqa: E402
import png_reader  # noqa: E402
import verify_exports_s21 as structure  # noqa: E402

try:
    import numpy as np
    import PIL
    from PIL import Image
    import tifffile
except ImportError as error:  # pragma: no cover - setup error
    print(f"setup error: {error} (run inside the pinned S21a venv)", file=sys.stderr)
    sys.exit(2)
try:
    import pillow_heif
except ImportError:
    pillow_heif = None

import output_stage_reference as stage_reference  # noqa: E402  (needs numpy)
import chroma_decode  # noqa: E402  (needs numpy; HEIC's scoring decoder since the 2026-11-01 scoring change)

Image.MAX_IMAGE_PIXELS = None
BAND = 512
PNG16_STRIP_ROWS = 256
DELTA_E_STRIDE = 4
# Lease 12: the disclosed post-result scoring change (recorded in every report).
SCORING_CHANGE = {
    "id": "lease12-subsampled-chroma-bilinear", "postResult": True, "afterResult": "gui-r25 heic/10/srgb pb-canon_eos_r7_01 PSNR 38.61 < 39",
    "decidedBy": "user", "decided": "2026-11-01", "choice": "option 1, \"smooth colour, disclosed\"",
    "rule": "subsampled HEIC (4:2:0/4:2:2) is scored on its Y′CbCr planes with bilinear chroma at the signalled chroma location, "
            "else centre-sited as real viewers do (ADR-114 item 4), and the nclx matrix (chroma_decode.py); report-only columns: "
            "H.265's inferred type 0 (when unsignalled) and pillow-heif's RGB; AVIF unchanged (Pillow/libavif already bilinear); "
            "no limit changed",
    "disclosure": "the two siting readings straddle the floor on gui-r25 r7_01 (type 0 38.52, centre 40.16); the choice follows "
                  "the user's wording (\"as real viewers do\"), not the result"}

TOLERANCES = {
    "lossless16": {"maxAbs": 64, "meanAbs": 8.0, "bias": 4.0},
    "lossless8": {"maxAbs": 1, "fractionAtOne": 0.01, "bias": 0.05},
    "jpeg": {"psnr": 35.0, "meanDeltaE00": 3.0},
    "heic8": {"psnr": 36.0}, "heic10": {"psnr": 39.0},
    "avif8": {"psnr": 36.0}, "avif10": {"psnr": 38.0},
    "jxl": {"psnr": 36.0, "meanDeltaE00": 2.5},
    "lossyBias": 1.0, "scoredQuality": 90, "deltaEStride": DELTA_E_STRIDE,
}


# ---- color math (numpy), from the published chromaticities -----------------------------------

def matrix(encoding):
    """Linear Rec.2020 (D65) → the encoding's linear RGB."""
    space = structure.SPACES[encoding]
    rec2020 = np.array(structure.rgb_to_xyz(structure.SPACES["rec2020-bt709"]["primaries"], structure.D65))
    target = np.array(structure.rgb_to_xyz(space["primaries"], space["white"]))
    adapt = np.eye(3)
    if space["white"] != structure.D65:
        adapt = np.array(structure.bradford(structure.xy_to_xyz(structure.D65), structure.xy_to_xyz(space["white"])))
    return np.linalg.solve(target, adapt @ rec2020)


def analytic_oetf(curve):
    if curve == "srgb":
        return lambda v: np.where(v <= 0.0031308, 12.92 * v, 1.055 * np.power(np.maximum(v, 0), 1 / 2.4) - 0.055)
    if curve == "bt709":
        return lambda v: np.where(v < 0.018, 4.5 * v, 1.099 * np.power(np.maximum(v, 0), 0.45) - 0.099)
    gamma = structure.CURVE_GAMMA[curve]
    return lambda v: np.power(np.maximum(v, 0), 1 / gamma)


def icc_oetf(icc):
    """The inverse of an ICC profile's (identical) channel curves, or None when it is not parametric."""
    curves = icc.get("trc", {}) if icc else {}
    red = curves.get("rTRC")
    if red is None or any(curves.get(name) != red for name in ("gTRC", "bTRC")):
        return None
    if red.get("type") == "curv" and "gamma" in red:
        gamma = red["gamma"]
        return lambda v: np.power(np.maximum(v, 0), 1 / gamma)
    if red.get("type") == "curv" and red.get("table"):
        # Lease 12: a sampled curve (macOS 27's sRGB profile): its inverse by interpolation of the monotonic table.
        table = np.asarray(red["table"], dtype=np.float64)
        grid = np.linspace(0.0, 1.0, len(table))
        return lambda v: np.interp(np.clip(v, 0.0, 1.0), table, grid)
    if red.get("type") != "para":
        return None
    p = red["parameters"]
    function = red["function"]
    if function == 0:
        return lambda v: np.power(np.maximum(v, 0), 1 / p[0])
    if function in (3, 4):
        g, a, b, c, d = p[:5]
        e, f = (p[5], p[6]) if function == 4 else (0.0, 0.0)
        knee = c * d + f
        return lambda v: np.where(v < knee, (v - f) / c, (np.power(np.maximum(v - e, 0), 1 / g) - b) / a)
    return None


def eotf_from(oetf):
    """Numerical inverse of a monotonic OETF on [0, 1] (a 65,536-entry table; for ΔE00 only)."""
    grid = np.linspace(0.0, 1.0, 65536)
    encoded = np.clip(oetf(grid), 0.0, 1.0)
    return lambda v: np.interp(np.clip(v, 0.0, 1.0), encoded, grid)


def lab(linear, encoding):
    space = structure.SPACES[encoding]
    to_xyz = np.array(structure.rgb_to_xyz(space["primaries"], space["white"]))
    xyz = linear @ to_xyz.T
    white = to_xyz @ np.ones(3)
    t = xyz / white
    f = np.where(t > (6 / 29) ** 3, np.cbrt(np.maximum(t, 0)), t / (3 * (6 / 29) ** 2) + 4 / 29)
    return np.stack([116 * f[..., 1] - 16, 500 * (f[..., 0] - f[..., 1]), 200 * (f[..., 1] - f[..., 2])], axis=-1)


def delta_e00(lab1, lab2):
    l1, a1, b1 = lab1[..., 0], lab1[..., 1], lab1[..., 2]
    l2, a2, b2 = lab2[..., 0], lab2[..., 1], lab2[..., 2]
    c1, c2 = np.hypot(a1, b1), np.hypot(a2, b2)
    cbar = (c1 + c2) / 2
    g = 0.5 * (1 - np.sqrt(cbar ** 7 / (cbar ** 7 + 25.0 ** 7)))
    a1p, a2p = (1 + g) * a1, (1 + g) * a2
    c1p, c2p = np.hypot(a1p, b1), np.hypot(a2p, b2)
    h1p = np.degrees(np.arctan2(b1, a1p)) % 360
    h2p = np.degrees(np.arctan2(b2, a2p)) % 360
    dh = h2p - h1p
    dh = np.where(c1p * c2p == 0, 0, np.where(dh > 180, dh - 360, np.where(dh < -180, dh + 360, dh)))
    dhp = 2 * np.sqrt(c1p * c2p) * np.sin(np.radians(dh / 2))
    lbar, cbarp = (l1 + l2) / 2, (c1p + c2p) / 2
    hsum = h1p + h2p
    hbar = np.where(c1p * c2p == 0, hsum, np.where(np.abs(h1p - h2p) > 180, np.where(hsum < 360, (hsum + 360) / 2, (hsum - 360) / 2), hsum / 2))
    t = (1 - 0.17 * np.cos(np.radians(hbar - 30)) + 0.24 * np.cos(np.radians(2 * hbar)) + 0.32 * np.cos(np.radians(3 * hbar + 6))
         - 0.20 * np.cos(np.radians(4 * hbar - 63)))
    sl = 1 + 0.015 * (lbar - 50) ** 2 / np.sqrt(20 + (lbar - 50) ** 2)
    sc, sh = 1 + 0.045 * cbarp, 1 + 0.015 * cbarp * t
    rt = -2 * np.sqrt(cbarp ** 7 / (cbarp ** 7 + 25.0 ** 7)) * np.sin(np.radians(60 * np.exp(-(((hbar - 275) / 25) ** 2))))
    return np.sqrt(((l2 - l1) / sl) ** 2 + ((c2p - c1p) / sc) ** 2 + (dhp / sh) ** 2 + rt * ((c2p - c1p) / sc) * (dhp / sh))


# ---- second decoders: each returns (array HxWx3, scale, name, independent?) -------------------

def decode_pillow(path):
    with Image.open(path) as image:
        return np.asarray(image.convert("RGB")), 255.0, "Pillow " + PIL.__version__, True


def decode_tifffile(path):
    data = np.asarray(tifffile.imread(path))
    return data, (65535.0 if data.dtype == np.uint16 else 255.0), "tifffile " + tifffile.__version__, True


def decode_heif(path):
    """pillow-heif's RGB decode (its libheif conversion reconstructs 10-bit 4:2:0 chroma close to nearest-neighbour)."""
    if pillow_heif is None:
        return None
    heif = pillow_heif.open_heif(path, convert_hdr_to_8bit=False)
    data = np.asarray(heif)
    if data.ndim == 3 and data.shape[2] > 3:
        data = data[..., :3]
    return data, heif_sample_scale(data, int(heif.info.get("bit_depth") or 8)), "pillow-heif " + pillow_heif.__version__, True


def heif_sample_scale(data, depth):
    """The full-scale code of pillow-heif's samples. Lease 12 validity erratum (ADR-113 follow-up, disclosed): pillow-heif
    returns a 10-bit file either as stored (≤ 1023) or widened by a left shift of 16 − depth bits (10-bit: << 6, full
    scale 1023 << 6 = 65472, not 65535); dividing a widened sample by 65535 read every value 0.09/255 low at the top."""
    if data.dtype == np.uint8:
        return 255.0
    peak = (1 << depth) - 1
    return float(peak) if int(data.max()) <= peak else float(peak << (16 - depth))


def decode_png16_strip(path):
    result = png_reader.rows(path, 0, PNG16_STRIP_ROWS)
    if result["bitDepth"] != 16:
        return None
    rows = [np.frombuffer(row, dtype=">u2").reshape(result["width"], 3) for row in result["rows"]]
    return np.stack(rows).astype(np.uint16), 65535.0, f"png_reader.py (top {len(rows)} rows)", True


def decode_djxl(path, djxl, scratch):
    if not djxl or not os.path.exists(djxl):
        return None
    out = os.path.join(scratch, "djxl.ppm")
    run = subprocess.run([djxl, path, out], capture_output=True, text=True, timeout=900)
    if run.returncode != 0:
        raise RuntimeError(f"djxl exit {run.returncode}: {run.stderr.strip()[-200:]}")
    with open(out, "rb") as handle:
        header = []
        while len(header) < 4:
            line = handle.readline()
            if not line.startswith(b"#"):
                header += line.split()
        if header[0] != b"P6":
            raise RuntimeError("djxl did not write a P6 file")
        width, height, maximum = int(header[1]), int(header[2]), int(header[3])
        dtype = ">u2" if maximum > 255 else "u1"
        data = np.frombuffer(handle.read(), dtype=dtype).reshape(height, width, 3)
    os.remove(out)
    return data, float(maximum), "djxl (pinned libjxl build)", False


def decode_imageio(path, oracle, scratch):
    out = os.path.join(scratch, "imageio")
    run = subprocess.run([oracle, "decode", path, out], capture_output=True, text=True, timeout=900)
    if run.returncode != 0:
        raise RuntimeError(f"ImageIO decode exit {run.returncode}: {run.stderr.strip()[-200:]}")
    header = json.loads(run.stdout)
    data = np.fromfile(out + ".rgb16", dtype="<u2").reshape(header["height"], header["width"], 3)
    os.remove(out + ".rgb16")
    return data, 65535.0, "ImageIO in a separate process", False


def decoders_for(path, settings, oracle, djxl, scratch):
    """[(array, scale, name, independent, note[, reportOnly])] for one output; a report-only decode never decides the verdict."""
    fmt, depth = settings["format"], settings["bitDepth"]
    found = []
    if fmt == "jpeg":
        found.append(decode_pillow(path) + (None,))
    elif fmt == "tiff":
        found.append(decode_tifffile(path) + (None,))
    elif fmt == "png":
        if depth == 8:
            found.append(decode_pillow(path) + (None,))
        else:
            strip = decode_png16_strip(path)
            if strip:
                found.append(strip + ("exact 16-bit, top strip only",))
            found.append(decode_imageio(path, oracle, scratch) + ("whole frame; Apple's decoder",))
    elif fmt == "heic":
        heif = decode_heif(path)
        if heif:
            # Lease 12 scoring change (user decision 2026-11-01, "smooth colour, disclosed"): a subsampled HEIC is scored
            # on its Y′CbCr planes with bilinear chroma; pillow-heif's RGB decode stays as a report-only column.
            variants = chroma_decode.decode_heif_variants(path)
            subsampled = variants[0][1]["chroma"] != "4:4:4"
            for smooth, facts, report_only in variants:
                name = (f"libheif {facts['libheif']} Y′CbCr planes, bilinear chroma {facts['chroma']} at location {facts['location']} "
                        f"({facts['locationRule']}), {facts['colourSource']} matrix {facts['matrix']} {'full' if facts['fullRange'] else 'limited'} range")
                note = "report-only: the spec-literal reading (ADR-114 item 4)" if report_only else None
                found.append((smooth, 1.0, name, True, note if subsampled else "4:4:4: no chroma reconstruction; report-only",
                              report_only or not subsampled))
            found.append(heif + ("pillow-heif RGB (nearest-like chroma): report-only comparison, the scorer before 2026-11-01"
                                 if subsampled else None, subsampled))
        # ADR-115 D-8: without pillow-heif there is no independent decoder; the item is NOT RUN (item_not_run_reason) and
        # nothing decodes it here (ImageIO, Apple's decoder, no longer stands in for it, not even as a report-only column).
    elif fmt == "avif":
        found.append(decode_pillow(path) + ("libavif + dav1d; 8-bit output" if depth == 10 else None,))
        if depth == 10:
            found.append(decode_imageio(path, oracle, scratch) + ("10-bit precision; Apple's decoder",))
    elif fmt == "jxl":
        external = decode_djxl(path, djxl, scratch)
        if external:
            found.append(external + ("not independent of libjxl",))
        found.append(decode_imageio(path, oracle, scratch) + ("Apple's decoder",))
    return found


class OutputStage:
    """The linear Rec.2020 image an item's frozen settings ask for, after the output stage.

    `band(top, bottom)` returns rows [top, bottom) as float64 H x W x 3. Original size without
    sharpening reads the oracle render directly (the S21a path). A resized item is resampled once,
    channel by channel (OP-RESIZE-1 with the V1 clamp); a sharpened item is sharpened band by band
    with its halo (OP-OUTPUT-SHARPEN-1), which equals the whole frame bit for bit.
    """

    def __init__(self, raw, gain, settings):
        self.raw = raw
        self.gain = gain
        source_height, source_width = raw.shape[0], raw.shape[1]
        resize = settings.get("resize") or {"mode": "none"}
        self.width, self.height = export_output_size.target_size(source_width, source_height, resize)
        self.resized = (self.width, self.height) != (source_width, source_height)
        self.sharpen = stage_reference.sharpen_settings(settings.get("sharpening") or {})
        self.operators = ([f"{stage_reference.RESIZE_OPERATOR}/{stage_reference.RESIZE_VARIANT}"] if self.resized else []) + (
            [stage_reference.SHARPEN_OPERATOR] if self.sharpen else [])
        self.linear = None
        if self.resized:
            planes = []
            for channel in range(3):
                plane = np.asarray(raw[:, :, channel], dtype=np.float32) * np.float32(gain)
                planes.append(stage_reference.resize_plane(plane, self.width, self.height, stage_reference.RESIZE_VARIANT))
                del plane
            self.linear = np.stack(planes, axis=2)

    def _rows(self, key):
        if self.linear is not None:
            return self.linear[key]
        return (np.asarray(self.raw[key], dtype=np.float64) * self.gain).astype(np.float32)

    @property
    def shape(self):
        return (self.height, self.width, 3)

    def __getitem__(self, key):
        return self._rows(key)

    def band(self, top, bottom):
        if self.sharpen is None:
            if self.linear is not None:
                return np.asarray(self.linear[top:bottom], dtype=np.float64)
            return np.asarray(self.raw[top:bottom], dtype=np.float64) * self.gain
        sigma, amount = self.sharpen
        band, _ = stage_reference._sharpen_rows(self, top, bottom, sigma, amount)
        return np.asarray(band, dtype=np.float64)

    def describe(self):
        return {"source": [int(self.raw.shape[1]), int(self.raw.shape[0])], "output": [self.width, self.height], "operators": self.operators,
                "sharpening": list(self.sharpen) if self.sharpen else None}


def pillow_self_check():
    """The numpy resampler against Pillow's float-mode Lanczos on a synthetic plane (once per run)."""
    rng = np.random.default_rng(21)
    plane = rng.uniform(0.0, 4.0, size=(96, 128)).astype(np.float32)
    ours = stage_reference.resize_plane(plane, 37, 29, None)
    theirs = np.asarray(Image.fromarray(plane, mode="F").resize((37, 29), Image.LANCZOS), dtype=np.float32)
    worst = float(np.abs(ours.astype(np.float64) - theirs.astype(np.float64)).max()) / 4.0
    return {"peakRelative": worst, "pass": worst <= 1e-5, "pillow": PIL.__version__}


def tolerance_key(settings):
    fmt, depth = settings["format"], settings["bitDepth"]
    if fmt in ("tiff", "png") or (fmt == "jxl" and settings.get("lossless")):
        return "lossless16" if depth == 16 else "lossless8"
    if fmt in ("heic", "avif"):
        return f"{fmt}{depth}"
    return fmt


def output_transform(settings, icc):
    """(encoding, Rec.2020 → target matrix, OETF, curve source, raster full scale) of an item's output encoding."""
    encoding = export_intent.color_encoding(settings)
    to_target = matrix(encoding)
    oetf = icc_oetf(icc) if icc else None
    curve_source = "embedded ICC curve" if oetf else "declared curve"
    if oetf is None:
        oetf = analytic_oetf(structure.SPACES[encoding]["curve"])
    return encoding, to_target, oetf, curve_source, (65535.0 if settings["bitDepth"] > 8 else 255.0)


def expected_codes(staged, to_target, oetf, raster_scale):
    """The expected integer codes (float64) of linear Rec.2020 rows: matrix, clip, OETF, round half to even."""
    linear = np.clip(staged @ to_target.T, 0.0, 1.0)
    return np.rint(np.clip(oetf(linear), 0.0, 1.0) * raster_scale)


def write_expected_raster(stage, settings, icc, path):
    """ADR-122: the verifier's expected codes of a whole staged frame, exactly as compare() quantizes them, written as
    RGB top-down (uint8, or uint16 little-endian for a raster deeper than 8 bits). Returns (width, height, bits)."""
    _, to_target, oetf, _, raster_scale = output_transform(settings, icc)
    dtype = np.dtype("<u2") if raster_scale > 255 else np.dtype("u1")
    with open(path, "wb") as handle:
        for top in range(0, stage.height, BAND):
            codes = expected_codes(stage.band(top, min(stage.height, top + BAND)), to_target, oetf, raster_scale)
            handle.write(np.ascontiguousarray(codes.astype(dtype)).tobytes())
    return stage.width, stage.height, 16 if raster_scale > 255 else 8


def compare(decoded, scale, oracle_f32, header, ev, settings, icc, stage=None, mask=None):
    """`mask` [x, y, w, h] (S21c: the watermark's layer) is left out of every statistic."""
    height, width = header["height"], header["width"]
    if stage is not None:
        height, width = stage.height, stage.width
    rows = decoded.shape[0]
    if decoded.shape[1] != width or rows > height or decoded.shape[2] != 3:
        return {"pass": False, "problem": f"size {decoded.shape[1]}x{rows} vs oracle {width}x{height}"}
    encoding, to_target, oetf, curve_source, raster_scale = output_transform(settings, icc)
    eotf = eotf_from(oetf)
    key = tolerance_key(settings)
    lossless = key.startswith("lossless")
    raw = None if stage is not None else np.memmap(oracle_f32, dtype="<f4", mode="r", shape=(height, width, 3))
    gain = 2.0 ** ev
    total_abs, total_signed = np.zeros(3), np.zeros(3)
    max_abs, squares, count, at_one = 0.0, 0.0, 0, 0
    de_sum, de_count = 0.0, 0
    for top in range(0, rows, BAND):
        bottom = min(rows, top + BAND)
        staged = stage.band(top, bottom) if stage is not None else np.asarray(raw[top:bottom], dtype=np.float64) * gain
        expected = expected_codes(staged, to_target, oetf, raster_scale) / raster_scale
        got = decoded[top:bottom].astype(np.float64) / scale
        if lossless:
            delta = np.rint(got * raster_scale) - np.rint(expected * raster_scale)
        else:
            delta = (got - expected) * 255.0
        keep = None
        if mask is not None:
            mx, my, mw, mh = mask
            keep = np.ones(delta.shape[:2], dtype=bool)
            y0, y1 = max(top, my), min(bottom, my + mh)
            if y0 < y1:
                keep[y0 - top:y1 - top, max(0, mx):max(0, min(delta.shape[1], mx + mw))] = False
            delta = delta[keep]
        absolute = np.abs(delta)
        if absolute.size == 0:
            continue
        total_abs += absolute.reshape(-1, 3).sum(axis=0)
        total_signed += delta.reshape(-1, 3).sum(axis=0)
        max_abs = max(max_abs, float(absolute.max()))
        squares += float((delta ** 2).sum())
        at_one += int((absolute >= 1).sum())
        count += absolute.reshape(-1, 3).shape[0]
        if not lossless:
            step = DELTA_E_STRIDE
            de = delta_e00(lab(eotf(got[::step, ::step]), encoding), lab(eotf(expected[::step, ::step]), encoding))
            if keep is not None:
                de = de[keep[::step, ::step]]
            de_sum += float(de.sum())
            de_count += de.size
    bias = total_signed / count
    result = {"key": key, "curve": curve_source, "rowsCompared": rows, "maxAbs": max_abs, "meanAbs": float((total_abs / count).mean()),
              "biasPerChannel": bias.tolist()}
    if lossless:
        t = TOLERANCES[key]
        ok = max_abs <= t["maxAbs"] and bool(np.all(np.abs(bias) <= t["bias"]))
        if key == "lossless16":
            ok = ok and result["meanAbs"] <= t["meanAbs"]
        else:
            result["fractionAtOne"] = at_one / (count * 3)
            ok = ok and result["fractionAtOne"] <= t["fractionAtOne"]
        result["scored"] = True
    else:
        t = TOLERANCES[key]
        mse = squares / (count * 3)
        result["psnr"] = float("inf") if mse == 0 else float(10 * np.log10(255.0 ** 2 / mse))
        result["meanDeltaE00"] = de_sum / de_count if de_count else 0.0
        result["scored"] = settings.get("quality") == TOLERANCES["scoredQuality"]
        ok = bool(np.all(np.abs(bias) <= TOLERANCES["lossyBias"]))
        if result["scored"]:
            ok = ok and result["psnr"] >= t["psnr"] and ("meanDeltaE00" not in t or result["meanDeltaE00"] <= t["meanDeltaE00"])
    result["pass"] = bool(ok)
    return result


HEIC_DECODER_MISSING = "independent decoder missing: pillow-heif is not installed (ADR-114 item 1)"


def item_not_run_reason(settings, heif_module):
    """Why an item cannot be judged (ADR-115 D-8), or None: a HEIC needs pillow-heif, its only independent decoder."""
    if settings.get("format") == "heic" and heif_module is None:
        return HEIC_DECODER_MISSING
    return None


def size_check(file_size, stage):
    """ADR-115 D-10: the file's [w, h] against the oracle render's size put through the resize rule."""
    expected = [int(stage.width), int(stage.height)]
    return {"file": list(file_size), "fromOracle": expected, "match": list(file_size) == expected}


def run_result(results, resampler_pass):
    """PASS, FAIL or NOT RUN of a run: any failed item (or none at all, or the resampler check) FAILs; else an item
    NOT RUN makes the run NOT RUN; else PASS."""
    if not results or not resampler_pass or any(entry.get("pass") is False for entry in results):
        return "FAIL"
    if any(entry.get("notRun") for entry in results):
        return "NOT RUN"
    return "PASS" if all(entry.get("pass") for entry in results) else "FAIL"


def scored_verdict(decoders):
    """(pass, independent) of an item over its scored decoders; a report-only column never decides the verdict."""
    scored = [d for d in decoders if not d.get("reportOnly")]
    return bool(scored) and all(d.get("pass") for d in scored), any(d.get("independent") for d in scored)


def apply_adr122(entry, path, settings, icc, stage, mask, oracle_f32, header, ev, tools, scratch):
    """ADR-122 on a resized lossy item (adr122_reference.py): the same-encoder reference of the verifier's expected codes,
    decoded by the same decoders as the app's file; each scored decoder's verdict becomes the ADR-122 lines, and its
    absolute S21a verdict a report-only column. Returns the NOT RUN reason, or None."""
    scored = settings.get("quality") == TOLERANCES["scoredQuality"]
    record = {"decision": "ADR-122", "judged": scored, "lines": {"psnrMarginDb": adr122_reference.PSNR_MARGIN_DB,
              "meanDeltaE00Margin": adr122_reference.DELTA_E00_MARGIN, "psnrFloorDb": adr122_reference.PSNR_FLOOR_DB}}
    entry["adr122"] = record
    key = tolerance_key(settings)
    for outcome in entry["decoders"]:
        if "problem" not in outcome:
            outcome["reportOnly_absolute"] = {"limits": TOLERANCES.get(key), "pass": outcome["pass"],
                                              "label": "report-only for a resized row (ADR-122 item 2)"}
    tag = f"{entry['job'][:8]}-{entry['item']}"
    raster = os.path.join(scratch, f"adr122-{tag}.raw")
    reference_path = None
    try:
        width, height, bits = write_expected_raster(stage, settings, icc, raster)
        reference_path, made = adr122_reference.make_reference(
            settings["format"], settings=settings, encoding=export_intent.color_encoding(settings), app_path=path, raster_path=raster,
            width=width, height=height, bits=bits, oracle=tools["oracle"], jxl_encoder=tools["jxlReference"], scratch=scratch, name=tag)
        record["reference"] = made
        decoded_references = decoders_for(reference_path, settings, tools["oracle"], tools["djxl"], scratch)
        if [d[2] for d in decoded_references] != [o["decoder"] for o in entry["decoders"]]:
            raise adr122_reference.NotRun("the reference was not read by the same decoders as the app's file")
        for outcome, (decoded, scale, name, *_rest) in zip(entry["decoders"], decoded_references):
            if "problem" in outcome:
                continue
            reference = compare(decoded, scale, oracle_f32, header, ev, settings, icc, stage, mask=mask)
            del decoded
            if "problem" in reference:
                raise adr122_reference.NotRun(f"the reference decode by {name}: {reference['problem']}")
            verdict = adr122_reference.judge(outcome, reference, scored)
            verdict["reference"] = {k: reference.get(k) for k in ("psnr", "meanDeltaE00", "biasPerChannel", "maxAbs", "meanAbs")}
            outcome["adr122"] = verdict
            outcome["pass"] = verdict["pass"]
        return None
    except adr122_reference.NotRun as error:
        record["notRun"] = str(error)
        if not scored:
            return None  # report-only for an unscored quality: the bias-only verdict stands
        for outcome in entry["decoders"]:
            if "problem" not in outcome:
                bias_ok = all(abs(b) <= TOLERANCES["lossyBias"] for b in outcome["biasPerChannel"])
                outcome["pass"] = bool(bias_ok)  # the unchanged bias line still decides; the pixel lines are NOT RUN
        return str(error)
    finally:
        for leftover in (raster, reference_path):
            if leftover and os.path.exists(leftover):
                os.remove(leftover)


def file_sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def parse_recipe(blob):
    """Independent parse of the frozen recipe: EV and the pinned decoder."""
    recipe = json.loads(blob)
    ev = 0.0
    for operation in recipe.get("operations", []):
        if operation.get("id") == "exposure" and operation.get("version") == 1:
            ev = round(float(operation["params"]["ev"]) * 100) / 100
        else:
            raise ValueError(f"unsupported operation {operation.get('id')} in an exported recipe")
    if recipe.get("acceptedArtifacts"):
        raise ValueError("accepted artifacts in an exported recipe")
    config = recipe.get("providerConfig", {})
    return ev, (config.get("decoderVersion") if config.get("decoderSelection") == "pinned" else None)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--oracle", required=True)
    parser.add_argument("--package", required=True)
    parser.add_argument("--root", action="append", required=True)
    parser.add_argument("--source-root", action="append", default=[], metavar="NAME=PATH")
    parser.add_argument("--evidence", required=True)
    parser.add_argument("--djxl")
    parser.add_argument("--jxl-reference", help="ADR-122: jxl_reference built against the pinned libjxl (lossy JPEG XL references)")
    parser.add_argument("--job")
    parser.add_argument("--limit", type=int, default=0, help="0: every succeeded item whose file is present")
    parser.add_argument("--keep", action="store_true", help="keep the oracle's float files")
    parser.add_argument("--oracle-cache", help="reuse oracle renders across runs (keyed by source SHA-256, orientation, decoder)")
    args = parser.parse_args()
    sources = dict(value.partition("=")[::2] for value in args.source_root)
    database = os.path.join(os.path.abspath(args.package), "catalog.sqlite")
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    rows = connection.execute(
        """SELECT i.job_id, i.item_id, i.output_name, r.recipe, a.orientation, l.relative_path, s.display_path, j.intent, i.config_index,
                  i.provenance
           FROM job_items i JOIN jobs j ON j.job_id = i.job_id
           JOIN revisions r ON r.revision_id = i.revision_id AND r.variant_id = i.variant_id
           JOIN variants v ON v.variant_id = i.variant_id JOIN assets a ON a.asset_id = v.asset_id
           JOIN asset_locations l ON l.asset_id = a.asset_id AND l.is_primary = 1
           JOIN source_roots s ON s.root_id = l.root_id
           WHERE i.state = 'succeeded' AND j.kind = 'export' ORDER BY j.enqueue_sequence, i.item_id""").fetchall()
    connection.close()

    def locate(name):
        for root in args.root:
            path = os.path.join(root, name)
            if os.path.isfile(path):
                return path
        return None

    selected = [row for row in rows if (not args.job or str(uuid.UUID(bytes=row[0])) == args.job) and locate(row[2])]
    if args.limit:
        selected = selected[:args.limit]
    os.makedirs(args.evidence, exist_ok=True)
    scratch = tempfile.mkdtemp(prefix="s21a-pixels-", dir=os.path.abspath(args.evidence))
    renders = {}
    results = []
    cache_hits = 0
    tools = {"oracle": args.oracle, "djxl": args.djxl, "jxlReference": args.jxl_reference}
    try:
        for job, item, name, recipe, orientation, relative, root_name, intent, config_index, provenance in selected:
            entry = {"job": str(uuid.UUID(bytes=job)), "item": item, "name": name, "orientation": orientation, "decoders": []}
            try:
                settings = export_intent.settings(intent, config_index or 0)
                entry.update({"format": settings["format"], "bitDepth": settings["bitDepth"], "colorSpace": settings["colorSpace"],
                              "quality": settings.get("quality"), "lossless": bool(settings.get("lossless")) and settings["format"] == "jxl"})
                # S21c: the watermark's layer is masked out (V110/V111 check it against an
                # unwatermarked export); a watermarked item without a recorded layer is a FAIL.
                mask = None
                if settings.get("watermark"):
                    recorded = (json.loads(provenance) if provenance else {}).get("watermark") or {}
                    if not isinstance(recorded.get("layerRect"), list) or len(recorded["layerRect"]) != 4:
                        raise ValueError("a watermarked item without its recorded layer")
                    mask = [int(v) for v in recorded["layerRect"]]
                    entry["watermarkMask"] = mask
                ev, decoder = parse_recipe(recipe)
                lens = builtin_lens.recorded(recipe)  # ADR-101 (absent: the provider default)
                entry.update({"ev": ev, "builtInLensCorrection": lens})
                source = os.path.join(sources[root_name], relative)
                entry["source"] = f"{root_name}/{relative}"
                key = (source, orientation, decoder, lens)
                cached = None
                if key not in renders and args.oracle_cache:
                    os.makedirs(args.oracle_cache, exist_ok=True)
                    # A recorded value is part of the render's identity (absent keeps the identity it had before ADR-101).
                    lens_part = f"|lens={lens}" if lens is not None else ""
                    identity = hashlib.sha256(f"{file_sha256(source)}|{orientation}|{decoder}{lens_part}".encode()).hexdigest()[:32]
                    cached = os.path.join(args.oracle_cache, f"oracle-{identity}")
                    if os.path.isfile(cached + ".f32") and os.path.isfile(cached + ".json"):
                        with open(cached + ".json") as handle:
                            renders[key] = (cached + ".f32", json.load(handle))
                        cache_hits += 1
                if key not in renders:
                    out = cached or os.path.join(scratch, f"oracle-{len(renders)}")
                    spec = os.path.join(scratch, "spec.json")
                    with open(spec, "w") as handle:
                        document = {"file": source, "orientation": orientation, "decoder": decoder, "out": out}
                        json.dump(builtin_lens.spec_with(document, lens), handle)
                    run = subprocess.run([args.oracle, spec], capture_output=True, text=True, timeout=900)
                    if run.returncode != 0:
                        raise RuntimeError(f"oracle exit {run.returncode}: {run.stderr.strip()[-200:]}")
                    renders[key] = (out + ".f32", json.loads(run.stdout))
                oracle_f32, header = renders[key]
                entry["oracleBuiltInLensCorrection"] = builtin_lens.confirm(header, lens)
                path = locate(name)
                facts = structure.file_structure(path, settings["format"])
                icc = facts["icc"]
                # S21b: the output stage of the frozen settings (identity at original size, no sharpening).
                raw = np.memmap(oracle_f32, dtype="<f4", mode="r", shape=(header["height"], header["width"], 3))
                stage = OutputStage(raw, 2.0 ** ev, settings)
                entry["outputStage"] = stage.describe()
                entry["outputSize"] = size_check([facts["width"], facts["height"]], stage)
                for decoded, scale, decoder_name, independent, note, *rest in decoders_for(path, settings, args.oracle, args.djxl, scratch):
                    outcome = compare(decoded, scale, oracle_f32, header, ev, settings, icc, stage if stage.operators else None, mask=mask)
                    outcome.update({"decoder": decoder_name, "independent": independent, "note": note, "reportOnly": bool(rest and rest[0])})
                    entry["decoders"].append(outcome)
                    del decoded
                reference_not_run = None
                if (adr122_reference.applies(settings, stage.resized) and entry["outputSize"]["match"] and entry["decoders"]
                        and not item_not_run_reason(settings, pillow_heif)):
                    reference_not_run = apply_adr122(entry, path, settings, icc, stage, mask, oracle_f32, header, ev, tools, scratch)
                entry["pass"], entry["independentDecoder"] = scored_verdict(entry["decoders"])
                if not entry["outputSize"]["match"]:
                    entry.update({"pass": False, "problem": f"file size {entry['outputSize']['file']} != the oracle's "
                                                            f"{entry['outputSize']['fromOracle']}"})
                elif item_not_run_reason(settings, pillow_heif):
                    entry.update({"pass": None, "notRun": item_not_run_reason(settings, pillow_heif)})
                elif reference_not_run and entry["pass"]:
                    # ADR-122: the reference could not be made or is not the same settings: NOT RUN, never PASS (a bias
                    # failure, still judged, FAILs the item).
                    entry.update({"pass": None, "notRun": f"ADR-122 reference: {reference_not_run}"})
                del stage, raw
            except Exception as error:  # noqa: BLE001 - every failure is a recorded FAIL
                entry.update({"pass": False, "problem": f"{type(error).__name__}: {error}"})
            results.append(entry)
    finally:
        for name in os.listdir(scratch):
            if not (args.keep and name.endswith(".f32")):
                os.remove(os.path.join(scratch, name))
        if not os.listdir(scratch):
            os.rmdir(scratch)
    coverage = {}
    for entry in results:
        key = f"{entry.get('format')}/{entry.get('bitDepth')}/{entry.get('colorSpace')}/{'lossless' if entry.get('lossless') else 'default'}"
        coverage.setdefault(key, {"items": 0, "passed": 0, "notRun": 0})
        coverage[key]["items"] += 1
        coverage[key]["passed"] += 1 if entry.get("pass") else 0
        coverage[key]["notRun"] += 1 if entry.get("notRun") else 0
    resampler = pillow_self_check()
    verdict = run_result(results, resampler["pass"])
    report = {"assertion": "V162-pixel-agreement", "result": verdict, "tolerances": TOLERANCES,
              "resamplerAgainstPillow": resampler,
              "outputStage": {"resized": sum(1 for e in results if "OP-RESIZE-1/V1" in (e.get("outputStage") or {}).get("operators", [])),
                              "sharpened": sum(1 for e in results if "OP-OUTPUT-SHARPEN-1" in (e.get("outputStage") or {}).get("operators", []))},
              "items": results, "coverage": coverage, "oracleRenders": len(renders), "oracleCacheHits": cache_hits,
              "notIndependent": sorted({e["name"] for e in results if e.get("decoders") and not e.get("independentDecoder")}),
              "versions": {"numpy": np.__version__, "Pillow": PIL.__version__, "tifffile": tifffile.__version__,
                           "pillow-heif": pillow_heif.__version__ if pillow_heif else None},
              "limitation": "the CIRAWFilter decode is shared with the app; djxl is not independent of libjxl; ImageIO decodes are Apple's",
              "resizedLossy": {"decision": "ADR-122", "psnrMarginDb": adr122_reference.PSNR_MARGIN_DB,
                               "meanDeltaE00Margin": adr122_reference.DELTA_E00_MARGIN, "psnrFloorDb": adr122_reference.PSNR_FLOOR_DB,
                               "items": sum(1 for e in results if e.get("adr122"))},
              "scoringChanges": [SCORING_CHANGE, adr122_reference.SCORING_CHANGE]}
    with open(os.path.join(args.evidence, "verification-v104.json"), "w") as handle:
        json.dump(report, handle, indent=2, sort_keys=True)
    print(json.dumps({"result": report["result"], "items": len(results), "failed": [e["name"] for e in results if e.get("pass") is False][:10],
                      "notRun": sorted({e["notRun"] for e in results if e.get("notRun")}), "coverage": len(coverage)}))
    return {"PASS": 0, "FAIL": 1, "NOT RUN": 3}[verdict]


if __name__ == "__main__":
    sys.exit(main())
