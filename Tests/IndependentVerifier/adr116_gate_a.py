#!/usr/bin/env python3
"""ADR-116 gates A and B for 8-bit lossy exports (JPEG, HEIC, AVIF), judged by the verifier, not by the app's test target.

ADR-116 item 2 (user decision 2026-11-02; disclosed post-result change after I21-2's 8-bit P3 JPEG 1.04 / AVIF 1.85):
  Gate A (app error): per-patch ΔE00 ≤ 1.0 between the app's file and an independent reference encode of the oracle's
          exact 8-bit codes, written with the same codec, quality, subsampling and profile, both decoded by the
          verifier's independent decoder (ADR-114 rules for chroma).
  Gate B (sanity): mean ΔE00 over the chart against the oracle ≤ 1.0.
  Per-patch ΔE00 against the oracle is a report-only column.
ADR-116 item 4 (clarification 2026-11-03, review finding D-7): "same codec" is the SAME ENCODER IMPLEMENTATION the app
uses (ImageIO for JPEG/HEIC/AVIF, libjxl for JPEG XL), called by the test with the app's settings, never by the app's
export code, so gate A isolates the app's error from the codec's own round trip; both files are decoded by the
verifier's independent decoders, never by ImageIO. A reference from a different encoder is report-only.
The thresholds are ADR-116's (1.0 and 1.0), fixed here before any chart was judged; nothing is tuned to a result.

Two steps, both run by the Swift test `S21aColorAndRealPhotoTests.adr116GatesByVerifier` in the pinned venv:

  adr116_gate_a.py --emit-codes --charts <folder>
      For every chart sidecar (`schema` "adr116-chart/1": file, role, format, bitDepth, colorSpace, encoding, the quality
      ImageIO received, the chart layout), the oracle's exact 8-bit codes, computed here analytically: each linear-sRGB
      patch → linear Rec.2020 (ITU-R BT.2087) → the output space's linear RGB (export_intent's encoding of the sidecar's
      colour space; export_pixels_s21.matrix: published primaries/white, Bradford to D50 for ProPhoto) → clip [0, 1] →
      the inverse of the curve the app file's embedded ICC declares (the declared curve when the file has no ICC, e.g.
      sRGB HEIC/AVIF tagged nclx) → × 255, round half to even. Written to <stem>.codes.json; the test then writes the
      reference chart of exactly those codes with ImageIO and the app's settings and records it in the sidecar
      (`reference`: file, encoder, the codes it used).
  adr116_gate_a.py --charts <folder> [--output <json>]
      Per chart: the sidecar's chart must be the predeclared one (CHART) and its reference must carry exactly the codes
      computed here (else FAIL: the verifier never takes the oracle from the app); the reference's profile bytes, nclx
      and chroma subsampling must equal the app file's (else NOT RUN: not "the same settings"); both files decoded by
      the verifier's decoders (JPEG Pillow/libjpeg-turbo; AVIF Pillow/libavif + dav1d; HEIC chroma_decode.py: libheif +
      libde265 Y′CbCr planes, ADR-114 bilinear centre-sited chroma when unsignalled; without pillow-heif a HEIC is NOT
      RUN), each through its own tag read literally (ICC TRC forward, colorants to PCS D50, Bradford to D65, linear
      Rec.2020; no ICC: the nclx primaries and transfer); the mean of each stripe's central 8×8 pixels; CIELAB (D65)
      and CIEDE2000. Gate A: max per patch ΔE00(app, reference) ≤ 1.0; gate B: mean per patch ΔE00(app, oracle) ≤ 1.0.
      Report-only: a reference written by the verifier's own codec libraries (Pillow/libjpeg-turbo with the app file's
      DQT tables; pillow-heif/x265; Pillow AVIF/aom; QUALITY_MAPPING) and its ΔE00 against the app file.
      A control row (role "control-plus3": the app's own P3 JPEG raster with every code + 3) must FAIL gate A, or the run
      FAILs (the gate must be able to fail); a run without it is NOT RUN.

Exit status: 0 PASS, 1 FAIL, 2 usage/setup error, 3 NOT RUN (a row could not be judged and none failed). Writes
<output> (default <charts>/verification-adr116.json). Run inside the pinned S21a venv (numpy, Pillow with AVIF,
pillow-heif); with the system python (no numpy) every row is NOT RUN, never PASS.
"""

import argparse
import hashlib
import json
import os
import struct
import sys
import tempfile

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_intent  # noqa: E402
import isobmff_boxes  # noqa: E402
import verify_exports as s06  # noqa: E402
import verify_exports_s21 as structure  # noqa: E402

SETUP_MISSING = None
try:
    import numpy as np
    import PIL
    from PIL import Image, features
except ImportError as error:  # the system python: NOT RUN, never PASS
    np = Image = features = PIL = None
    SETUP_MISSING = f"numpy/Pillow missing ({error}); run inside the pinned S21a venv"
pixels = chroma_decode = None
if SETUP_MISSING is None:
    try:
        import export_pixels_s21 as pixels  # noqa: E402  (its matrices, curves, Lab, ΔE00; exits 2 without tifffile)
        import chroma_decode  # noqa: E402
    except (ImportError, SystemExit) as error:
        pixels = chroma_decode = None
        SETUP_MISSING = f"export_pixels_s21 could not be imported ({type(error).__name__}: {error}); run inside the pinned S21a venv"
pillow_heif = pixels.pillow_heif if pixels is not None else None

SCHEMA = "adr116-chart/1"
CODES_SCHEMA = "adr116-codes/1"
GATE_A_MAX_DELTA_E00 = 1.0   # ADR-116 item 2, gate A (per patch, app vs reference)
GATE_B_MEAN_DELTA_E00 = 1.0  # ADR-116 item 2, gate B (chart mean, app vs oracle)
# The I21-2 chart (S21aColorAndRealPhotoTests): 512² vertical stripes 32 wide, one linear-sRGB patch per stripe.
CHART = {
    "side": 512, "stripe": 32, "sample": 8,
    "linearSRGBPatches": [
        [0.02, 0.02, 0.02], [0.18, 0.18, 0.18], [0.5, 0.5, 0.5], [0.9, 0.9, 0.9],
        [0.6, 0.05, 0.05], [0.05, 0.6, 0.05], [0.05, 0.05, 0.6], [0.6, 0.6, 0.05],
        [0.05, 0.6, 0.6], [0.6, 0.05, 0.6], [0.45, 0.28, 0.2], [0.2, 0.35, 0.6],
        [0.15, 0.3, 0.1], [1.0, 0.02, 0.02], [0.02, 1.0, 0.02], [0.02, 0.02, 1.0],
    ],
    # Linear BT.709/sRGB → linear BT.2020 (ITU-R BT.2087), as the Swift test renders the chart.
    "srgbToRec2020": [[0.627404, 0.329283, 0.043313], [0.069097, 0.919540, 0.011362], [0.016391, 0.088013, 0.895595]],
}
# The REPORT-ONLY verifier-encoded reference (ADR-116 item 4: a reference from a different encoder is report-only).
# Predeclared before any app chart was judged; ImageIO's, libjpeg's, x265's and aom's quality scales differ.
QUALITY_MAPPING = {
    "jpeg": "the app file's own DQT quantisation tables (read by Pillow, written by Pillow/libjpeg-turbo): the same quality "
            "by construction; the nominal ImageIO q is recorded only",
    "heic": "pillow-heif/x265 quality = round(100 · q), q = the quality ImageIO received (1.0 → 100, still lossy; x265 "
            "lossless is never used)",
    "avif": "Pillow AVIF (libavif + aom) quality = round(100 · q), q = the quality ImageIO received (ADR-038: ≤ 0.99 → ≤ 99); "
            "speed 6 (Pillow's default)",
}
AVIF_SPEED = 6
# JPEG SOF sampling factors (H << 4 | V) of Y, Cb, Cr → subsampling; Pillow's subsampling codes.
JPEG_SAMPLING = {(0x11, 0x11, 0x11): "4:4:4", (0x21, 0x11, 0x11): "4:2:2", (0x22, 0x11, 0x11): "4:2:0"}
PILLOW_JPEG_SUBSAMPLING = {"4:4:4": 0, "4:2:2": 1, "4:2:0": 2}
HEIF_CHROMA = {"4:4:4": 444, "4:2:2": 422, "4:2:0": 420}
# nclx (primaries, transfer) a file without an ICC profile may carry, read here (H.273; 2/2 = unspecified, read as
# sRGB by convention, ADR-089).
NCLX_SPACES = {(1, 13): "srgb", (2, 2): "srgb", (1, 2): "srgb", (2, 13): "srgb", (12, 13): "displayP3", (9, 13): "rec2020-srgb"}
EXTENSIONS = {"jpeg": ".jpg", "heic": ".heic", "avif": ".avif"}


class NotRun(Exception):
    """A row that cannot be judged (a missing decoder/encoder, an unreadable fact): NOT RUN, never PASS."""


class Fail(Exception):
    """A row whose input is wrong (not the predeclared chart, wrong size): FAIL."""


# ---- standard-library facts -------------------------------------------------------------------------------------

def chart_problems(sidecar):
    """Differences between the sidecar's chart and the predeclared one (the verifier never takes the oracle from the app)."""
    chart = sidecar.get("chart") or {}
    problems = []
    for key in ("side", "stripe"):
        if chart.get(key) != CHART[key]:
            problems.append(f"chart {key} {chart.get(key)!r} != {CHART[key]}")
    for key in ("linearSRGBPatches", "srgbToRec2020"):
        got = chart.get(key)
        want = CHART[key]
        if (not isinstance(got, list) or len(got) != len(want)
                or any(len(g) != 3 or any(abs(float(a) - b) > 1e-9 for a, b in zip(g, w)) for g, w in zip(got, want))):
            problems.append(f"chart {key} differs from the predeclared chart")
    if sidecar.get("bitDepth") != 8:
        problems.append(f"bitDepth {sidecar.get('bitDepth')!r}: ADR-116 gate A is for 8-bit lossy files")
    if sidecar.get("format") not in EXTENSIONS:
        problems.append(f"format {sidecar.get('format')!r} is not an 8-bit lossy ImageIO format (jpeg, heic, avif)")
    return problems


def jpeg_subsampling(sampling):
    """'4:4:4' / '4:2:2' / '4:2:0' from a SOF's sampling bytes, or None."""
    return JPEG_SAMPLING.get(tuple(sampling or ()))


def encoder_quality(quality):
    """x265 / aom quality from the quality ImageIO received (QUALITY_MAPPING)."""
    return max(1, min(100, int(round(100 * float(quality)))))


def heif_icc_bytes(path):
    """Every ICC payload (`colr` prof/rICC) of a HEIF/AVIF file's item properties, as bytes."""
    with open(path, "rb") as handle:
        buffer = handle.read()
    found = []

    def walk(start, end, depth):
        for kind, s, e in isobmff_boxes.iter_boxes(buffer, start, end):
            if kind == b"meta" and depth == 0:
                walk(s + 4, e, 1)
            elif kind in (b"iprp", b"ipco") and depth >= 1:
                walk(s, e, depth + 1)
            elif kind == b"colr" and buffer[s:s + 4] in (b"prof", b"rICC"):
                found.append(bytes(buffer[s + 4:e]))

    walk(0, len(buffer), 0)
    return found


def file_tag(path, fmt):
    """(file_structure facts, the ICC bytes or None, nclx [p, t, m, full] or None) of a file, by this parser."""
    facts = structure.file_structure(path, fmt)
    icc = None
    if fmt == "jpeg":
        _, raw = s06.jpeg_facts(path)
        icc = raw or None
    elif facts["icc"]:
        wanted = facts["icc"].get("sha256")
        matches = [b for b in heif_icc_bytes(path) if hashlib.sha256(b).hexdigest() == wanted]
        if not matches:
            raise NotRun("the primary item's ICC bytes could not be located")
        icc = matches[0]
    nclx = (facts["extra"].get("nclx") or [None])[0] if fmt in ("heic", "avif") else None
    return facts, icc, nclx


def row_verdict(row):
    """PASS / FAIL / NOT RUN of one judged row (a control must fail gate A)."""
    if row.get("notRun"):
        return "NOT RUN"
    if row.get("problem"):
        return "FAIL"
    if row.get("role") == "control-plus3":
        return "PASS" if row.get("gateA", {}).get("pass") is False else "FAIL"
    gate_a, gate_b = row.get("gateA", {}).get("pass"), row.get("gateB", {}).get("pass")
    if gate_a is True and gate_b is True:
        return "PASS"
    return "FAIL"


def run_verdict(rows):
    """Any FAIL fails the run; else any NOT RUN makes it NOT RUN; an empty set or no product row is never a pass; a
    control that is absent leaves the run NOT RUN (the gate's ability to fail was not shown)."""
    verdicts = [row.get("result") for row in rows]
    if not rows or not any(row.get("role") == "product" for row in rows):
        return "FAIL"
    if "FAIL" in verdicts:
        return "FAIL"
    if "NOT RUN" in verdicts or not any(row.get("role") == "control-plus3" for row in rows):
        return "NOT RUN"
    return "PASS"


# ---- numpy: oracle, colour readings, codecs -----------------------------------------------------------------------

def oracle_rec2020():
    """The 16 patches as linear Rec.2020 (the oracle)."""
    return np.asarray(CHART["linearSRGBPatches"], dtype=np.float64) @ np.asarray(CHART["srgbToRec2020"], dtype=np.float64).T


def exact_codes(encoding, icc_facts):
    """(16×3 uint8 oracle codes, curve source): Rec.2020 → the declared space analytically → the ICC's curve inverse."""
    if encoding not in structure.SPACES:
        raise NotRun(f"unknown output encoding {encoding!r}")
    linear = np.clip(oracle_rec2020() @ pixels.matrix(encoding).T, 0.0, 1.0)
    if icc_facts:
        oetf = pixels.icc_oetf(icc_facts)
        if oetf is None:
            raise NotRun("the embedded ICC's curves are not identical parametric/gamma/table curves: no exact inverse here")
        source = "embedded ICC curve (inverse)"
    else:
        oetf = pixels.analytic_oetf(structure.SPACES[encoding]["curve"])
        source = f"declared {structure.SPACES[encoding]['curve']} curve (no ICC)"
    codes = np.clip(np.rint(np.clip(oetf(linear), 0.0, 1.0) * 255.0), 0, 255).astype(np.uint8)
    return codes, source


def chart_of(codes):
    """The 512² chart image (H×W×3 uint8) of 16 stripe codes."""
    side, stripe = CHART["side"], CHART["stripe"]
    row = np.repeat(np.asarray(codes, dtype=np.uint8), stripe, axis=0)[:side]
    return np.ascontiguousarray(np.broadcast_to(row[None, :, :], (side, side, 3)))


def trc_eotf(curve):
    """The forward (decoding) function of one ICC TRC, read literally (ICC.1 para types 0–4, curv)."""
    if not curve:
        return None
    if curve.get("type") == "curv":
        if "gamma" in curve:
            gamma = curve["gamma"]
            return lambda v: np.power(np.clip(v, 0.0, 1.0), gamma)
        table = curve.get("table")
        if not table:
            return None
        values = np.asarray(table, dtype=np.float64)
        grid = np.linspace(0.0, 1.0, len(values))
        return lambda v: np.interp(np.clip(v, 0.0, 1.0), grid, values)
    if curve.get("type") != "para":
        return None
    p, function = curve.get("parameters") or [], curve.get("function")
    need = {0: 1, 1: 3, 2: 4, 3: 5, 4: 7}.get(function)
    if need is None or len(p) < need:
        return None
    g = p[0]
    if function == 0:
        return lambda v: np.power(np.clip(v, 0.0, 1.0), g)
    a, b = p[1], p[2]
    power = lambda v: np.power(np.maximum(a * v + b, 0.0), g)  # noqa: E731
    if function == 1:
        return lambda v: np.where(v >= -b / a, power(v), 0.0)
    if function == 2:
        return lambda v: np.where(v >= -b / a, power(v) + p[3], p[3])
    c, d = p[3], p[4]
    e, f = (p[5], p[6]) if function == 4 else (0.0, 0.0)
    return lambda v: np.where(v >= d, power(v) + e, c * v + f)


def colour_reading(icc_facts, nclx):
    """(per-channel EOTFs, 3×3 linear RGB → linear Rec.2020, description) of a file by its own tag: the ICC read
    literally (TRC forward, colorants to PCS D50, Bradford to D65), else its nclx primaries and transfer."""
    rec2020_to_xyz = np.asarray(structure.rgb_to_xyz(structure.SPACES["rec2020-bt709"]["primaries"], structure.D65))
    if icc_facts:
        if not icc_facts.get("valid"):
            raise NotRun("the embedded ICC profile is not readable")
        colorants = icc_facts.get("colorants", {})
        trc = icc_facts.get("trc", {})
        if any(name not in colorants for name in ("rXYZ", "gXYZ", "bXYZ")):
            raise NotRun("the embedded ICC profile has no rXYZ/gXYZ/bXYZ colorants (not a matrix/TRC profile)")
        eotfs = [trc_eotf(trc.get(name)) for name in ("rTRC", "gTRC", "bTRC")]
        if any(f is None for f in eotfs):
            raise NotRun("an ICC TRC is not readable here")
        to_pcs = np.asarray([colorants["rXYZ"], colorants["gXYZ"], colorants["bXYZ"]], dtype=np.float64).T
        adapt = np.asarray(structure.bradford(list(structure.PCS_D50_XYZ), structure.xy_to_xyz(structure.D65)))
        to_rec2020 = np.linalg.solve(rec2020_to_xyz, adapt @ to_pcs)
        return eotfs, to_rec2020, f"ICC {icc_facts.get('description')!r} read literally (TRC, colorants, Bradford D50→D65)"
    if not nclx:
        raise NotRun("the file carries neither an ICC profile nor an nclx colour description")
    space = NCLX_SPACES.get((nclx[0], nclx[1]))
    if space is None:
        raise NotRun(f"nclx primaries/transfer {nclx[0]}/{nclx[1]} are not read here")
    definition = structure.SPACES[space]
    srgb_eotf = lambda v: np.where(v <= 0.04045, v / 12.92, np.power((np.clip(v, 0.0, 1.0) + 0.055) / 1.055, 2.4))  # noqa: E731
    to_xyz = np.asarray(structure.rgb_to_xyz(definition["primaries"], definition["white"]))
    return [srgb_eotf] * 3, np.linalg.solve(rec2020_to_xyz, to_xyz), f"nclx {nclx[0]}/{nclx[1]} read as {space} (no ICC)"


def decode(path, fmt):
    """(R′G′B′ float64 H×W×3 in [0, 1], decoder name, facts) by the verifier's independent decoder."""
    if fmt == "jpeg":
        with Image.open(path) as image:
            data = np.asarray(image.convert("RGB"), dtype=np.float64) / 255.0
        return data, f"Pillow {PIL.__version__} (libjpeg-turbo)", {}
    if fmt == "avif":
        if not features.check("avif"):
            raise NotRun("Pillow has no AVIF plugin (independent AVIF decoder missing)")
        with Image.open(path) as image:
            data = np.asarray(image.convert("RGB"), dtype=np.float64) / 255.0
        return data, f"Pillow {PIL.__version__} AVIF (libavif {features.version('avif')}; bilinear chroma)", {}
    if fmt == "heic":
        if pillow_heif is None:
            raise NotRun(pixels.HEIC_DECODER_MISSING)
        rgb, facts = chroma_decode.decode_heif_bilinear(path)
        name = (f"libheif {facts['libheif']} Y′CbCr planes, bilinear chroma {facts['chroma']} at location {facts['location']} "
                f"({facts['locationRule']}), matrix {facts['matrix']} {'full' if facts['fullRange'] else 'limited'} range")
        return np.asarray(rgb, dtype=np.float64), name, facts
    raise NotRun(f"no decoder for {fmt}")


def patch_means(rgb_prime, reading):
    """The mean linear Rec.2020 of each stripe's central 8×8 pixels (16×3)."""
    side, stripe, sample = CHART["side"], CHART["stripe"], CHART["sample"]
    eotfs, to_rec2020, _ = reading
    top = side // 2 - sample // 2
    means = []
    for index in range(len(CHART["linearSRGBPatches"])):
        left = index * stripe + stripe // 2 - sample // 2
        block = rgb_prime[top:top + sample, left:left + sample, :3]
        linear = np.stack([eotfs[c](block[..., c]) for c in range(3)], axis=-1)
        means.append((linear.reshape(-1, 3) @ to_rec2020.T).mean(axis=0))
    return np.asarray(means)


def lab_rec2020(linear):
    return pixels.lab(np.asarray(linear, dtype=np.float64), "rec2020-bt709")


def chroma_of(path, fmt, facts):
    """The app file's chroma subsampling label, read from the file itself."""
    if fmt == "jpeg":
        label = jpeg_subsampling(facts.get("chroma"))
        if label is None:
            raise NotRun(f"JPEG SOF sampling factors {facts.get('chroma')} are not 4:4:4, 4:2:2 or 4:2:0")
        return label
    label = facts.get("chroma")
    if label not in HEIF_CHROMA:
        raise NotRun(f"chroma format {label!r} is not 4:4:4, 4:2:2 or 4:2:0")
    return label


def encode_reference(fmt, chart, app_path, facts, icc, nclx, quality, out):
    """Write the reference chart with the verifier's codec; returns what was used (recorded per row)."""
    chroma = chroma_of(app_path, fmt, facts)
    used = {"chroma": chroma, "iccBytes": len(icc) if icc else 0}
    if fmt == "jpeg":
        with Image.open(app_path) as app:
            tables = {k: list(v) for k, v in app.quantization.items()}
        options = {"qtables": tables, "subsampling": PILLOW_JPEG_SUBSAMPLING[chroma], "optimize": False}
        if icc:
            options["icc_profile"] = icc
        Image.fromarray(chart, "RGB").save(out, "JPEG", **options)
        with Image.open(out) as written:
            used["qtablesIdentical"] = {k: list(v) for k, v in written.quantization.items()} == tables
        used.update({"encoder": f"Pillow {PIL.__version__} JPEG (libjpeg-turbo)", "quality": "the app file's own DQT tables",
                     "imageIOQuality": quality})
        if not used["qtablesIdentical"]:
            raise NotRun("the reference JPEG's quantisation tables differ from the app file's")
    elif fmt == "heic":
        if pillow_heif is None:
            raise NotRun(pixels.HEIC_DECODER_MISSING)
        q = encoder_quality(quality)
        # The Y′CbCr matrix and range are left at libheif's default (BT.601, full range, signalled as such). Measured
        # with the pinned pillow-heif 1.8.1 / libheif 1.23.6 (self-test HeicNclxIsNotCopied): its encoder converts with
        # BT.601 full range whatever matrix/range is requested, yet signals the requested ones, so copying the app
        # file's would write a reference whose signalled matrix is false. The two files' matrices are recorded.
        options = {"quality": q, "chroma": HEIF_CHROMA[chroma]}
        frame = pillow_heif.from_bytes(mode="RGB", size=(chart.shape[1], chart.shape[0]), data=chart.tobytes())
        if icc:
            options["icc_profile"] = icc
        frame.save(out, **options)
        used.update({"encoder": f"pillow-heif {pillow_heif.__version__} ({pillow_heif.libheif_info().get('HEIF')})", "quality": q,
                     "imageIOQuality": quality, "ycbcr": "libheif default (BT.601, full range)"})
    elif fmt == "avif":
        if not features.check("avif"):
            raise NotRun("Pillow has no AVIF plugin (independent AVIF encoder missing)")
        from PIL import _avif  # noqa: PLC0415
        if not _avif.encoder_codec_available("aom"):
            raise NotRun("Pillow's libavif has no aom encoder")
        q = encoder_quality(quality)
        full = True if not nclx else bool(nclx[3])
        options = {"quality": q, "subsampling": chroma, "codec": "aom", "speed": AVIF_SPEED, "range": "full" if full else "limited"}
        if icc:
            options["icc_profile"] = icc
        Image.fromarray(chart, "RGB").save(out, "AVIF", **options)
        used.update({"encoder": f"Pillow {PIL.__version__} AVIF (libavif {features.version('avif')}, aom)", "quality": q,
                     "imageIOQuality": quality, "speed": AVIF_SPEED, "range": options["range"]})
    else:
        raise NotRun(f"no reference encoder for {fmt}")
    ref_facts, ref_icc, ref_nclx = file_tag(out, fmt)
    used["referenceNclx"] = ref_nclx
    used["appNclx"] = nclx
    if (ref_icc or None) != (icc or None):
        raise NotRun("the reference could not carry the app file's ICC bytes identically")
    if chroma_of(out, fmt, ref_facts) != chroma:
        raise NotRun(f"the reference's chroma {chroma_of(out, fmt, ref_facts)} differs from the app file's {chroma}")
    if fmt == "heic":
        # Recorded, not required: the Y′CbCr matrix and range each file signals (nclx box, else the HEVC VUI).
        signalled = {}
        for name, source in (("app", app_path), ("reference", out)):
            planes = chroma_decode.heif_planes(source)
            signalled[name] = {"matrix": planes["matrix"], "fullRange": planes["fullRange"], "source": planes["colourSource"]}
        used["ycbcrMatrix"] = signalled
    elif fmt == "avif":
        # Recorded, not required: the Y′CbCr matrix and range each file signals (Pillow cannot choose AVIF's matrix).
        used["ycbcrMatrix"] = {name: ({"matrix": tag[2], "fullRange": bool(tag[3])} if tag else None)
                               for name, tag in (("app", nclx), ("reference", ref_nclx))}
    return used


def same_settings(fmt, app_path, app_facts, app_icc, app_nclx, ref_path, ref_facts, ref_icc, ref_nclx):
    """Whether the same-encoder reference carries the app file's profile bytes, nclx and chroma subsampling."""
    found = {"iccIdentical": (ref_icc or None) == (app_icc or None)}
    try:
        found["chroma"] = {"app": chroma_of(app_path, fmt, app_facts), "reference": chroma_of(ref_path, fmt, ref_facts)}
    except NotRun as error:
        found["chroma"] = {"error": str(error)}
    found["chromaIdentical"] = "error" not in found["chroma"] and found["chroma"]["app"] == found["chroma"]["reference"]
    if fmt in ("heic", "avif"):
        found["nclx"] = {"app": app_nclx, "reference": ref_nclx}
        found["nclxIdentical"] = (list(app_nclx or [])[:4] == list(ref_nclx or [])[:4])
    else:
        found["nclxIdentical"] = True
    found["identical"] = bool(found["iccIdentical"] and found["chromaIdentical"] and found["nclxIdentical"])
    return found


def verifier_encoded_reference(fmt, codes, app_path, facts, icc, nclx, quality, scratch, name, app_lab, oracle_lab):
    """REPORT-ONLY (ADR-116 item 4): the oracle's codes written by the verifier's own codec libraries and decoded by its
    decoders; its ΔE00 against the app file. Never decides a verdict; an error is recorded, not raised."""
    try:
        out = os.path.join(scratch, f"verifier-reference-{os.path.splitext(name)[0]}{EXTENSIONS[fmt]}")
        used = encode_reference(fmt, chart_of(codes), app_path, facts, icc, nclx, quality, out)
        rgb, decoder, _ = decode(out, fmt)
        ref_facts, _, ref_nclx = file_tag(out, fmt)
        lab = lab_rec2020(patch_means(rgb, colour_reading(ref_facts["icc"], ref_nclx)))
        versus_app = pixels.delta_e00(app_lab, lab)
        versus_oracle = pixels.delta_e00(oracle_lab, lab)
        return {"label": "report-only: a different encoder (ADR-116 item 4)", "encoder": used, "decoder": decoder,
                "maxDeltaE00VsApp": float(versus_app.max()), "perPatchVsApp": [float(x) for x in versus_app],
                "meanDeltaE00VsOracle": float(versus_oracle.mean())}
    except Exception as error:  # noqa: BLE001 - report-only
        return {"label": "report-only: a different encoder (ADR-116 item 4)", "error": f"{type(error).__name__}: {error}"}


def emit_codes(charts):
    """--emit-codes: the oracle's exact codes per sidecar, from the app file's own ICC (or its declared curve), into
    <stem>.codes.json. Returns 0 when every chart got its codes, 3 when one could not (NOT RUN), 2 on a setup error."""
    if SETUP_MISSING:
        print(json.dumps({"result": "NOT RUN", "setupMissing": SETUP_MISSING}))
        return 2
    emitted, missing = 0, []
    for name in sorted(os.listdir(charts)):
        if not name.endswith(".json") or name.endswith(".codes.json") or name.startswith("verification"):
            continue
        path = os.path.join(charts, name)
        try:
            with open(path) as handle:
                sidecar = json.load(handle)
        except (OSError, ValueError):
            continue
        if sidecar.get("schema") != SCHEMA:
            continue
        out = {"schema": CODES_SCHEMA, "sidecar": name, "file": sidecar.get("file")}
        try:
            problems = chart_problems(sidecar)
            if problems:
                raise Fail("; ".join(problems))
            encoding = export_intent.color_encoding({"colorSpace": sidecar.get("colorSpace"), "format": sidecar.get("format")})
            facts, _, _ = file_tag(os.path.join(charts, os.path.basename(str(sidecar.get("file")))), sidecar.get("format"))
            codes, source = exact_codes(encoding, facts["icc"])
            out.update({"encoding": encoding, "codes": codes.tolist(), "curve": source})
            emitted += 1
        except (NotRun, Fail) as error:
            out["notRun"] = str(error)
            missing.append(name)
        except Exception as error:  # noqa: BLE001 - recorded
            out["notRun"] = f"{type(error).__name__}: {error}"
            missing.append(name)
        with open(os.path.join(charts, os.path.splitext(name)[0] + ".codes.json"), "w") as handle:
            json.dump(out, handle, indent=1, sort_keys=True)
    print(json.dumps({"emitted": emitted, "missing": missing}))
    return 0 if emitted and not missing else 3


def judge(sidecar_path, scratch):
    """One judged row of a sidecar and its chart file."""
    with open(sidecar_path) as handle:
        sidecar = json.load(handle)
    folder = os.path.dirname(os.path.abspath(sidecar_path))
    row = {"sidecar": os.path.basename(sidecar_path), "file": sidecar.get("file"), "role": sidecar.get("role", "product"),
           "format": sidecar.get("format"), "bitDepth": sidecar.get("bitDepth"), "colorSpace": sidecar.get("colorSpace"),
           "encoding": sidecar.get("encoding"), "imageIOQuality": sidecar.get("imageIOQuality")}
    try:
        problems = chart_problems(sidecar)
        # The output encoding by the verifier's own rule (export_intent), never the app's word alone.
        row["encoding"] = export_intent.color_encoding({"colorSpace": sidecar.get("colorSpace"), "format": sidecar.get("format")})
        if sidecar.get("encoding") != row["encoding"]:
            problems.append(f"sidecar encoding {sidecar.get('encoding')!r} != {row['encoding']!r} (export_intent's rule for "
                            f"{sidecar.get('colorSpace')!r})")
        if row["role"] not in ("product", "control-plus3"):
            problems.append(f"role {row['role']!r}")
        if problems:
            raise Fail("; ".join(problems))
        path = os.path.join(folder, os.path.basename(str(sidecar.get("file"))))
        if not os.path.isfile(path):
            raise Fail(f"chart file {sidecar.get('file')!r} missing")
        with open(path, "rb") as handle:
            row["sha256"] = hashlib.sha256(handle.read()).hexdigest()
        if SETUP_MISSING:
            raise NotRun(SETUP_MISSING)
        fmt = row["format"]
        if fmt == "heic" and pillow_heif is None:
            raise NotRun(pixels.HEIC_DECODER_MISSING)
        facts, icc, nclx = file_tag(path, fmt)
        if (facts["width"], facts["height"]) != (CHART["side"], CHART["side"]):
            raise Fail(f"chart size {facts['width']}x{facts['height']} != {CHART['side']}²")
        if facts["bitDepth"] != 8:
            raise Fail(f"stream depth {facts['bitDepth']} is not 8")
        row["tag"] = {"icc": (facts["icc"] or {}).get("description"), "iccSha256": (facts["icc"] or {}).get("sha256"), "nclx": nclx,
                      "reportOnly_iccMatchesDeclared": (structure.check_icc(facts["icc"], row["encoding"]) if facts["icc"] else None)}
        codes, curve_source = exact_codes(row["encoding"], facts["icc"])
        row["oracleCodes"] = codes.tolist()
        row["oracleCurve"] = curve_source
        # ADR-116 item 4: the judged reference is the one the test wrote with the app's encoder implementation (ImageIO)
        # and the app's settings, from exactly the codes computed here.
        reference = sidecar.get("reference")
        if not isinstance(reference, dict) or not reference.get("file"):
            raise NotRun("no same-encoder reference in the sidecar (ADR-116 item 4: the test writes it with the app's encoder "
                         "implementation; run --emit-codes first)")
        row["reference"] = {"file": reference.get("file"), "encoder": reference.get("encoder"),
                            "imageIOQuality": reference.get("imageIOQuality")}
        if reference.get("codes") != row["oracleCodes"]:
            raise Fail("the reference was not written from the oracle's exact codes computed here "
                       f"({reference.get('codes')!r} != {row['oracleCodes']!r})")
        reference_path = os.path.join(folder, os.path.basename(str(reference["file"])))
        if not os.path.isfile(reference_path):
            raise Fail(f"reference file {reference['file']!r} missing")
        ref_facts, ref_icc, ref_nclx = file_tag(reference_path, fmt)
        if (ref_facts["width"], ref_facts["height"]) != (CHART["side"], CHART["side"]) or ref_facts["bitDepth"] != 8:
            raise Fail(f"reference {ref_facts['width']}x{ref_facts['height']} at {ref_facts['bitDepth']} bits")
        same = same_settings(fmt, path, facts, icc, nclx, reference_path, ref_facts, ref_icc, ref_nclx)
        row["reference"]["sameSettings"] = same
        if not same["identical"]:
            raise NotRun(f"the reference's tag or subsampling differs from the app file's: {same}")
        app_rgb, app_decoder, _ = decode(path, fmt)
        ref_rgb, ref_decoder, _ = decode(reference_path, fmt)
        for name, rgb in (("app", app_rgb), ("reference", ref_rgb)):
            if rgb.shape[:2] != (CHART["side"], CHART["side"]):
                raise Fail(f"the {name} decode is {rgb.shape[1]}x{rgb.shape[0]}")
        app_reading = colour_reading(facts["icc"], nclx)
        ref_reading = colour_reading(ref_facts["icc"], ref_nclx)
        app_lab = lab_rec2020(patch_means(app_rgb, app_reading))
        ref_lab = lab_rec2020(patch_means(ref_rgb, ref_reading))
        oracle_lab = lab_rec2020(oracle_rec2020())
        against_reference = pixels.delta_e00(app_lab, ref_lab)
        against_oracle = pixels.delta_e00(oracle_lab, app_lab)
        reference_against_oracle = pixels.delta_e00(oracle_lab, ref_lab)
        row["reportOnly_verifierEncodedReference"] = verifier_encoded_reference(
            fmt, codes, path, facts, icc, nclx, float(sidecar.get("imageIOQuality")), scratch, row["sidecar"], app_lab, oracle_lab)
        row["decoders"] = {"app": app_decoder, "reference": ref_decoder, "colourReading": {"app": app_reading[2], "reference": ref_reading[2]}}
        row["gateA"] = {"maxDeltaE00VsReference": float(against_reference.max()), "perPatch": [float(x) for x in against_reference],
                        "limit": GATE_A_MAX_DELTA_E00, "pass": bool(float(against_reference.max()) <= GATE_A_MAX_DELTA_E00)}
        mean = float(against_oracle.mean())
        row["gateB"] = {"meanDeltaE00VsOracle": mean, "limit": GATE_B_MEAN_DELTA_E00, "pass": bool(mean <= GATE_B_MEAN_DELTA_E00),
                        "judged": row["role"] == "product"}
        row["reportOnly"] = {"perPatchDeltaE00VsOracle": [float(x) for x in against_oracle], "maxDeltaE00VsOracle": float(against_oracle.max()),
                             "referencePerPatchDeltaE00VsOracle": [float(x) for x in reference_against_oracle],
                             "referenceMeanDeltaE00VsOracle": float(reference_against_oracle.mean())}
    except NotRun as error:
        row["notRun"] = str(error)
    except Fail as error:
        row["problem"] = str(error)
    except Exception as error:  # noqa: BLE001 - every unexpected failure is a recorded FAIL
        row["problem"] = f"{type(error).__name__}: {error}"
    row["result"] = row_verdict(row)
    return row


def versions():
    found = {"python": sys.version.split()[0]}
    if np is not None:
        found.update({"numpy": np.__version__, "Pillow": PIL.__version__, "PillowAVIF": features.version("avif") if features.check("avif") else None})
    found["pillow-heif"] = pillow_heif.__version__ if pillow_heif is not None else None
    if pillow_heif is not None:
        info = pillow_heif.libheif_info()
        found.update({"libheif": info.get("libheif"), "x265": info.get("HEIF")})
    return found


def run(charts, output):
    sidecars = sorted(os.path.join(charts, name) for name in os.listdir(charts)
                      if name.endswith(".json") and not name.endswith(".codes.json") and not name.startswith("verification"))
    rows = []
    scratch = tempfile.mkdtemp(prefix="adr116-reference-")
    try:
        for sidecar in sidecars:
            try:
                with open(sidecar) as handle:
                    if json.load(handle).get("schema") != SCHEMA:
                        continue
            except (OSError, ValueError):
                continue
            rows.append(judge(sidecar, scratch))
    finally:
        for name in os.listdir(scratch):
            os.remove(os.path.join(scratch, name))
        os.rmdir(scratch)
    verdict = run_verdict(rows)
    report = {
        "assertion": "ADR-116 gates A and B (8-bit lossy exports), judged by the verifier", "result": verdict,
        "thresholds": {"gateAMaxDeltaE00PerPatchVsReference": GATE_A_MAX_DELTA_E00, "gateBMeanDeltaE00VsOracle": GATE_B_MEAN_DELTA_E00},
        "qualityMapping": QUALITY_MAPPING, "chart": CHART, "rows": rows, "versions": versions(), "setupMissing": SETUP_MISSING,
        "method": "oracle codes analytic (BT.2087 → published-primaries matrix → the file's ICC curve inverse, round half to even), "
                  "computed here; the judged reference written by the test with the app's encoder implementation (ImageIO) and "
                  "settings from exactly those codes (ADR-116 item 4); both decoded by the verifier's decoders (Pillow; pillow-heif "
                  "planes with ADR-114 bilinear chroma), each through its own tag read literally; ImageIO and ColorSync decode "
                  "nothing here; a verifier-encoded reference (Pillow/pillow-heif) is report-only",
        "decision": "ADR-116 items 2 and 4 (user 2026-11-02; clarification 2026-11-03); ADR-115 review D-7",
        "limitations": [
            "the reference shares the app's encoder (ImageIO) by design (ADR-116 item 4): an error inside ImageIO's encoder that "
            "both share is not gate A's to find (V162 and the lossless rows cover the encoding chain)",
            "the reference is encoded with the app's settings (quality, colour space, orientation, no thumbnail) but without the "
            "metadata dictionaries, which do not change pixels",
        ],
    }
    with open(output, "w") as handle:
        json.dump(report, handle, indent=2, sort_keys=True)
    print(json.dumps({"result": verdict, "rows": len(rows), "failed": [r["sidecar"] for r in rows if r["result"] == "FAIL"],
                      "notRun": sorted({r["notRun"] for r in rows if r.get("notRun")})}))
    return {"PASS": 0, "FAIL": 1, "NOT RUN": 3}[verdict]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--charts", required=True, help="the folder of chart files and sidecars the Swift test wrote")
    parser.add_argument("--emit-codes", action="store_true", help="write each chart's exact oracle codes (<stem>.codes.json) and stop")
    parser.add_argument("--output", help="default: <charts>/verification-adr116.json")
    args = parser.parse_args(argv)
    if not os.path.isdir(args.charts):
        print(f"usage error: {args.charts} is not a folder", file=sys.stderr)
        return 2
    if args.emit_codes:
        return emit_codes(os.path.abspath(args.charts))
    return run(os.path.abspath(args.charts), args.output or os.path.join(os.path.abspath(args.charts), "verification-adr116.json"))


if __name__ == "__main__":
    sys.exit(main())
