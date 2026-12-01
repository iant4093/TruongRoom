#!/usr/bin/env python3
"""Writes the S09 golden recipe fixtures (graph v1 and v2, exposure and basicTone v1), the
expected outcome of every S09 recipe fuzz seed, and the G3 fixtures (graph v3: every declared
operation kind, the canonical order, the graph-version gate). Standard library only; synthetic,
project-made (MIT), no private bytes.

  Tests/Fixtures/recipes/s09-golden.json       recipes the app can write or must read, with the
                                               values an independent reader must find in them
  Tests/Fixtures/recipes/s09-seed-expect.json  Tests/Fixtures/fuzz-seeds/recipe/05…18: the strict
                                               parser's outcome and the catalog codec's outcome
  Tests/Fixtures/recipes/g3-golden.json        graph v3: the canonical kind list, one sample of
                                               every operation kind this build declares but
                                               cannot render (each must be "unsupported"), and
                                               the recipes this build writes at graph 3
  Tests/Fixtures/recipes/g3-seed-expect.json   the G3 fuzz seeds 19…49: bytes and outcomes
                                               (Tests/Fuzz/make_seeds.py writes the files)
  Tests/Fixtures/recipes/s08-golden.json       S08 (whiteBalance v1): recipes with a white balance
                                               the app can write or must read, and what an
                                               independent reader must find in them
  Tests/Fixtures/recipes/s08-seed-expect.json  the S08 fuzz seeds (fuzz-seeds/recipe/s08-NN-…):
                                               bytes and outcomes
  Tests/Fixtures/recipes/s13-golden.json       S13 (sharpen v1, noiseReduction v1): recipes the app
                                               can write or must read, with what an independent
                                               reader must find in them
  Tests/Fixtures/recipes/s13-seed-expect.json  the S13 fuzz seeds (fuzz-seeds/recipe/s13-NN-…):
                                               bytes and outcomes
  Tests/Fixtures/recipes/s14-golden.json       S14 (detailBand v1; dehaze refused): recipes the app
                                               can write or must refuse, with what an independent
                                               reader must find in them
  Tests/Fixtures/recipes/s14-seed-expect.json  the S14 fuzz seeds (fuzz-seeds/recipe/s14-NN-…):
                                               bytes and outcomes

S08 made `whiteBalance` available. Its G3 seed keeps its number (21) and loses "-unavailable"; a
kind filled after G3 moves from G3_RESERVED to G3_FILLED, so no other seed is renumbered.
S13 made `noiseReduction` and `sharpen` available the same way (G3 seeds 22 and 32). Luminance
Detail, Color Detail and Color Smoothness are reserved fields of noiseReduction v1: the parser
reads them, the catalog codec refuses a non-default value ("codec": "refused").
S14 made `detailBand` available the same way (G3 seed 27 loses "-unavailable"). `dehaze` stays
reserved (ADR-062 item 4: blocked after two cards): G3 seed 26 and the S14 dehaze seeds are
"unsupported", never decoded.
  Tests/Fixtures/recipes/s10-golden.json       S10: graph-3 recipes with `presence` and
                                               `colorMixer` v1 the app writes or must read
  Tests/Fixtures/recipes/s10-seed-expect.json  S10: the fuzz seeds s10-01…: bytes and outcomes
  Tests/Fixtures/recipes/s11-golden.json       S11: graph-3 recipes with `toneCurve` v1 the app
                                               writes or must read
  Tests/Fixtures/recipes/s11-seed-expect.json  S11: the fuzz seeds s11-01…: bytes and outcomes
  Tests/Fixtures/recipes/s12-golden.json       S12: graph-3 recipes with `colorGrade` v1 the app
                                               writes or must read
  Tests/Fixtures/recipes/s12-seed-expect.json  S12: the fuzz seeds s12-01…: bytes and outcomes
  Tests/Fixtures/recipes/s15-golden.json       S15: graph-3 recipes with `postCropVignette` and
                                               `grain` v1 the app writes or must read
  Tests/Fixtures/recipes/s15-seed-expect.json  S15: the fuzz seeds s15-01…: bytes and outcomes
  Tests/Fixtures/recipes/s16-golden.json       S16: recipes with a `crop` v1 operation and the
                                               values an independent reader must find in them
  Tests/Fixtures/recipes/s16-seed-expect.json  S16: the crop fuzz seeds (`s16-NN-….json`): bytes
                                               and the strict parser's and the codec's outcomes
  Tests/Fixtures/recipes/s16b-golden.json      S16b: recipes with a `perspective` v1 operation and
                                               the values an independent reader must find in them
  Tests/Fixtures/recipes/s16b-seed-expect.json S16b: the perspective fuzz seeds (`s16b-NN-….json`)
  Tests/Fixtures/recipes/s17b-golden.json      S17b: recipes with `lensProfile` v1 and `lensManual` v1
                                               operations and what an independent reader must find
  Tests/Fixtures/recipes/s17b-seed-expect.json S17b: the lens fuzz seeds (`s17b-NN-….json`)
  Tests/Fixtures/recipes/s17c-golden.json      S17c: recipes with a `caAuto` v1 or (ADR-131) v2 operation (Remove Chromatic
                                               Aberration and its estimate) and what a reader must find
  Tests/Fixtures/recipes/s17c-seed-expect.json S17c: the caAuto fuzz seeds (`s17c-NN-….json`)
  Tests/Fixtures/recipes/s17d-golden.json      S17d: recipes with a `defringe` v1 operation (the purple and
                                               green Defringe amounts and hue windows) and what a reader must find
  Tests/Fixtures/recipes/s17d-seed-expect.json S17d: the defringe fuzz seeds (`s17d-NN-….json`)

S17b made `lensProfile` and `lensManual` available: G3 seeds 23 and 24 lose "-unavailable", the G3
sample of lensProfile is a valid v1 encoding, and the S08/S13 seeds that used lensProfile as a
still-reserved kind now use cameraLook (S18).
S17c made `caAuto` available: G3 seed 33 loses "-unavailable"; its G3 sample was already a valid
caAuto v1 encoding (an estimated result).
S17d made `defringe` available: G3 seed 36 loses "-unavailable" (its G3 sample was already a valid
defringe v1 encoding). The kinds still reserved are cameraLook (S18) and dehaze (blocked), and both sit
before the detail and color operations, so the seeds that used defringe as a still-reserved kind
*after* another operation now put dehaze (or cameraLook) *before* it and are renamed to say so (each
keeps its number): G3 49, s13-36, s14-24, s11-41, s12-29, s15-37 and s17c-26.
ADR-130 made `dehaze` version 1 available (card 5's approximation): G3 seed 26 loses "-unavailable" and its sample is a
valid dehaze v1 encoding. No declared kind is reserved any more, so every seed and fixture that used dehaze as "the
still-reserved kind" now uses a later dehaze version (version 2: "operation dehaze version 2 is not available in this
build", parameters unread), keeping its number, name and outcome; the S14 Dehaze fixtures are version 2 likewise.

The bytes are sorted-key compact JSON written here with json.dumps, independently of the Swift
encoder: the Swift tests require the app's encoder to produce exactly these bytes (U-REC).
Highlights and Shadows are ordinary fields of basicTone v1 since S09b (ADR-063 item 3): the
parser always read them, and the catalog codec maps them like the other three ("codec": "ok";
before S09b a non-zero value was refused, ADR-058.2).

Usage: python3 Tests/Fixtures/recipes/make_recipe_fixtures.py
"""
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
ASSET = "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"
DEFAULT = {"decoderSelection": "providerDefault", "kind": "cameraRaw"}
PINNED = {"decoderSelection": "pinned", "decoderVersion": "9", "kind": "cameraRaw", "providerID": "apple.cirawfilter"}
FIELDS = ("contrast", "highlights", "shadows", "whites", "blacks")


def recipe_bytes(graph, hundredths, tone, pinned):
    operations = []
    if hundredths:
        operations.append({"id": "exposure", "params": {"ev": hundredths / 100}, "version": 1})
    if any(tone.values()):
        operations.append({"id": "basicTone", "params": {key: tone[key] for key in FIELDS}, "version": 1})
    document = {"acceptedArtifacts": [], "graphVersion": graph, "maskRoots": [], "operations": operations,
                "profileDependencies": [], "providerConfig": PINNED if pinned else DEFAULT, "schemaVersion": 1,
                "sourceAssetID": ASSET}
    text = json.dumps(document, sort_keys=True, separators=(",", ":"))
    # JSONEncoder writes 5.0 as 5 and 0.37 as 0.37; json.dumps writes whole floats as "5.0".
    for whole in range(-5, 6):
        text = text.replace('"ev":%d.0}' % whole, '"ev":%d}' % whole)
    return text


def golden(name, graph, hundredths=0, pinned=True, codec="ok", note="", **tone):
    values = {key: tone.get(key, 0) for key in FIELDS}
    return {"name": name, "bytes": recipe_bytes(graph, hundredths, values, pinned), "graphVersion": graph,
            "exposureHundredths": hundredths, "tone": values, "pinned": pinned, "codec": codec, "note": note}


# ---------------------------------------------------------------------------------------------
# G3: graph v3. The canonical recipe array order (S10-S15 operator sheets 0.10 amended by C16-1),
# written here by hand, independently of the Swift tables: (id, first graph version).
G3_KINDS = [
    ("whiteBalance", 2), ("noiseReduction", 3), ("lensProfile", 3), ("lensManual", 3), ("cameraLook", 3), ("exposure", 1),
    ("dehaze", 3), ("detailBand", 3), ("basicTone", 2), ("presence", 3), ("toneCurve", 3), ("colorMixer", 3),
    ("colorGrade", 3), ("sharpen", 3), ("caAuto", 3), ("perspective", 3), ("crop", 3), ("defringe", 3),
    ("postCropVignette", 3), ("grain", 3),
]
# A slice that fills a slot adds its kind here; its sample then moves from "reserved" to "filled"
# and its seed loses the "-unavailable" suffix (the seed keeps its number). S16: crop (seed 35); S16b: perspective (seed 34);
# S17b: lensProfile and lensManual (seeds 23 and 24). S17c: caAuto (seed 33). S17d: defringe (seed 36).
G3_AVAILABLE = ("whiteBalance", "noiseReduction", "exposure", "detailBand", "basicTone", "sharpen", "presence", "toneCurve",
                "colorMixer", "colorGrade", "postCropVignette", "grain", "crop", "perspective", "lensProfile", "lensManual",
                "caAuto", "cameraLook", "defringe", "dehaze")
# ADR-130: no declared kind is reserved; "the reserved operation" of the seeds below is a dehaze version this build does
# not render (2), whose parameters are never read.
RESERVED_VERSION = 2
# S18a made `cameraLook` available (G3 seed 25 loses "-unavailable"). Its sample names the synthetic test look with a
# made-up hash: the decoder reads the reference only; whether a copy of the app has those bytes is a render-time
# question (missingProfile), never a decoding one. Seeds that used cameraLook as "the still-reserved kind" use dehaze.
IDENTITY_KNOTS = [[0, 0], [255, 255]]
ZERO8 = [0] * 8

# One sample per declared kind other than exposure and basicTone. The parameter shapes follow the
# accepted sheets where one exists (S08 sheet; S10-S15 sheets 0.10; S16 brief 1; S17 brief 5);
# `cameraLook` has no accepted encoding yet, so its sample is a placeholder (S16b adopted the
# `perspective` placeholder's key set as perspective v1). The
# values are synthetic. A kind this build cannot render (not in G3_AVAILABLE) must not be read:
# its recipe is "unsupported". A kind it can render (S10: presence, colorMixer; S11: toneCurve; S15:
# postCropVignette, grain; S16: crop; S16b: perspective) decodes.
G3_SAMPLES = {
    "whiteBalance": {"mode": "custom", "temperature": 5300, "tint": 16},
    "noiseReduction": {"color": 25, "colorDetail": 50, "colorSmoothness": 50, "luminance": 20, "luminanceContrast": 0,
                       "luminanceDetail": 50},
    # S17b adopted the placeholder as lensProfile v1: `center` and `realFocal` moved to `resolved`, which also
    # records `orientation`; `profile` gained `calibAspect` and `name` (LensOperationParsers.swift).
    "lensProfile": {
        "enable": True,
        "profile": {"calibAspect": 1.5, "calibCrop": 1.5, "key": "Example|Example 50mm F1.8", "mountRelation": "native",
                    "name": "Example 50mm F1.8", "source": "lensfun", "sourceVersion": "0" * 40},
        "resolved": {"center": [0, 0], "distortion": {"model": "ptlens", "terms": [-0.002, 0.02, -0.0005]},
                     "flags": ["focusDistanceAssumed"], "imageCrop": 1.5, "orientation": 1, "realFocal": 50, "tca": None,
                     "vignetting": {"model": "pa", "terms": [-0.25, 0.35, -0.27]}},
        "scales": {"distortion": 100, "tca": 100, "vignetting": 100},
        "selection": {"mode": "auto", "ruleID": None},
        "shot": {"apertureSource": "exif", "distanceM": None, "fNumber": 5.6, "focalMM": 50, "focalSource": "exif"},
    },
    "lensManual": {"distortion": 12, "vignetting": {"amount": 20, "midpoint": 50}},
    "cameraLook": {"look": {"id": "test.synthetic.a", "sha256": "0123456789abcdef" * 4, "version": 1}},
    "dehaze": {"amount": 4},
    "detailBand": {"clarity": -12, "texture": 11},
    "presence": {"saturation": -3, "vibrance": 11},
    "toneCurve": {"blue": IDENTITY_KNOTS, "green": IDENTITY_KNOTS, "master": [[0, 10], [40, 36], [128, 130], [200, 212], [255, 245]],
                  "parametric": {"darks": 0, "highlights": 0, "lights": 0, "shadows": 0, "splits": [25, 50, 75]},
                  "red": IDENTITY_KNOTS},
    "colorMixer": {"gray": ZERO8, "hue": [0, 5, 0, 0, 0, 0, 0, 0], "luminance": ZERO8, "mode": "color", "saturation": ZERO8},
    "colorGrade": {"balance": 15, "blending": 100, "global": {"hue": 0, "lum": 0, "sat": 0},
                   "highlights": {"hue": 47, "lum": 0, "sat": 5}, "midtones": {"hue": 0, "lum": 0, "sat": 0},
                   "shadows": {"hue": 215, "lum": 0, "sat": 5}},
    "sharpen": {"amount": 40, "detail": 25, "masking": 0, "radiusTenths": 10},
    "caAuto": {"enabled": True, "resolved": {"c1B": 0.00011, "c1R": -0.00018, "c3B": 0.00002, "c3R": -0.00004,
                                             "status": "estimated"}},
    "perspective": {"aspect": 0, "horizontal": 0, "rotate": 0, "scale": 100, "vertical": 15, "x": 0, "y": 0},
    "crop": {"angle": 1.72, "aspect": {"h": 4, "w": 5}, "bottom": 0.978665, "constrain": True, "flipH": False, "left": 0.021335,
             "quarterTurns": 1, "right": 0.978665, "top": 0.021335},
    "defringe": {"greenAmount": 0, "greenHueHi": 60, "greenHueLo": 40, "purpleAmount": 4, "purpleHueHi": 70, "purpleHueLo": 30},
    "postCropVignette": {"amount": -2, "feather": 78, "highlights": 0, "midpoint": 45, "roundness": 0, "style": "highlightPriority"},
    "grain": {"amount": 10, "roughness": 38, "seed": 1653368407, "size": 20},
}
G3_EXPOSURE = {"id": "exposure", "params": {"ev": 0.37}, "version": 1}


def g3_tone(**values):
    return {"id": "basicTone", "params": {key: values.get(key, 0) for key in FIELDS}, "version": 1}


G3_RESERVED = {kind: params for kind, params in G3_SAMPLES.items() if kind not in G3_AVAILABLE}
G3_FILLED = {kind: params for kind, params in G3_SAMPLES.items() if kind in G3_AVAILABLE}


def g3_operation(kind, version=1, params=None):
    return {"id": kind, "params": G3_SAMPLES[kind] if params is None else params, "version": version}


def g3_bytes(operations, graph=3):
    document = {"acceptedArtifacts": [], "graphVersion": graph, "maskRoots": [], "operations": list(operations),
                "profileDependencies": [], "providerConfig": PINNED, "schemaVersion": 1, "sourceAssetID": ASSET}
    return json.dumps(document, sort_keys=True, separators=(",", ":"))


def g3_fixtures():
    assert [kind for kind, _ in G3_KINDS if kind not in G3_AVAILABLE] == list(G3_RESERVED), "one sample per reserved kind, in order"
    assert [kind for kind, _ in G3_KINDS if kind not in ("exposure", "basicTone")] == list(G3_SAMPLES), "one sample per kind, in order"
    reserved = [{"kind": kind, "operation": json.dumps(g3_operation(kind), sort_keys=True, separators=(",", ":")),
                 "bytes": g3_bytes([g3_operation(kind)]), "parser": "unsupported", "codec": "unsupported",
                 "reason": f"operation {kind} version 1 is not available in this build"} for kind in G3_RESERVED]
    # The samples of kinds a slice has filled since G3: each decodes (parser and codec "ok").
    filled = [{"kind": kind, "operation": json.dumps(g3_operation(kind), sort_keys=True, separators=(",", ":")),
               "bytes": g3_bytes([g3_operation(kind)]), "parser": "ok", "codec": "ok"} for kind in G3_FILLED]
    recipes = [
        golden("empty-v3", 3, note="an edit that returned every value to identity, written by this build"),
        golden("exposure-v3", 3, hundredths=37),
        golden("tone-v3", 3, contrast=12, whites=9, blacks=-5),
        golden("exposure-tone-v3", 3, hundredths=-150, contrast=12, whites=9, blacks=-5,
               note="canonical order: exposure (6th kind), then basicTone (9th kind)"),
        golden("tone-all-five-v3", 3, contrast=12, highlights=-30, shadows=18, whites=9, blacks=-5,
               note="all five fields of basicTone v1 at graph 3 (Highlights and Shadows since S09b)"),
    ]
    every = [g3_operation(kind) if kind in G3_SAMPLES else (G3_EXPOSURE if kind == "exposure" else g3_tone(contrast=12))
             for kind, _ in G3_KINDS]
    seeds = {}

    def seed(name, operations, parser, codec, graph=3):
        seeds[f"{19 + len(seeds):02d}-{name}.json"] = {"bytes": g3_bytes(operations, graph), "parser": parser, "codec": codec}

    seed("graph3-empty", [], "ok", "ok")
    seed("graph3-exposure-tone", [G3_EXPOSURE, g3_tone(contrast=-100, whites=100, blacks=100)], "ok", "ok")
    for kind in G3_SAMPLES:
        if kind in G3_RESERVED:
            seed(f"graph3-{kind}-unavailable", [g3_operation(kind)], "unsupported", "unsupported")
        else:
            seed(f"graph3-{kind}", [g3_operation(kind)], "ok", "ok")
    # ADR-130: every declared kind renders now, so one valid sample of each decodes.
    all_ok = "unsupported" if G3_RESERVED else "ok"
    seed("graph3-all-declared-canonical", every, all_ok, all_ok)
    seed("graph3-order-invalid", [g3_operation("presence"), g3_tone(contrast=12)], "malformed", "integrity")
    seed("graph3-reserved-twice-invalid", [g3_operation("crop"), g3_operation("crop")], "malformed", "integrity")
    seed("graph2-presence-invalid", [g3_operation("presence")], "malformed", "integrity", graph=2)
    seed("graph1-crop-invalid", [g3_operation("crop")], "malformed", "integrity", graph=1)
    seed("graph3-tone-all-five", [g3_tone(contrast=12, highlights=-30, shadows=18, whites=9, blacks=-5)], "ok", "ok")
    seed("graph3-unknown-operation", [{"id": "pointColor", "params": {}, "version": 1}], "unsupported", "unsupported")
    # ADR-144: presence version 2 (vibrance v2) is declared, so the later version is 3 (the file keeps its name).
    seed("graph3-reserved-later-version", [g3_operation("presence", version=3)], "unsupported", "unsupported")
    seed("graph3-geometry-suborder-invalid", [g3_operation("crop"), g3_operation("perspective")], "malformed", "integrity")
    seed("graph3-lens-after-look-invalid", [g3_operation("cameraLook"), g3_operation("lensProfile")], "malformed", "integrity")
    # A kind that is still reserved (S15 filled grain, S17d defringe and S18a cameraLook, which this seed used before;
    # ADR-130: no kind is reserved, so a later dehaze version stands for one).
    seed("graph3-reserved-params-unread", [g3_operation("dehaze", version=RESERVED_VERSION, params=5)], "unsupported", "unsupported")
    return {"asset": ASSET, "kinds": [{"id": kind, "since": since, "available": kind in G3_AVAILABLE} for kind, since in G3_KINDS],
            "reserved": reserved, "filled": filled, "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S08: whiteBalance v1 (S08/S09 operator sheet 0.6). `{"mode": "custom"|"auto", "temperature":
# integer kelvin 2000…50000, "tint": integer −150…150}`; As Shot is the absence of the operation.
def wb(mode="custom", temperature=5300, tint=16):
    return {"id": "whiteBalance", "params": {"mode": mode, "temperature": temperature, "tint": tint}, "version": 1}


def s08_recipe(name, graph=3, white_balance=None, hundredths=0, note="", **tone):
    values = {key: tone.get(key, 0) for key in FIELDS}
    operations = []
    if white_balance is not None:
        operations.append(wb(*white_balance))
    if hundredths:
        operations.append({"id": "exposure", "params": {"ev": hundredths / 100}, "version": 1})
    if any(values.values()):
        operations.append({"id": "basicTone", "params": values, "version": 1})
    text = g3_bytes(operations, graph)
    for whole in range(-5, 6):
        text = text.replace('"ev":%d.0}' % whole, '"ev":%d}' % whole)
    return {"name": name, "bytes": text, "graphVersion": graph, "exposureHundredths": hundredths, "tone": values, "pinned": True,
            "whiteBalance": None if white_balance is None else dict(zip(("mode", "temperature", "tint"), white_balance)),
            "codec": "ok", "note": note}


def s08_fixtures():
    fixtures = [
        s08_recipe("as-shot-v3", note="As Shot: no whiteBalance operation (WB-F1: the bytes of a recipe without white balance)"),
        s08_recipe("custom-v3", white_balance=("custom", 5300, 16)),
        s08_recipe("custom-v2", graph=2, white_balance=("custom", 5300, 16), note="graph 2 already declares whiteBalance (C-11)"),
        s08_recipe("custom-low-end-v3", white_balance=("custom", 2000, -150), note="both range ends, low"),
        s08_recipe("custom-high-end-v3", white_balance=("custom", 50000, 150), note="both range ends, high"),
        s08_recipe("custom-zero-tint-v3", white_balance=("custom", 6500, 0)),
        s08_recipe("auto-v3", white_balance=("auto", 4850, 9),
                   note="mode auto is part of the v1 format; this build never writes it (ADR-046 item 4)"),
        s08_recipe("wb-exposure-tone-v3", white_balance=("custom", 5300, 16), hundredths=37, contrast=12, whites=9, blacks=-5,
                   note="canonical order: whiteBalance (1st kind), exposure (6th), basicTone (9th)"),
        s08_recipe("wb-exposure-v3", white_balance=("custom", 4100, -22), hundredths=-150),
        s08_recipe("exposure-tone-v3", hundredths=-150, contrast=12, whites=9, blacks=-5,
                   note="the same edit without white balance: byte-identical to the G3 golden (WB-F1)"),
    ]
    seeds = {}

    def seed(name, operations, parser, codec, graph=3):
        seeds[f"s08-{1 + len(seeds):02d}-{name}.json"] = {"bytes": g3_bytes(operations, graph), "parser": parser, "codec": codec}

    exposure = G3_EXPOSURE
    seed("custom", [wb()], "ok", "ok")
    seed("auto", [wb("auto", 4850, 9)], "ok", "ok")
    seed("wb-exposure-tone", [wb(), exposure, g3_tone(contrast=12, whites=9, blacks=-5)], "ok", "ok")
    seed("range-ends", [wb("custom", 2000, -150)], "ok", "ok")
    seed("graph2", [wb("custom", 50000, 150)], "ok", "ok", graph=2)
    seed("asShot-mode-invalid", [wb("asShot")], "malformed", "integrity")
    seed("unknown-mode-invalid", [wb("daylight")], "malformed", "integrity")
    seed("temperature-low-invalid", [wb("custom", 1999, 0)], "malformed", "integrity")
    seed("temperature-high-invalid", [wb("custom", 50001, 0)], "malformed", "integrity")
    seed("tint-range-invalid", [wb("custom", 5300, 151)], "malformed", "integrity")
    seed("temperature-fraction-invalid", [wb("custom", 5300.5, 16)], "malformed", "integrity")
    seed("tint-string-invalid", [wb("custom", 5300, "16")], "malformed", "integrity")
    seed("missing-key-invalid", [{"id": "whiteBalance", "params": {"mode": "custom", "temperature": 5300}, "version": 1}],
         "malformed", "integrity")
    seed("extra-key-invalid", [{"id": "whiteBalance", "params": {"mode": "custom", "temperature": 5300, "tint": 16, "x": 5300},
                                "version": 1}], "malformed", "integrity")
    seed("twice-invalid", [wb(), wb("custom", 6000, 0)], "malformed", "integrity")
    seed("after-exposure-invalid", [exposure, wb()], "malformed", "integrity")
    seed("graph1-invalid", [wb()], "malformed", "integrity", graph=1)
    seed("later-version", [{"id": "whiteBalance", "params": {"mode": "custom", "temperature": 5300, "tint": 16}, "version": 2}],
         "unsupported", "unsupported")
    seed("params-not-object-invalid", [{"id": "whiteBalance", "params": [5300, 16], "version": 1}], "malformed", "integrity")
    # S13 made noiseReduction available and S17b lensProfile and lensManual: the kind after white balance that is
    # still reserved is cameraLook (S18).
    seed("wb-then-reserved", [wb(), g3_operation("dehaze", version=RESERVED_VERSION)], "unsupported", "unsupported")
    return {"asset": ASSET, "fixtures": fixtures}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S13: sharpen v1 and noiseReduction v1 (S10-S15 operator sheets 0.10). Lightroom's numbers:
# sharpen {amount 0…150, detail 0…100, masking 0…100, radiusTenths 5…30}, defaults 0/25/0/10
# (ADR-058.1: Amount starts at 0); noiseReduction six fields 0…100, defaults luminance 0,
# luminanceDetail 50, luminanceContrast 0, color 25, colorDetail 50, colorSmoothness 50. An
# operation with every field at its default is the absence of the operation.
SHARPEN_DEFAULTS = {"amount": 0, "detail": 25, "masking": 0, "radiusTenths": 10}
NOISE_DEFAULTS = {"color": 25, "colorDetail": 50, "colorSmoothness": 50, "luminance": 0, "luminanceContrast": 0, "luminanceDetail": 50}
NOISE_RESERVED_FIELDS = ("luminanceDetail", "colorDetail", "colorSmoothness")


def sharpen(**values):
    return {"id": "sharpen", "params": {**SHARPEN_DEFAULTS, **values}, "version": 1}


def noise(**values):
    return {"id": "noiseReduction", "params": {**NOISE_DEFAULTS, **values}, "version": 1}


def s13_recipe(name, sharpen_values=None, noise_values=None, white_balance=None, hundredths=0, graph=3, codec="ok", note="", **tone):
    values = {key: tone.get(key, 0) for key in FIELDS}
    operations = []
    if white_balance is not None:
        operations.append(wb(*white_balance))
    if noise_values is not None:
        operations.append(noise(**noise_values))
    if hundredths:
        operations.append({"id": "exposure", "params": {"ev": hundredths / 100}, "version": 1})
    if any(values.values()):
        operations.append({"id": "basicTone", "params": values, "version": 1})
    if sharpen_values is not None:
        operations.append(sharpen(**sharpen_values))
    text = g3_bytes(operations, graph)
    for whole in range(-5, 6):
        text = text.replace('"ev":%d.0}' % whole, '"ev":%d}' % whole)
    sharpened = None if sharpen_values is None else {**SHARPEN_DEFAULTS, **sharpen_values}
    reduced = None if noise_values is None else {**NOISE_DEFAULTS, **noise_values}
    return {"name": name, "bytes": text, "graphVersion": graph, "exposureHundredths": hundredths, "tone": values, "pinned": True,
            "whiteBalance": None if white_balance is None else dict(zip(("mode", "temperature", "tint"), white_balance)),
            "sharpen": sharpened, "noiseReduction": reduced,
            # A sharpen node exists only when Amount is not 0 (render identity is not recipe identity).
            "sharpenNode": bool(sharpened and sharpened["amount"] != 0),
            # The provider controls the noise reduction overrides (fields that are not their default).
            "noiseOverrides": sorted(control for field, control in (("luminance", "luminanceNoiseReductionAmount"),
                                                                    ("luminanceContrast", "contrastAmount"),
                                                                    ("color", "colorNoiseReductionAmount"))
                                     if reduced and reduced[field] != NOISE_DEFAULTS[field]),
            "codec": codec, "note": note}


def s13_fixtures():
    fixtures = [
        s13_recipe("defaults-v3", note="both operations at their defaults: no operation (D-F1: the bytes of a recipe without them)"),
        s13_recipe("sharpen-40-v3", sharpen_values={"amount": 40}),
        s13_recipe("sharpen-typical-v3", sharpen_values={"amount": 60, "radiusTenths": 12, "detail": 36, "masking": 30},
                   note="synthetic values in the range of a typical edited photo"),
        s13_recipe("sharpen-high-ends-v3", sharpen_values={"amount": 150, "radiusTenths": 30, "detail": 100, "masking": 100}),
        s13_recipe("sharpen-low-ends-v3", sharpen_values={"radiusTenths": 5, "detail": 0},
                   note="Amount 0 with a stored Radius and Detail: present in the recipe, no graph node (operator sheet 0.6)"),
        s13_recipe("sharpen-stored-masking-v3", sharpen_values={"masking": 45},
                   note="Amount 0 with a stored Masking: present in the recipe, no graph node"),
        s13_recipe("noise-color-v3", noise_values={"color": 60}),
        s13_recipe("noise-color-zero-v3", noise_values={"color": 0}),
        s13_recipe("noise-luminance-v3", noise_values={"luminance": 40, "luminanceContrast": 20},
                   note="Luminance is applied by provider decoder 8 only (a per-photo rule, not a recipe rule)"),
        s13_recipe("noise-all-available-v3", noise_values={"luminance": 100, "luminanceContrast": 100, "color": 100}),
        s13_recipe("noise-luminance-detail-reserved-v3", noise_values={"luminanceDetail": 60}, codec="refused",
                   note="Luminance Detail has no method in this build: schema-valid, refused by the codec"),
        s13_recipe("noise-color-detail-reserved-v3", noise_values={"color": 60, "colorDetail": 0}, codec="refused"),
        s13_recipe("noise-color-smoothness-reserved-v3", noise_values={"colorSmoothness": 100}, codec="refused"),
        s13_recipe("detail-with-everything-v3", sharpen_values={"amount": 60, "radiusTenths": 12, "detail": 36, "masking": 30},
                   noise_values={"color": 60}, white_balance=("custom", 5300, 16), hundredths=37, contrast=12, whites=9, blacks=-5,
                   note="canonical order: whiteBalance (1st kind), noiseReduction (2nd), exposure (6th), basicTone (9th), sharpen (14th)"),
        s13_recipe("exposure-tone-v3", hundredths=-150, contrast=12, whites=9, blacks=-5,
                   note="the same edit without S13 operations: byte-identical to the G3 golden"),
    ]
    seeds = {}

    def seed(name, operations, parser, codec, graph=3):
        seeds[f"s13-{1 + len(seeds):02d}-{name}.json"] = {"bytes": g3_bytes(operations, graph), "parser": parser, "codec": codec}

    exposure = G3_EXPOSURE
    seed("sharpen", [sharpen(amount=40)], "ok", "ok")
    seed("sharpen-typical", [sharpen(amount=60, radiusTenths=12, detail=36, masking=30)], "ok", "ok")
    seed("sharpen-ends", [sharpen(amount=150, radiusTenths=30, detail=100, masking=100)], "ok", "ok")
    seed("sharpen-stored-inert", [sharpen(radiusTenths=5, detail=0)], "ok", "ok")
    seed("noise-color", [noise(color=60)], "ok", "ok")
    seed("noise-luminance", [noise(luminance=40, luminanceContrast=20)], "ok", "ok")
    seed("noise-reserved-field", [noise(luminanceDetail=60)], "ok", "unsupported")
    seed("everything", [wb(), noise(color=60), exposure, g3_tone(contrast=12, whites=9, blacks=-5),
                        sharpen(amount=60, radiusTenths=12, detail=36, masking=30)], "ok", "ok")
    seed("sharpen-defaults-invalid", [sharpen()], "malformed", "integrity")
    seed("noise-defaults-invalid", [noise()], "malformed", "integrity")
    seed("sharpen-amount-range-invalid", [sharpen(amount=151)], "malformed", "integrity")
    seed("sharpen-radius-low-invalid", [sharpen(amount=40, radiusTenths=4)], "malformed", "integrity")
    seed("sharpen-radius-high-invalid", [sharpen(amount=40, radiusTenths=31)], "malformed", "integrity")
    seed("sharpen-masking-range-invalid", [sharpen(amount=40, masking=101)], "malformed", "integrity")
    seed("sharpen-negative-invalid", [sharpen(amount=-1)], "malformed", "integrity")
    seed("sharpen-fraction-invalid", [sharpen(amount=40.5)], "malformed", "integrity")
    seed("sharpen-string-invalid", [sharpen(amount="40")], "malformed", "integrity")
    seed("sharpen-missing-key-invalid", [{"id": "sharpen", "params": {"amount": 40, "detail": 25, "masking": 0}, "version": 1}],
         "malformed", "integrity")
    seed("sharpen-extra-key-invalid", [{"id": "sharpen", "params": {**SHARPEN_DEFAULTS, "amount": 40, "radius": 1}, "version": 1}],
         "malformed", "integrity")
    seed("sharpen-twice-invalid", [sharpen(amount=40), sharpen(amount=60)], "malformed", "integrity")
    seed("sharpen-before-tone-invalid", [sharpen(amount=40), g3_tone(contrast=12)], "malformed", "integrity")
    seed("sharpen-graph2-invalid", [sharpen(amount=40)], "malformed", "integrity", graph=2)
    seed("sharpen-later-version", [{"id": "sharpen", "params": {**SHARPEN_DEFAULTS, "amount": 40}, "version": 2}],
         "unsupported", "unsupported")
    seed("sharpen-params-not-object-invalid", [{"id": "sharpen", "params": [40, 10, 25, 0], "version": 1}], "malformed", "integrity")
    seed("noise-range-invalid", [noise(color=101)], "malformed", "integrity")
    seed("noise-negative-invalid", [noise(luminance=-1)], "malformed", "integrity")
    seed("noise-fraction-invalid", [noise(color=60.5)], "malformed", "integrity")
    seed("noise-missing-key-invalid", [{"id": "noiseReduction", "params": {key: value for key, value in NOISE_DEFAULTS.items()
                                                                           if key != "colorSmoothness"} | {"color": 60},
                                        "version": 1}], "malformed", "integrity")
    seed("noise-extra-key-invalid", [{"id": "noiseReduction", "params": {**NOISE_DEFAULTS, "color": 60, "amount": 60}, "version": 1}],
         "malformed", "integrity")
    seed("noise-twice-invalid", [noise(color=60), noise(color=70)], "malformed", "integrity")
    seed("noise-after-exposure-invalid", [exposure, noise(color=60)], "malformed", "integrity")
    seed("noise-before-wb-invalid", [noise(color=60), wb()], "malformed", "integrity")
    seed("noise-graph2-invalid", [noise(color=60)], "malformed", "integrity", graph=2)
    seed("noise-later-version", [{"id": "noiseReduction", "params": {**NOISE_DEFAULTS, "color": 60}, "version": 2}],
         "unsupported", "unsupported")
    # S17b made lensProfile available: the reserved kind after noiseReduction is cameraLook (S18).
    seed("noise-then-reserved", [noise(color=60), g3_operation("dehaze", version=RESERVED_VERSION)], "unsupported", "unsupported")
    # S17d made defringe available: no kind after sharpen is reserved any more, so the reserved kind (dehaze) comes first.
    seed("reserved-then-sharpen", [g3_operation("dehaze", version=RESERVED_VERSION), sharpen(amount=40)], "unsupported", "unsupported")
    seed("noise-smoothness-reserved-field", [noise(color=60, colorSmoothness=0)], "ok", "unsupported")
    return {"asset": ASSET, "fixtures": fixtures, "sharpenDefaults": SHARPEN_DEFAULTS, "noiseReductionDefaults": NOISE_DEFAULTS,
            "noiseReservedFields": list(NOISE_RESERVED_FIELDS)}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S14: detailBand v1 (S10-S15 operator sheets 0.10): {clarity, texture}, integers -100…100, both 0 is
# the absence of the operation. Lightroom's numbers. The S14 Dehaze fixtures use dehaze version 2 (ADR-130 ships 1): a stored
# recipe that carries it is "unsupported" for the parser and the codec, whatever its parameters.
DETAIL_BAND_DEFAULTS = {"clarity": 0, "texture": 0}
# ADR-095.3: detailBand version 2 (OP-DETAIL-BAND-2) has the same parameters; the recorded version renders.
# ADR-134: new edits write version 1; version 2 (an internal operator) stays readable and re-encodes as version 2 -- but only
# while the app's DetailBandV2Switch is on (PhotoParsers/Recipes/DetailBandV2Switch.swift). It is off since the merge into
# main (2026-11-15): a recorded version 2 is then "unsupported", exactly as before the merge. Mirror of the Swift switch
# (checked by S14RecipeDecoderTests):
DETAIL_BAND_V2_ENABLED = False
V2_OUTCOME = "ok" if DETAIL_BAND_V2_ENABLED else "unsupported"


def detail_band(version=1, **values):
    return {"id": "detailBand", "params": {**DETAIL_BAND_DEFAULTS, **values}, "version": version}


def dehaze(amount=4, version=RESERVED_VERSION, params=None):
    return {"id": "dehaze", "params": {"amount": amount} if params is None else params, "version": version}


def s14_recipe(name, band=None, sharpen_values=None, noise_values=None, white_balance=None, hundredths=0, graph=3, codec="ok",
               parser="ok", with_dehaze=None, note="", band_version=1, **tone):
    values = {key: tone.get(key, 0) for key in FIELDS}
    operations = []
    if white_balance is not None:
        operations.append(wb(*white_balance))
    if noise_values is not None:
        operations.append(noise(**noise_values))
    if hundredths:
        operations.append({"id": "exposure", "params": {"ev": hundredths / 100}, "version": 1})
    if with_dehaze is not None:
        operations.append(dehaze(with_dehaze))
    if band is not None:
        operations.append(detail_band(band_version, **band))
    if any(values.values()):
        operations.append({"id": "basicTone", "params": values, "version": 1})
    if sharpen_values is not None:
        operations.append(sharpen(**sharpen_values))
    text = g3_bytes(operations, graph)
    for whole in range(-5, 6):
        text = text.replace('"ev":%d.0}' % whole, '"ev":%d}' % whole)
    stored = None if band is None else {**DETAIL_BAND_DEFAULTS, **band}
    return {"name": name, "bytes": text, "graphVersion": graph, "exposureHundredths": hundredths, "tone": values, "pinned": True,
            "whiteBalance": None if white_balance is None else dict(zip(("mode", "temperature", "tint"), white_balance)),
            "sharpen": None if sharpen_values is None else {**SHARPEN_DEFAULTS, **sharpen_values},
            "noiseReduction": None if noise_values is None else {**NOISE_DEFAULTS, **noise_values},
            "detailBand": stored, "detailBandVersion": None if band is None else band_version,
            # Both fields are render-effective: a node exactly when the operation is stored.
            "detailBandNode": stored is not None, "dehaze": with_dehaze, "parser": parser, "codec": codec, "note": note}


def s14_fixtures():
    fixtures = [
        s14_recipe("defaults-v3", note="Clarity and Texture at 0: no operation (the bytes of a recipe without it)"),
        s14_recipe("texture-50-v3", band={"texture": 50}),
        s14_recipe("clarity-minus-20-v3", band={"clarity": -20}),
        s14_recipe("typical-v3", band={"clarity": -12, "texture": 11},
                   note="synthetic values in the range of the user's catalog (Texture -10…+11, Clarity -17…+8)"),
        s14_recipe("high-ends-v3", band={"clarity": 100, "texture": 100}),
        s14_recipe("low-ends-v3", band={"clarity": -100, "texture": -100}),
        s14_recipe("band-with-everything-v3", band={"clarity": -12, "texture": 11},
                   sharpen_values={"amount": 60, "radiusTenths": 12, "detail": 36, "masking": 30}, noise_values={"color": 60},
                   white_balance=("custom", 5300, 16), hundredths=37, contrast=12, whites=9, blacks=-5,
                   note="canonical order: whiteBalance, noiseReduction, exposure, detailBand (8th kind), basicTone, sharpen"),
        s14_recipe("band-exposure-v3", band={"texture": 30}, hundredths=-150,
                   note="exposure before detailBand: Clarity's base is exposure-equivariant"),
        s14_recipe("band-v2-texture-50-v3", band={"texture": 50}, band_version=2, parser=V2_OUTCOME, codec=V2_OUTCOME,
                   note="detailBand version 2 (ADR-095.3: OP-DETAIL-BAND-2; an internal operator since ADR-134; "
                        "unsupported while DetailBandV2Switch is off)"),
        s14_recipe("band-v2-everything-v3", band={"clarity": -12, "texture": 11}, band_version=2, parser=V2_OUTCOME, codec=V2_OUTCOME,
                   sharpen_values={"amount": 60, "radiusTenths": 12, "detail": 36, "masking": 30}, noise_values={"color": 60},
                   white_balance=("custom", 5300, 16), hundredths=37, contrast=12, whites=9, blacks=-5,
                   note="version 2 in the canonical order"),
        s14_recipe("dehaze-reserved-v3", with_dehaze=16, parser="unsupported", codec="unsupported",
                   note="a Dehaze version this build does not render (2; ADR-130 ships version 1): refused, never rendered as amount 0"),
        s14_recipe("dehaze-with-band-v3", with_dehaze=4, band={"clarity": 8, "texture": 11}, parser="unsupported",
                   codec="unsupported", note="a later Dehaze version with Clarity/Texture: refused whole, never partly rendered"),
    ]
    seeds = {}

    def seed(name, operations, parser, codec, graph=3):
        seeds[f"s14-{1 + len(seeds):02d}-{name}.json"] = {"bytes": g3_bytes(operations, graph), "parser": parser, "codec": codec}

    exposure = G3_EXPOSURE
    seed("band-texture", [detail_band(texture=50)], "ok", "ok")
    seed("band-clarity", [detail_band(clarity=-20)], "ok", "ok")
    seed("band-ends", [detail_band(clarity=100, texture=-100)], "ok", "ok")
    seed("band-everything", [wb(), noise(color=60), exposure, detail_band(clarity=-12, texture=11), g3_tone(contrast=12, whites=9, blacks=-5),
                             sharpen(amount=60, radiusTenths=12, detail=36, masking=30)], "ok", "ok")
    seed("band-zero-invalid", [detail_band()], "malformed", "integrity")
    seed("band-range-high-invalid", [detail_band(texture=101)], "malformed", "integrity")
    seed("band-range-low-invalid", [detail_band(clarity=-101)], "malformed", "integrity")
    seed("band-fraction-invalid", [detail_band(texture=12.5)], "malformed", "integrity")
    seed("band-string-invalid", [detail_band(clarity="-12")], "malformed", "integrity")
    seed("band-missing-key-invalid", [{"id": "detailBand", "params": {"texture": 11}, "version": 1}], "malformed", "integrity")
    seed("band-extra-key-invalid", [{"id": "detailBand", "params": {"clarity": -12, "dehaze": 4, "texture": 11}, "version": 1}],
         "malformed", "integrity")
    seed("band-twice-invalid", [detail_band(texture=11), detail_band(texture=12)], "malformed", "integrity")
    seed("band-after-tone-invalid", [g3_tone(contrast=12), detail_band(texture=11)], "malformed", "integrity")
    seed("band-before-exposure-invalid", [detail_band(texture=11), exposure], "malformed", "integrity")
    seed("band-graph2-invalid", [detail_band(texture=11)], "malformed", "integrity", graph=2)
    # ADR-095.3: version 2 renders only while DetailBandV2Switch is on, so the "later version" seed carries version 3 and a
    # version-2 seed (added last, so the numbering above is unchanged) follows the switch.
    seed("band-later-version", [{"id": "detailBand", "params": {"clarity": 0, "texture": 11}, "version": 3}], "unsupported", "unsupported")
    seed("band-params-not-object-invalid", [{"id": "detailBand", "params": [-12, 11], "version": 1}], "malformed", "integrity")
    seed("dehaze-alone", [dehaze(16)], "unsupported", "unsupported")
    seed("dehaze-then-band", [exposure, dehaze(4), detail_band(clarity=8, texture=11)], "unsupported", "unsupported")
    seed("band-then-dehaze-order-invalid", [detail_band(texture=11), dehaze(4)], "malformed", "integrity")
    seed("dehaze-params-unread", [dehaze(params=5)], "unsupported", "unsupported")
    seed("dehaze-twice-invalid", [dehaze(4), dehaze(6)], "malformed", "integrity")
    seed("dehaze-graph2-invalid", [dehaze(4)], "malformed", "integrity", graph=2)
    # S17d made defringe available: no kind after detailBand is reserved any more, so the reserved kind comes first
    # (batch B1-J: dehaze, since S18a made the camera look available).
    seed("reserved-then-band", [g3_operation("dehaze", version=RESERVED_VERSION), detail_band(texture=11)], "unsupported", "unsupported")
    seed("band-v2-switch", [detail_band(2, clarity=-12, texture=11)], V2_OUTCOME, V2_OUTCOME)
    return {"asset": ASSET, "fixtures": fixtures, "detailBandDefaults": DETAIL_BAND_DEFAULTS}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S10: `presence` v1 and `colorMixer` v1 (S10-S15 operator sheets 0.10, 1.1-1.4). Written here by
# hand from the sheets, independently of the Swift encoder. Bands: red, orange, yellow, green,
# aqua, blue, purple, magenta.
def s10_presence(saturation=0, vibrance=0):
    return {"id": "presence", "params": {"saturation": saturation, "vibrance": vibrance}, "version": 1}


def s10_bands(**values):
    names = ("red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta")
    assert set(values) <= set(names)
    return [values.get(name, 0) for name in names]


def s10_mixer(mode="color", hue=None, saturation=None, luminance=None, gray=None):
    return {"id": "colorMixer", "params": {"gray": gray or ZERO8, "hue": hue or ZERO8, "luminance": luminance or ZERO8, "mode": mode,
                                           "saturation": saturation or ZERO8}, "version": 1}


def s10_fixtures():
    def recipe(name, operations, note="", graph=3, **expect):
        presence = next((o["params"] for o in operations if o["id"] == "presence"), {"saturation": 0, "vibrance": 0})
        mixer = next((o["params"] for o in operations if o["id"] == "colorMixer"),
                     {"gray": ZERO8, "hue": ZERO8, "luminance": ZERO8, "mode": "color", "saturation": ZERO8})
        hundredths = next((round(o["params"]["ev"] * 100) for o in operations if o["id"] == "exposure"), 0)
        tone = next((o["params"] for o in operations if o["id"] == "basicTone"), dict.fromkeys(FIELDS, 0))
        text = g3_bytes(operations, graph)
        for whole in range(-5, 6):
            text = text.replace('"ev":%d.0}' % whole, '"ev":%d}' % whole)
        render_node = mixer["mode"] == "grayscale" or any(mixer["hue"]) or any(mixer["saturation"]) or any(mixer["luminance"])
        return {"name": name, "bytes": text, "graphVersion": graph, "exposureHundredths": hundredths,
                "tone": {key: tone[key] for key in FIELDS}, "presence": presence, "mixer": mixer,
                "presenceNode": bool(presence["saturation"] or presence["vibrance"]), "mixerNode": render_node,
                "kinds": [o["id"] for o in operations], "note": note}

    recipes = [
        recipe("presence-vibrance", [s10_presence(vibrance=11)], "one field; the other is written as 0"),
        recipe("presence-both", [s10_presence(saturation=-3, vibrance=11)], "the sheet's example values (0.10)"),
        recipe("presence-extremes", [s10_presence(saturation=-100, vibrance=100)]),
        recipe("mixer-hsl", [s10_mixer(hue=s10_bands(orange=5), saturation=s10_bands(orange=-20, blue=15), luminance=s10_bands(blue=-50))]),
        recipe("mixer-hue-extremes", [s10_mixer(hue=[100, -100, 100, -100, 100, -100, 100, -100])]),
        recipe("mixer-grayscale-zero-mix", [s10_mixer(mode="grayscale")],
               "Black & White with the mix at zero: the operation is present and renders (never identity)"),
        recipe("mixer-grayscale-mix", [s10_mixer(mode="grayscale", gray=s10_bands(orange=40, blue=-30))]),
        recipe("mixer-color-with-stored-gray", [s10_mixer(gray=s10_bands(orange=40))],
               "recipe identity is not render identity (0.6): the B&W mix is stored in Color, and there is no graph node"),
        recipe("mixer-grayscale-with-stored-hsl", [s10_mixer(mode="grayscale", hue=s10_bands(red=10), saturation=s10_bands(aqua=-5),
                                                             gray=s10_bands(orange=40))],
               "the HSL values are stored in Black & White and are inert there"),
        recipe("presence-mixer", [s10_presence(saturation=-3, vibrance=11), s10_mixer(saturation=s10_bands(orange=-20))],
               "canonical order: presence (10th kind), then colorMixer (12th kind)"),
        recipe("all-four", [{"id": "exposure", "params": {"ev": 0.37}, "version": 1}, g3_tone(contrast=12, whites=9, blacks=-5),
                            s10_presence(saturation=-3, vibrance=11), s10_mixer(hue=s10_bands(orange=5), luminance=s10_bands(blue=-50))],
               "every operation this build renders, in the canonical order"),
        recipe("p-like-synthetic", [g3_tone(contrast=8, whites=-6, blacks=4), s10_presence(saturation=-5, vibrance=18),
                                    s10_mixer(hue=s10_bands(red=4, orange=-6, yellow=-12, green=20, aqua=-8),
                                              saturation=s10_bands(red=-4, orange=-9, yellow=-30, green=-45, aqua=-20, blue=-12),
                                              luminance=s10_bands(orange=6, yellow=10, green=-8, blue=-14, purple=5, magenta=3))],
               "synthetic values in the field set of a typical preset (17 HSL fields); never a user's preset"),
    ]
    seeds = {}

    def seed(name, operations, parser, codec, graph=3, raw=None):
        seeds[f"s10-{1 + len(seeds):02d}-{name}.json"] = {"bytes": raw if raw is not None else g3_bytes(operations, graph), "parser": parser,
                                                         "codec": codec}

    def raw_operation(kind, params, version=1):
        return {"id": kind, "params": params, "version": version}

    mixer_params = s10_mixer(saturation=s10_bands(orange=-20))["params"]
    seed("presence", [s10_presence(saturation=-3, vibrance=11)], "ok", "ok")
    seed("presence-ends", [s10_presence(saturation=100, vibrance=-100)], "ok", "ok")
    seed("mixer-color", [s10_mixer(hue=s10_bands(red=100, magenta=-100), saturation=s10_bands(orange=-20))], "ok", "ok")
    seed("mixer-grayscale", [s10_mixer(mode="grayscale", gray=s10_bands(orange=40))], "ok", "ok")
    seed("mixer-grayscale-zero", [s10_mixer(mode="grayscale")], "ok", "ok")
    seed("mixer-color-stored-gray", [s10_mixer(gray=s10_bands(blue=-30))], "ok", "ok")
    seed("tone-presence-mixer", [G3_EXPOSURE, g3_tone(contrast=12), s10_presence(vibrance=11), s10_mixer(luminance=s10_bands(blue=-50))], "ok", "ok")
    seed("presence-allzero-invalid", [s10_presence()], "malformed", "integrity")
    seed("presence-range-invalid", [s10_presence(saturation=101)], "malformed", "integrity")
    seed("presence-fraction-invalid", [raw_operation("presence", {"saturation": 1.5, "vibrance": 0})], "malformed", "integrity")
    seed("presence-missing-key-invalid", [raw_operation("presence", {"vibrance": 11})], "malformed", "integrity")
    seed("presence-extra-key-invalid", [raw_operation("presence", {"saturation": 0, "vibrance": 11, "clarity": 3})], "malformed", "integrity")
    seed("presence-twice-invalid", [s10_presence(vibrance=1), s10_presence(vibrance=2)], "malformed", "integrity")
    seed("presence-graph2-invalid", [s10_presence(vibrance=11)], "malformed", "integrity", graph=2)
    # ADR-144: presence version 2 (vibrance v2) is declared, so the later version is 3 (the file keeps its name).
    seed("presence-later-version", [raw_operation("presence", {"saturation": 0, "vibrance": 11}, version=3)], "unsupported", "unsupported")
    seed("mixer-color-allzero-invalid", [s10_mixer()], "malformed", "integrity")
    seed("mixer-seven-bands-invalid", [raw_operation("colorMixer", dict(mixer_params, hue=[0] * 7))], "malformed", "integrity")
    seed("mixer-nine-bands-invalid", [raw_operation("colorMixer", dict(mixer_params, gray=[0] * 9))], "malformed", "integrity")
    seed("mixer-range-invalid", [raw_operation("colorMixer", dict(mixer_params, luminance=[0, 0, 0, 0, 0, 0, 0, -101]))], "malformed", "integrity")
    seed("mixer-fraction-invalid", [raw_operation("colorMixer", dict(mixer_params, hue=[0.5, 0, 0, 0, 0, 0, 0, 0]))], "malformed", "integrity")
    seed("mixer-mode-invalid", [raw_operation("colorMixer", dict(mixer_params, mode="sepia"))], "malformed", "integrity")
    seed("mixer-mode-type-invalid", [raw_operation("colorMixer", dict(mixer_params, mode=1))], "malformed", "integrity")
    seed("mixer-missing-key-invalid", [raw_operation("colorMixer", {k: v for k, v in mixer_params.items() if k != "gray"})], "malformed", "integrity")
    seed("mixer-extra-key-invalid", [raw_operation("colorMixer", dict(mixer_params, pointColor=[]))], "malformed", "integrity")
    seed("mixer-nested-list-invalid", [raw_operation("colorMixer", dict(mixer_params, hue=[[0], 0, 0, 0, 0, 0, 0, 0]))], "malformed", "integrity")
    seed("mixer-before-presence-invalid", [s10_mixer(mode="grayscale"), s10_presence(vibrance=11)], "malformed", "integrity")
    seed("mixer-graph1-invalid", [s10_mixer(mode="grayscale")], "malformed", "integrity", graph=1)
    seed("mixer-later-version", [raw_operation("colorMixer", mixer_params, version=2)], "unsupported", "unsupported")
    # A declared kind this build cannot render next to S10's operations: unsupported, never skipped.
    # (Until S11 this seed carried the tone curve, which now decodes; the camera look is S18's.)
    # S18a made cameraLook available: the reserved kind before presence used here is dehaze (the seed keeps its name).
    seed("presence-with-reserved-look", [g3_operation("dehaze", version=RESERVED_VERSION), s10_presence(vibrance=11), s10_mixer(mode="grayscale")],
         "unsupported", "unsupported")
    return {"asset": ASSET, "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S11: `toneCurve` v1 (S10-S15 operator sheets 0.10, 2.1, 2.2). Written here by hand from the
# sheets, independently of the Swift encoder. Every curve is synthetic (the sheet's fixtures K2-K5
# and made-up knots in the same shapes as a typical preset); never a user's curve.
S11_SPLITS = [25, 50, 75]
S11_K2 = [[0, 0], [64, 40], [192, 215], [255, 255]]
S11_K3 = [[0, 255], [255, 0]]
S11_K4 = [[0, 0], [128, 255], [255, 0]]
S11_K5 = [[0, 10], [40, 36], [128, 130], [200, 212], [255, 245]]
S11_X1 = [[0, 0], [127, 0], [128, 255], [255, 255]]
S11_RED_S = [[0, 0], [70, 58], [190, 204], [255, 255]]
S11_GREEN = [[0, 4], [128, 124], [255, 250]]
S11_BLUE = [[0, 12], [96, 100], [200, 196], [255, 240]]
S11_64 = [[0, 0]] + [[4 * i, min(255, 4 * i + (3 if i % 2 else 0))] for i in range(1, 63)] + [[255, 255]]


def s11_curve(master=None, red=None, green=None, blue=None, shadows=0, darks=0, lights=0, highlights=0, splits=None):
    return {"id": "toneCurve", "params": {
        "blue": blue or IDENTITY_KNOTS, "green": green or IDENTITY_KNOTS, "master": master or IDENTITY_KNOTS,
        "parametric": {"darks": darks, "highlights": highlights, "lights": lights, "shadows": shadows, "splits": splits or S11_SPLITS},
        "red": red or IDENTITY_KNOTS}, "version": 1}


def s11_fixtures():
    assert len(S11_64) == 64 and all(b[0] > a[0] for a, b in zip(S11_64, S11_64[1:]))

    def recipe(name, operations, note="", graph=3):
        curve = next((o["params"] for o in operations if o["id"] == "toneCurve"), s11_curve()["params"])
        presence = next((o["params"] for o in operations if o["id"] == "presence"), {"saturation": 0, "vibrance": 0})
        mixer = next((o["params"] for o in operations if o["id"] == "colorMixer"),
                     {"gray": ZERO8, "hue": ZERO8, "luminance": ZERO8, "mode": "color", "saturation": ZERO8})
        hundredths = next((round(o["params"]["ev"] * 100) for o in operations if o["id"] == "exposure"), 0)
        tone = next((o["params"] for o in operations if o["id"] == "basicTone"), dict.fromkeys(FIELDS, 0))
        text = g3_bytes(operations, graph)
        for whole in range(-5, 6):
            text = text.replace('"ev":%d.0}' % whole, '"ev":%d}' % whole)
        parametric = curve["parametric"]
        regions = [parametric["shadows"], parametric["darks"], parametric["lights"], parametric["highlights"]]
        node = any(curve[kind] != IDENTITY_KNOTS for kind in ("master", "red", "green", "blue")) or any(regions)
        return {"name": name, "bytes": text, "graphVersion": graph, "exposureHundredths": hundredths,
                "tone": {key: tone[key] for key in FIELDS}, "presence": presence, "mixer": mixer,
                "curve": {"master": curve["master"], "red": curve["red"], "green": curve["green"], "blue": curve["blue"],
                          "parametric": regions, "splits": parametric["splits"]},
                "curveNode": node, "kinds": [o["id"] for o in operations], "note": note}

    recipes = [
        recipe("curve-master-film", [s11_curve(master=S11_K5)], "the sheet's K5 (0.10): raised blacks, lowered whites"),
        recipe("curve-master-s", [s11_curve(master=S11_K2)], "the sheet's K2"),
        recipe("curve-inverted", [s11_curve(master=S11_K3)], "the sheet's K3: any y is allowed at the ends"),
        recipe("curve-peak", [s11_curve(master=S11_K4)], "the sheet's K4: a non-monotone curve is a valid curve"),
        recipe("curve-one-unit-step", [s11_curve(master=S11_X1)], "knots one unit apart (the table's worst case)"),
        recipe("curve-red", [s11_curve(red=S11_RED_S)], "one channel curve; the other three lists are written as the identity"),
        recipe("curve-channels", [s11_curve(master=S11_K5, red=S11_RED_S, green=S11_GREEN, blue=S11_BLUE)]),
        recipe("curve-parametric", [s11_curve(shadows=30, highlights=-50)], "region values with the default splits"),
        recipe("curve-parametric-extremes", [s11_curve(shadows=-100, darks=100, lights=-100, highlights=100, splits=[1, 2, 3])]),
        recipe("curve-splits-only", [s11_curve(splits=[20, 45, 80])],
               "recipe identity is not render identity (0.6): moved splits are stored with every region value 0, and there is no graph node"),
        recipe("curve-sixty-four-knots", [s11_curve(master=S11_64)], "the longest list a curve may have"),
        recipe("presence-curve-mixer", [s10_presence(saturation=-3, vibrance=11), s11_curve(master=S11_K5),
                                        s10_mixer(saturation=s10_bands(orange=-20))],
               "canonical order: presence (10th kind), toneCurve (11th), colorMixer (12th)"),
        recipe("all-five", [{"id": "exposure", "params": {"ev": 0.37}, "version": 1}, g3_tone(contrast=12, whites=9, blacks=-5),
                            s10_presence(saturation=-3, vibrance=11), s11_curve(master=S11_K2, blue=S11_BLUE, darks=-20),
                            s10_mixer(hue=s10_bands(orange=5), luminance=s10_bands(blue=-50))],
               "every operation this build renders, in the canonical order"),
        recipe("p-like-synthetic", [g3_tone(contrast=8, whites=-6, blacks=4), s10_presence(saturation=-5, vibrance=18),
                                    s11_curve(master=[[0, 14], [34, 38], [70, 72], [128, 132], [190, 198], [255, 242]],
                                              red=[[0, 0], [60, 56], [200, 205], [255, 255]],
                                              green=[[0, 0], [128, 126], [255, 252]],
                                              blue=[[0, 8], [80, 84], [180, 176], [255, 246]]),
                                    s10_mixer(saturation=s10_bands(orange=-9, green=-45))],
               "synthetic knots in the shape of a typical preset (a 6-knot master and 3-4-knot channel curves); never a user's preset"),
    ]
    seeds = {}

    def seed(name, operations, parser, codec, graph=3):
        seeds[f"s11-{1 + len(seeds):02d}-{name}.json"] = {"bytes": g3_bytes(operations, graph), "parser": parser, "codec": codec}

    def raw(params, version=1):
        return {"id": "toneCurve", "params": params, "version": version}

    base = s11_curve(master=S11_K5)["params"]
    parametric = dict(base["parametric"], shadows=30)

    def invalid(name, **changes):
        seed(name, [raw(dict(base, **changes))], "malformed", "integrity")

    def invalid_parametric(name, **changes):
        seed(name, [raw(dict(base, parametric=dict(parametric, **changes)))], "malformed", "integrity")

    seed("curve-master", [s11_curve(master=S11_K5)], "ok", "ok")
    seed("curve-channels", [s11_curve(red=S11_RED_S, green=S11_GREEN, blue=S11_BLUE)], "ok", "ok")
    seed("curve-inverted-peak", [s11_curve(master=S11_K3, red=S11_K4)], "ok", "ok")
    seed("curve-parametric", [s11_curve(shadows=-100, darks=100, lights=-100, highlights=100)], "ok", "ok")
    seed("curve-splits-only", [s11_curve(splits=[1, 2, 99])], "ok", "ok")
    seed("curve-sixty-four-knots", [s11_curve(master=S11_64)], "ok", "ok")
    seed("presence-curve-mixer", [s10_presence(vibrance=11), s11_curve(master=S11_K2, lights=10), s10_mixer(mode="grayscale")], "ok", "ok")
    seed("curve-alldefault-invalid", [s11_curve()], "malformed", "integrity")
    invalid("curve-one-knot-invalid", master=[[0, 0]])
    invalid("curve-empty-invalid", red=[])
    invalid("curve-sixty-five-knots-invalid", master=[[0, 0]] + [[i, i] for i in range(1, 64)] + [[255, 255]])
    invalid("curve-start-invalid", master=[[1, 0], [255, 255]])
    invalid("curve-end-invalid", master=[[0, 0], [254, 255]])
    invalid("curve-duplicate-x-invalid", master=[[0, 0], [128, 100], [128, 140], [255, 255]])
    invalid("curve-decreasing-x-invalid", green=[[0, 0], [160, 100], [128, 140], [255, 255]])
    invalid("curve-y-range-invalid", blue=[[0, 0], [128, 256], [255, 255]])
    invalid("curve-negative-invalid", master=[[0, -1], [255, 255]])
    invalid("curve-fraction-invalid", master=[[0, 0], [127.5, 128], [255, 255]])
    invalid("curve-knot-three-numbers-invalid", master=[[0, 0, 0], [255, 255]])
    invalid("curve-knot-one-number-invalid", master=[[0], [255, 255]])
    invalid("curve-knot-not-a-list-invalid", master=[0, 255])
    invalid("curve-list-type-invalid", red="linear")
    seed("curve-missing-key-invalid", [raw({k: v for k, v in base.items() if k != "red"})], "malformed", "integrity")
    seed("curve-extra-key-invalid", [raw(dict(base, luminance=IDENTITY_KNOTS))], "malformed", "integrity")
    seed("curve-params-type-invalid", [raw([])], "malformed", "integrity")
    seed("parametric-missing-key-invalid", [raw(dict(base, parametric={k: v for k, v in parametric.items() if k != "splits"}))],
         "malformed", "integrity")
    invalid_parametric("parametric-extra-key-invalid", midtones=0)
    invalid_parametric("parametric-range-invalid", highlights=101)
    invalid_parametric("parametric-fraction-invalid", darks=0.5)
    invalid_parametric("splits-two-invalid", splits=[25, 75])
    invalid_parametric("splits-four-invalid", splits=[20, 40, 60, 80])
    invalid_parametric("splits-equal-invalid", splits=[25, 50, 50])
    invalid_parametric("splits-decreasing-invalid", splits=[75, 50, 25])
    invalid_parametric("splits-zero-invalid", splits=[0, 50, 75])
    invalid_parametric("splits-hundred-invalid", splits=[25, 50, 100])
    seed("curve-twice-invalid", [s11_curve(master=S11_K2), s11_curve(master=S11_K5)], "malformed", "integrity")
    seed("curve-after-mixer-invalid", [s10_mixer(mode="grayscale"), s11_curve(master=S11_K5)], "malformed", "integrity")
    seed("curve-before-presence-invalid", [s11_curve(master=S11_K5), s10_presence(vibrance=11)], "malformed", "integrity")
    seed("curve-graph2-invalid", [s11_curve(master=S11_K5)], "malformed", "integrity", graph=2)
    # ADR-140: toneCurve version 2 (V5-PC) is a declared version now (adr140-seed-expect.json); the later version is 3.
    seed("curve-later-version", [raw(base, version=3)], "unsupported", "unsupported")
    # S17d made defringe available: the reserved kind is dehaze, before the curve.
    seed("curve-with-reserved-dehaze", [g3_operation("dehaze", version=RESERVED_VERSION), s11_curve(master=S11_K5), s10_mixer(mode="grayscale")],
         "unsupported", "unsupported")
    return {"asset": ASSET, "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S12: `colorGrade` v1 (S10-S15 operator sheets 0.10 and 3; ADR-053 item 2). Written here by hand
# from the sheets, independently of the Swift encoder. Each range is {hue 0...359, sat 0...100,
# lum -100...100}; balance -100...100; blending 0...100, default 50 (every other default is 0).
def s12_range(hue=0, sat=0, lum=0):
    return {"hue": hue, "lum": lum, "sat": sat}


def s12_grade(shadows=None, midtones=None, highlights=None, glob=None, balance=0, blending=50):
    return {"id": "colorGrade", "params": {"balance": balance, "blending": blending, "global": glob or s12_range(),
                                           "highlights": highlights or s12_range(), "midtones": midtones or s12_range(),
                                           "shadows": shadows or s12_range()}, "version": 1}


S12_DEFAULT = s12_grade()["params"]


def s12_fixtures():
    def recipe(name, operations, note="", graph=3):
        presence = next((o["params"] for o in operations if o["id"] == "presence"), {"saturation": 0, "vibrance": 0})
        mixer = next((o["params"] for o in operations if o["id"] == "colorMixer"),
                     {"gray": ZERO8, "hue": ZERO8, "luminance": ZERO8, "mode": "color", "saturation": ZERO8})
        grade = next((o["params"] for o in operations if o["id"] == "colorGrade"), S12_DEFAULT)
        hundredths = next((round(o["params"]["ev"] * 100) for o in operations if o["id"] == "exposure"), 0)
        tone = next((o["params"] for o in operations if o["id"] == "basicTone"), dict.fromkeys(FIELDS, 0))
        text = g3_bytes(operations, graph)
        for whole in range(-5, 6):
            text = text.replace('"ev":%d.0}' % whole, '"ev":%d}' % whole)
        ranges = ("shadows", "midtones", "highlights", "global")
        node = any(grade[r]["sat"] or grade[r]["lum"] for r in ranges)
        return {"name": name, "bytes": text, "graphVersion": graph, "exposureHundredths": hundredths,
                "tone": {key: tone[key] for key in FIELDS}, "presence": presence, "mixer": mixer, "grade": grade,
                "gradeNode": node, "kinds": [o["id"] for o in operations], "note": note}

    recipes = [
        recipe("grade-sheet-fixture", [s12_grade(shadows=s12_range(220, 20), highlights=s12_range(40, 25), balance=20)],
               "the operator sheet's fixture values (section 3): Blending stays at its default, 50"),
        recipe("grade-sheet-encoding", [s12_grade(shadows=s12_range(215, 5), highlights=s12_range(47, 5), balance=15, blending=100)],
               "the sheet's encoding example (0.10)"),
        recipe("grade-all-ranges", [s12_grade(shadows=s12_range(220, 20, -8), midtones=s12_range(30, 6, 4),
                                               highlights=s12_range(40, 25, 12), glob=s12_range(300, 3, -10), balance=-30, blending=30)]),
        recipe("grade-extremes", [s12_grade(shadows=s12_range(359, 100, -100), midtones=s12_range(0, 100, 100),
                                             highlights=s12_range(359, 100, 100), glob=s12_range(180, 100, -100), balance=-100,
                                             blending=0)]),
        recipe("grade-luminance-only", [s12_grade(glob=s12_range(lum=-10))], "a luminance alone renders (no saturation anywhere)"),
        recipe("grade-hue-stored", [s12_grade(shadows=s12_range(hue=215))],
               "recipe identity is not render identity (0.6): the hue is stored at saturation 0, and there is no graph node"),
        recipe("grade-blending-stored", [s12_grade(blending=100)],
               "an imported photo keeps its own Blending (ADR-053 item 2): stored, no graph node"),
        recipe("grade-balance-stored", [s12_grade(balance=35)], "a Balance alone is stored, no graph node"),
        recipe("mixer-grade", [s10_mixer(saturation=s10_bands(orange=-20)), s12_grade(shadows=s12_range(220, 20))],
               "canonical order: colorMixer (12th kind), then colorGrade (13th kind)"),
        recipe("grayscale-grade", [s10_mixer(mode="grayscale", gray=s10_bands(orange=40)),
                                   s12_grade(shadows=s12_range(215, 5), highlights=s12_range(47, 5), balance=15, blending=100)],
               "grading tones a Black & White photo (it runs after the mixer)"),
        recipe("all-five", [{"id": "exposure", "params": {"ev": 0.37}, "version": 1}, g3_tone(contrast=12, whites=9, blacks=-5),
                            s10_presence(saturation=-3, vibrance=11), s10_mixer(hue=s10_bands(orange=5), luminance=s10_bands(blue=-50)),
                            s12_grade(shadows=s12_range(220, 20), highlights=s12_range(40, 25), balance=20)],
               "every operation this build renders, in the canonical order"),
        recipe("p-like-synthetic", [g3_tone(contrast=8, whites=-6, blacks=4), s10_presence(saturation=-5, vibrance=18),
                                    s12_grade(shadows=s12_range(222, 4), highlights=s12_range(44, 11), balance=25, blending=100)],
               "synthetic values in the field set of a typical split-toning preset (shadow and highlight hue and "
               "saturation, balance; Blending 100 as an imported photo carries it); never a user's preset"),
    ]
    seeds = {}

    def seed(name, operations, parser, codec, graph=3):
        seeds[f"s12-{1 + len(seeds):02d}-{name}.json"] = {"bytes": g3_bytes(operations, graph), "parser": parser, "codec": codec}

    def raw_operation(params, version=1):
        return {"id": "colorGrade", "params": params, "version": version}

    valid = s12_grade(shadows=s12_range(220, 20), highlights=s12_range(40, 25), balance=20)
    params = valid["params"]

    def with_range(name, **changes):
        return dict(params, **{name: dict(params[name], **changes)})

    seed("grade", [valid], "ok", "ok")
    seed("grade-ends", [s12_grade(shadows=s12_range(359, 100, -100), midtones=s12_range(0, 100, 100), highlights=s12_range(359, 0, 100),
                                  glob=s12_range(1, 1, -1), balance=-100, blending=0)], "ok", "ok")
    seed("grade-hue-stored", [s12_grade(shadows=s12_range(hue=215))], "ok", "ok")
    seed("grade-blending-stored", [s12_grade(blending=100)], "ok", "ok")
    seed("mixer-grade", [s10_mixer(mode="grayscale"), valid], "ok", "ok")
    seed("tone-presence-mixer-grade", [G3_EXPOSURE, g3_tone(contrast=12), s10_presence(vibrance=11),
                                       s10_mixer(luminance=s10_bands(blue=-50)), s12_grade(glob=s12_range(lum=-10))], "ok", "ok")
    seed("grade-all-default-invalid", [s12_grade()], "malformed", "integrity")
    seed("grade-hue-360-invalid", [raw_operation(with_range("shadows", hue=360))], "malformed", "integrity")
    seed("grade-hue-negative-invalid", [raw_operation(with_range("global", hue=-1))], "malformed", "integrity")
    seed("grade-sat-range-invalid", [raw_operation(with_range("highlights", sat=101))], "malformed", "integrity")
    seed("grade-sat-negative-invalid", [raw_operation(with_range("midtones", sat=-1))], "malformed", "integrity")
    seed("grade-lum-range-invalid", [raw_operation(with_range("shadows", lum=-101))], "malformed", "integrity")
    seed("grade-balance-range-invalid", [raw_operation(dict(params, balance=101))], "malformed", "integrity")
    seed("grade-blending-range-invalid", [raw_operation(dict(params, blending=101))], "malformed", "integrity")
    seed("grade-blending-negative-invalid", [raw_operation(dict(params, blending=-1))], "malformed", "integrity")
    seed("grade-fraction-invalid", [raw_operation(with_range("shadows", hue=220.5))], "malformed", "integrity")
    seed("grade-string-invalid", [raw_operation(dict(params, balance="20"))], "malformed", "integrity")
    seed("grade-missing-key-invalid", [raw_operation({k: v for k, v in params.items() if k != "midtones"})], "malformed", "integrity")
    seed("grade-extra-key-invalid", [raw_operation(dict(params, wheel="shadows"))], "malformed", "integrity")
    seed("grade-range-missing-key-invalid", [raw_operation(dict(params, shadows={"hue": 220, "sat": 20}))], "malformed", "integrity")
    seed("grade-range-extra-key-invalid", [raw_operation(with_range("shadows", chroma=3))], "malformed", "integrity")
    seed("grade-range-list-invalid", [raw_operation(dict(params, shadows=[220, 20, 0]))], "malformed", "integrity")
    seed("grade-params-list-invalid", [raw_operation([15, 100])], "malformed", "integrity")
    seed("grade-twice-invalid", [valid, s12_grade(balance=5)], "malformed", "integrity")
    seed("grade-before-mixer-invalid", [valid, s10_mixer(mode="grayscale")], "malformed", "integrity")
    seed("grade-graph2-invalid", [valid], "malformed", "integrity", graph=2)
    seed("grade-graph1-invalid", [valid], "malformed", "integrity", graph=1)
    seed("grade-later-version", [raw_operation(params, version=2)], "unsupported", "unsupported")
    # S17d made defringe available: the reserved kind is dehaze, before the grade.
    seed("grade-with-reserved-dehaze", [g3_operation("dehaze", version=RESERVED_VERSION), valid], "unsupported", "unsupported")
    return {"asset": ASSET, "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S15: `postCropVignette` v1 and `grain` v1 (S10-S15 operator sheets 0.10, 6.1, 6.2). Written here
# by hand from the sheets, independently of the Swift encoder. The vignette's defaults are
# 0 / 50 / 0 / 50 / 0 with the Highlight Priority style; grain's are 0 / 25 / 50 plus its seed.
S15_SEED = 1653368407
S15_STYLES = ("highlightPriority", "colorPriority", "paintOverlay")
VIGNETTE_DEFAULT = {"amount": 0, "feather": 50, "highlights": 0, "midpoint": 50, "roundness": 0, "style": "highlightPriority"}
GRAIN_DEFAULT = {"amount": 0, "roughness": 50, "size": 25}


def s15_vignette(amount=0, midpoint=50, roundness=0, feather=50, highlights=0, style="highlightPriority"):
    return {"id": "postCropVignette", "params": {"amount": amount, "feather": feather, "highlights": highlights, "midpoint": midpoint,
                                                 "roundness": roundness, "style": style}, "version": 1}


def s15_grain(amount=0, size=25, roughness=50, seed=S15_SEED):
    return {"id": "grain", "params": {"amount": amount, "roughness": roughness, "seed": seed, "size": size}, "version": 1}


def s15_fixtures():
    def recipe(name, operations, note="", codec="ok"):
        vignette = next((o["params"] for o in operations if o["id"] == "postCropVignette"), VIGNETTE_DEFAULT)
        grain = next((o["params"] for o in operations if o["id"] == "grain"), None)
        text = g3_bytes(operations)
        for whole in range(-5, 6):
            text = text.replace('"ev":%d.0}' % whole, '"ev":%d}' % whole)
        return {"name": name, "bytes": text, "graphVersion": 3, "vignette": vignette,
                "grain": dict(GRAIN_DEFAULT, seed=None) if grain is None else grain,
                "vignettePresent": any(o["id"] == "postCropVignette" for o in operations), "grainPresent": grain is not None,
                "vignetteNode": vignette["amount"] != 0, "grainNode": grain is not None and grain["amount"] != 0,
                "kinds": [o["id"] for o in operations], "codec": codec, "note": note}

    recipes = [
        recipe("vignette-sheet", [s15_vignette(amount=-2, midpoint=45, feather=78)], "the sheet's example values (0.10)"),
        recipe("vignette-amount-only", [s15_vignette(amount=-30)], "one field; the others are written at their defaults"),
        recipe("vignette-dark-extremes", [s15_vignette(amount=-100, midpoint=0, roundness=-100, feather=0, highlights=100)]),
        recipe("vignette-light-extremes", [s15_vignette(amount=100, midpoint=100, roundness=100, feather=100)]),
        recipe("vignette-stored-at-amount-zero", [s15_vignette(midpoint=30, feather=70)],
               "recipe identity is not render identity (0.6): the fields are stored at amount 0, and there is no graph node"),
        recipe("vignette-color-priority", [s15_vignette(amount=-20, style="colorPriority")],
               "a declared style this build cannot render (U-10): the parser reads it, the codec reports unsupported", codec="unsupported"),
        recipe("vignette-paint-overlay", [s15_vignette(amount=-20, style="paintOverlay")], codec="unsupported"),
        recipe("vignette-other-style-at-amount-zero", [s15_vignette(style="colorPriority")],
               "another style is unsupported even with no graph node: it is never shown as Highlight Priority", codec="unsupported"),
        recipe("grain-sheet", [s15_grain(amount=10, size=20, roughness=38)], "the sheet's example values (0.10)"),
        recipe("grain-amount-only", [s15_grain(amount=25)]),
        recipe("grain-extremes", [s15_grain(amount=100, size=100, roughness=100)]),
        recipe("grain-seed-kept-at-defaults", [s15_grain()],
               "every field back at its default: the operation stays (it carries its seed), and there is no graph node"),
        recipe("grain-stored-at-amount-zero", [s15_grain(size=60, roughness=10)]),
        recipe("grain-seed-zero", [s15_grain(amount=10, seed=0)]),
        recipe("grain-seed-maximum", [s15_grain(amount=10, seed=4294967295)]),
        recipe("vignette-grain", [s15_vignette(amount=-30, feather=60, highlights=50), s15_grain(amount=25)],
               "canonical order: postCropVignette (19th kind), then grain (20th kind); the real-use values"),
        recipe("all-six", [{"id": "exposure", "params": {"ev": 0.37}, "version": 1}, g3_tone(contrast=12, whites=9, blacks=-5),
                           s10_presence(saturation=-3, vibrance=11), s10_mixer(hue=s10_bands(orange=5), luminance=s10_bands(blue=-50)),
                           s15_vignette(amount=-2, midpoint=45, feather=78), s15_grain(amount=10, size=20, roughness=38)],
               "every operation this build renders, in the canonical order"),
        recipe("p-like-synthetic", [g3_tone(contrast=8, whites=-6, blacks=4), s10_presence(saturation=-5, vibrance=18),
                                    s15_vignette(amount=-9, midpoint=40, feather=68), s15_grain(amount=40, size=30, roughness=64, seed=77)],
               "synthetic values in the field set of a typical preset; never a user's preset"),
    ]
    seeds = {}

    def seed(name, operations, parser, codec, graph=3):
        seeds[f"s15-{1 + len(seeds):02d}-{name}.json"] = {"bytes": g3_bytes(operations, graph), "parser": parser, "codec": codec}

    def raw_operation(kind, params, version=1):
        return {"id": kind, "params": params, "version": version}

    vignette_params = s15_vignette(amount=-30)["params"]
    grain_params = s15_grain(amount=25)["params"]
    seed("vignette", [s15_vignette(amount=-2, midpoint=45, feather=78)], "ok", "ok")
    seed("vignette-ends", [s15_vignette(amount=100, midpoint=0, roundness=-100, feather=100, highlights=100)], "ok", "ok")
    seed("vignette-stored-at-amount-zero", [s15_vignette(roundness=40)], "ok", "ok")
    seed("vignette-color-priority", [s15_vignette(amount=-20, style="colorPriority")], "ok", "unsupported")
    seed("vignette-paint-overlay", [s15_vignette(amount=-20, style="paintOverlay")], "ok", "unsupported")
    seed("grain", [s15_grain(amount=10, size=20, roughness=38)], "ok", "ok")
    seed("grain-defaults-with-seed", [s15_grain()], "ok", "ok")
    seed("grain-seed-zero", [s15_grain(amount=100, seed=0)], "ok", "ok")
    seed("grain-seed-maximum", [s15_grain(amount=1, size=0, roughness=0, seed=4294967295)], "ok", "ok")
    seed("vignette-grain", [G3_EXPOSURE, g3_tone(contrast=12), s15_vignette(amount=-30, feather=60, highlights=50), s15_grain(amount=25)], "ok", "ok")
    seed("vignette-alldefault-invalid", [s15_vignette()], "malformed", "integrity")
    seed("vignette-amount-range-invalid", [s15_vignette(amount=-101)], "malformed", "integrity")
    seed("vignette-midpoint-negative-invalid", [s15_vignette(amount=-30, midpoint=-1)], "malformed", "integrity")
    seed("vignette-feather-range-invalid", [s15_vignette(amount=-30, feather=101)], "malformed", "integrity")
    seed("vignette-highlights-fraction-invalid", [raw_operation("postCropVignette", dict(vignette_params, highlights=0.5))], "malformed", "integrity")
    seed("vignette-roundness-type-invalid", [raw_operation("postCropVignette", dict(vignette_params, roundness="0"))], "malformed", "integrity")
    seed("vignette-style-unknown-invalid", [raw_operation("postCropVignette", dict(vignette_params, style="sepia"))], "malformed", "integrity")
    seed("vignette-style-type-invalid", [raw_operation("postCropVignette", dict(vignette_params, style=1))], "malformed", "integrity")
    seed("vignette-missing-key-invalid", [raw_operation("postCropVignette", {k: v for k, v in vignette_params.items() if k != "style"})],
         "malformed", "integrity")
    seed("vignette-extra-key-invalid", [raw_operation("postCropVignette", dict(vignette_params, color=0))], "malformed", "integrity")
    seed("vignette-twice-invalid", [s15_vignette(amount=-1), s15_vignette(amount=-2)], "malformed", "integrity")
    seed("vignette-graph2-invalid", [s15_vignette(amount=-30)], "malformed", "integrity", graph=2)
    # ADR-140: postCropVignette version 2 (VG-1) is a declared version now (adr140-seed-expect.json); the later version is 3.
    seed("vignette-later-version", [raw_operation("postCropVignette", vignette_params, version=3)], "unsupported", "unsupported")
    seed("grain-before-vignette-invalid", [s15_grain(amount=25), s15_vignette(amount=-30)], "malformed", "integrity")
    seed("grain-amount-range-invalid", [s15_grain(amount=101)], "malformed", "integrity")
    seed("grain-size-negative-invalid", [s15_grain(amount=25, size=-1)], "malformed", "integrity")
    seed("grain-roughness-fraction-invalid", [raw_operation("grain", dict(grain_params, roughness=37.5))], "malformed", "integrity")
    seed("grain-seed-negative-invalid", [s15_grain(amount=25, seed=-1)], "malformed", "integrity")
    seed("grain-seed-overflow-invalid", [s15_grain(amount=25, seed=4294967296)], "malformed", "integrity")
    seed("grain-seed-fraction-invalid", [raw_operation("grain", dict(grain_params, seed=1.5))], "malformed", "integrity")
    seed("grain-seed-type-invalid", [raw_operation("grain", dict(grain_params, seed="1653368407"))], "malformed", "integrity")
    seed("grain-missing-seed-invalid", [raw_operation("grain", {k: v for k, v in grain_params.items() if k != "seed"})], "malformed", "integrity")
    seed("grain-extra-key-invalid", [raw_operation("grain", dict(grain_params, frequency=38))], "malformed", "integrity")
    seed("grain-twice-invalid", [s15_grain(amount=1), s15_grain(amount=2)], "malformed", "integrity")
    seed("grain-graph1-invalid", [s15_grain(amount=25)], "malformed", "integrity", graph=1)
    seed("grain-later-version", [raw_operation("grain", grain_params, version=2)], "unsupported", "unsupported")
    # S17d made defringe available: the reserved kind before the effects is dehaze.
    seed("effects-with-reserved-dehaze", [g3_operation("dehaze", version=RESERVED_VERSION), s15_vignette(amount=-30), s15_grain(amount=25)],
         "unsupported", "unsupported")
    seed("unsupported-style-with-malformed-grain", [s15_vignette(amount=-20, style="colorPriority"), s15_grain(amount=101)],
         "malformed", "integrity")
    return {"asset": ASSET, "seed": S15_SEED, "styles": list(S15_STYLES), "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S16: `crop` v1 (brief section 1). Edges are exact millionths, the angle exact hundredths; whole
# values are written as integers here because JSONEncoder prints a whole Double without a fraction.
# ADR-067: `constrain` (one per-photo flag for the crop tool and the Transform panel) defaults to
# off, as in Lightroom.
CROP_DEFAULT = {"angle": 0, "aspect": "original", "bottom": 1, "constrain": False, "flipH": False, "left": 0, "quarterTurns": 0,
                "right": 1, "top": 0}


def crop_operation(version=1, **changes):
    return {"id": "crop", "params": dict(CROP_DEFAULT, **changes), "version": version}


def s16_fixtures():
    def values(operation):
        params = operation["params"]
        aspect = params["aspect"]
        return {"left": round(params["left"] * 1_000_000), "top": round(params["top"] * 1_000_000),
                "right": round(params["right"] * 1_000_000), "bottom": round(params["bottom"] * 1_000_000),
                "angleHundredths": round(params["angle"] * 100),
                "aspect": aspect if isinstance(aspect, str) else f"{aspect['w']}x{aspect['h']}",
                "quarterTurns": params["quarterTurns"], "flipH": params["flipH"], "constrain": params["constrain"],
                "renderIdentity": params["left"] == 0 and params["top"] == 0 and params["right"] == 1 and params["bottom"] == 1
                and params["angle"] == 0 and params["quarterTurns"] == 0 and not params["flipH"]}

    def golden_crop(name, operation, others=(), note=""):
        return {"name": name, "bytes": g3_bytes(list(others) + [operation]), "crop": values(operation),
                "exposureHundredths": 37 if G3_EXPOSURE in others else 0, "withTone": any(o["id"] == "basicTone" for o in others),
                "operation": json.dumps(operation, sort_keys=True, separators=(",", ":")), "note": note}

    recipes = [
        golden_crop("crop-rect-only", crop_operation(left=0.1, top=0.2, right=0.9, bottom=0.8, aspect="free")),
        golden_crop("crop-straighten-constrained", crop_operation(angle=1.72, left=0.021336, top=0.021336, right=0.978664, bottom=0.978664,
                                                                  constrain=True),
                    note="the R7 3:2 inscribed rectangle at 1.72 degrees, edges rounded inward"),
        golden_crop("crop-turn-only", crop_operation(quarterTurns=1)),
        golden_crop("crop-flip-only", crop_operation(flipH=True)),
        golden_crop("crop-vertical-flip", crop_operation(quarterTurns=2, flipH=True), note="a vertical flip in canonical form"),
        golden_crop("crop-aspect-only", crop_operation(aspect={"h": 5, "w": 4}), note="tool state only: written, but no geometry node"),
        golden_crop("crop-constrain-on-only", crop_operation(constrain=True), note="tool state only (ADR-067: the default is off)"),
        golden_crop("crop-everything", crop_operation(angle=-13, aspect={"h": 2, "w": 3}, left=0.2, top=0.15, right=0.8, bottom=0.75,
                                                      quarterTurns=3, flipH=True, constrain=False)),
        golden_crop("crop-after-exposure-and-tone", crop_operation(angle=0.5, left=0.05, top=0.05, right=0.95, bottom=0.95),
                    others=(G3_EXPOSURE, g3_tone(contrast=12)), note="canonical order: exposure, basicTone, crop"),
        golden_crop("crop-tiny-edges", crop_operation(left=0.000001, right=0.999999, aspect="free"),
                    note="the smallest edge: the encoders must agree on its exponent form"),
        golden_crop("crop-angle-plus-45", crop_operation(angle=45, constrain=False)),
        golden_crop("crop-angle-minus-45", crop_operation(angle=-45, constrain=False)),
        golden_crop("crop-hundredth", crop_operation(angle=0.01, constrain=False)),
    ]

    seeds = {}

    def seed(name, operations, parser, graph=3, raw=None):
        # limitExceeded: well-formed JSON text whose number is not a finite binary64 value.
        codec = {"ok": "ok", "malformed": "integrity", "limitExceeded": "integrity", "unsupported": "unsupported"}[parser]
        data = raw if raw is not None else g3_bytes(operations, graph)
        seeds[f"s16-{len(seeds) + 1:02d}-{name}.json"] = {"bytes": data, "parser": parser, "codec": codec}

    def raw_params(text):
        """A recipe whose crop params are the given JSON text (for values json.dumps cannot write)."""
        return g3_bytes([crop_operation()]).replace(json.dumps(CROP_DEFAULT, sort_keys=True, separators=(",", ":")), text)

    seed("crop-rect", [crop_operation(left=0.1, top=0.2, right=0.9, bottom=0.8, aspect="free")], "ok")
    seed("crop-straighten", [crop_operation(angle=1.72, left=0.021336, top=0.021336, right=0.978664, bottom=0.978664, constrain=True)], "ok")
    seed("crop-everything", [crop_operation(angle=-13, aspect={"h": 2, "w": 3}, left=0.2, top=0.15, right=0.8, bottom=0.75,
                                            quarterTurns=3, flipH=True, constrain=False)], "ok")
    seed("crop-after-exposure-tone", [G3_EXPOSURE, g3_tone(contrast=12), crop_operation(quarterTurns=2)], "ok")
    seed("crop-all-defaults-invalid", [crop_operation()], "malformed")
    seed("crop-left-equals-right-invalid", [crop_operation(left=0.5, right=0.5)], "malformed")
    seed("crop-left-after-right-invalid", [crop_operation(left=0.6, right=0.4)], "malformed")
    seed("crop-top-after-bottom-invalid", [crop_operation(top=0.9, bottom=0.1)], "malformed")
    seed("crop-edge-above-one-invalid", [crop_operation(right=1.000001)], "malformed")
    seed("crop-edge-negative-invalid", [crop_operation(left=-0.000001)], "malformed")
    seed("crop-edge-not-millionth-invalid", [crop_operation(left=0.1234567)], "malformed")
    seed("crop-edge-string-invalid", [crop_operation(left="0.1")], "malformed")
    seed("crop-angle-range-invalid", [crop_operation(angle=45.01)], "malformed")
    seed("crop-angle-not-hundredth-invalid", [crop_operation(angle=1.725)], "malformed")
    seed("crop-aspect-unknown-invalid", [crop_operation(aspect="square")], "malformed")
    seed("crop-aspect-zero-invalid", [crop_operation(aspect={"h": 0, "w": 1})], "malformed")
    seed("crop-aspect-range-invalid", [crop_operation(aspect={"h": 1, "w": 10000})], "malformed")
    seed("crop-aspect-not-reduced-invalid", [crop_operation(aspect={"h": 4, "w": 6})], "malformed")
    seed("crop-aspect-extra-key-invalid", [crop_operation(aspect={"h": 2, "w": 3, "x": 1})], "malformed")
    seed("crop-aspect-fraction-invalid", [crop_operation(aspect={"h": 2.5, "w": 3})], "malformed")
    seed("crop-turns-range-invalid", [crop_operation(quarterTurns=4)], "malformed")
    seed("crop-turns-negative-invalid", [crop_operation(quarterTurns=-1)], "malformed")
    seed("crop-turns-fraction-invalid", [crop_operation(quarterTurns=1.5)], "malformed")
    seed("crop-flip-number-invalid", [crop_operation(flipH=1)], "malformed")
    seed("crop-constrain-null-invalid", [crop_operation(constrain=None)], "malformed")
    missing = dict(CROP_DEFAULT, quarterTurns=1)
    del missing["constrain"]
    seed("crop-missing-key-invalid", [{"id": "crop", "params": missing, "version": 1}], "malformed")
    seed("crop-extra-key-invalid", [{"id": "crop", "params": dict(CROP_DEFAULT, quarterTurns=1, perspective=0), "version": 1}], "malformed")
    seed("crop-params-array-invalid", [{"id": "crop", "params": [0, 0, 1, 1], "version": 1}], "malformed")
    seed("crop-graph2-invalid", [crop_operation(quarterTurns=1)], "malformed", graph=2)
    seed("crop-twice-invalid", [crop_operation(quarterTurns=1), crop_operation(quarterTurns=2)], "malformed")
    seed("crop-before-tone-invalid", [crop_operation(quarterTurns=1), g3_tone(contrast=12)], "malformed")
    seed("crop-edge-overflow-invalid", None, "limitExceeded",
         raw=raw_params('{"angle":0,"aspect":"original","bottom":1,"constrain":true,"flipH":false,"left":0,"quarterTurns":1,"right":1e400,"top":0}'))
    seed("crop-version-2-unsupported", [crop_operation(version=2, quarterTurns=1)], "unsupported")
    return {"asset": ASSET, "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S16b: `perspective` v1 (candidate OP-PERSPECTIVE-1). Keys {aspect, horizontal, rotate, scale,
# vertical, x, y}; vertical, horizontal, aspect integers in -100...100, scale an integer 50...150,
# rotate an exact tenth of a degree within +-10, x and y exact tenths within +-100. Whole values are
# written as integers (JSONEncoder prints a whole Double without a fraction).
PERSPECTIVE_DEFAULT = {"aspect": 0, "horizontal": 0, "rotate": 0, "scale": 100, "vertical": 0, "x": 0, "y": 0}


def perspective_operation(version=1, **changes):
    return {"id": "perspective", "params": dict(PERSPECTIVE_DEFAULT, **changes), "version": version}


def s16b_fixtures():
    def values(operation):
        params = operation["params"]
        return {"vertical": params["vertical"], "horizontal": params["horizontal"], "rotateTenths": round(params["rotate"] * 10),
                "aspect": params["aspect"], "scale": params["scale"], "xTenths": round(params["x"] * 10), "yTenths": round(params["y"] * 10),
                "hasHomography": any(params[key] != PERSPECTIVE_DEFAULT[key] for key in PERSPECTIVE_DEFAULT if key != "rotate"),
                "version": operation["version"]}

    def golden(name, operation, others=(), after=(), note=""):
        return {"name": name, "bytes": g3_bytes(list(others) + [operation] + list(after)), "perspective": values(operation),
                "exposureHundredths": 37 if G3_EXPOSURE in others else 0, "withTone": any(o["id"] == "basicTone" for o in others),
                "withCrop": bool(after), "operation": json.dumps(operation, sort_keys=True, separators=(",", ":")), "note": note}

    recipes = [
        golden("perspective-vertical", perspective_operation(vertical=-24)),
        golden("perspective-g3-sample", perspective_operation(vertical=15), note="G3's reserved sample, now a valid perspective v1"),
        golden("perspective-rotate-only", perspective_operation(rotate=1.5), note="no homography: Rotate joins the crop angle"),
        golden("perspective-tenths", perspective_operation(rotate=-0.3, x=12.5, y=-0.1)),
        golden("perspective-extremes", perspective_operation(vertical=100, horizontal=-100, rotate=-10, aspect=100, scale=50, x=100, y=-100)),
        golden("perspective-scale-only", perspective_operation(scale=150)),
        golden("perspective-with-everything", perspective_operation(vertical=-60, horizontal=35, rotate=2.5, aspect=20, scale=120, x=-12.5, y=8),
               others=(G3_EXPOSURE, g3_tone(contrast=12)), after=(crop_operation(angle=1.72, left=0.1, top=0.12, right=0.85, bottom=0.9, aspect="free"),),
               note="canonical order: exposure, basicTone, perspective, crop"),
        # ADR-099.3: version 2 (OP-PERSPECTIVE-2, Lightroom's measured Rotate/Aspect/offsets) has the same parameters.
        golden("perspective-v2-lightroom-rows", perspective_operation(version=2, rotate=5, aspect=-50, x=10, y=10),
               note="version 2: the rows E-LRP batch 1 measured"),
        golden("perspective-v2-rotate-only", perspective_operation(version=2, rotate=-2.5), note="version 2: Rotate alone, no homography"),
    ]

    seeds = {}

    def seed(name, operations, parser, graph=3, raw=None):
        codec = {"ok": "ok", "malformed": "integrity", "limitExceeded": "integrity", "unsupported": "unsupported"}[parser]
        data = raw if raw is not None else g3_bytes(operations, graph)
        seeds[f"s16b-{len(seeds) + 1:02d}-{name}.json"] = {"bytes": data, "parser": parser, "codec": codec}

    seed("perspective-vertical", [perspective_operation(vertical=-24)], "ok")
    seed("perspective-tenths", [perspective_operation(rotate=-0.3, x=12.5, y=-0.1)], "ok")
    seed("perspective-before-crop", [perspective_operation(horizontal=30), crop_operation(quarterTurns=1)], "ok")
    seed("perspective-all-defaults-invalid", [perspective_operation()], "malformed")
    seed("perspective-vertical-range-invalid", [perspective_operation(vertical=101)], "malformed")
    seed("perspective-vertical-fraction-invalid", [perspective_operation(vertical=1.5)], "malformed")
    seed("perspective-scale-low-invalid", [perspective_operation(scale=49)], "malformed")
    seed("perspective-scale-high-invalid", [perspective_operation(scale=151)], "malformed")
    seed("perspective-rotate-range-invalid", [perspective_operation(rotate=10.1)], "malformed")
    seed("perspective-rotate-not-tenth-invalid", [perspective_operation(rotate=0.25)], "malformed")
    seed("perspective-x-range-invalid", [perspective_operation(x=100.1)], "malformed")
    seed("perspective-y-not-tenth-invalid", [perspective_operation(y=0.05)], "malformed")
    seed("perspective-string-invalid", [perspective_operation(vertical="5")], "malformed")
    missing = dict(PERSPECTIVE_DEFAULT, vertical=5)
    del missing["y"]
    seed("perspective-missing-key-invalid", [{"id": "perspective", "params": missing, "version": 1}], "malformed")
    seed("perspective-extra-key-invalid", [{"id": "perspective", "params": dict(PERSPECTIVE_DEFAULT, vertical=5, upright=1), "version": 1}],
         "malformed")
    seed("perspective-params-array-invalid", [{"id": "perspective", "params": [0, 0], "version": 1}], "malformed")
    seed("perspective-graph2-invalid", [perspective_operation(vertical=5)], "malformed", graph=2)
    seed("perspective-twice-invalid", [perspective_operation(vertical=5), perspective_operation(vertical=6)], "malformed")
    seed("perspective-after-crop-invalid", [crop_operation(quarterTurns=1), perspective_operation(vertical=5)], "malformed")
    seed("perspective-overflow-invalid", None, "limitExceeded",
         raw=g3_bytes([perspective_operation(vertical=5)]).replace('"x":0', '"x":1e400'))
    # ADR-099.3: version 2 decodes (slot 21 was "version 2 unsupported" before it existed); version 3 is the later version.
    seed("perspective-version-3-unsupported", [perspective_operation(version=3, vertical=5)], "unsupported")
    seed("perspective-version-2", [perspective_operation(version=2, rotate=5, aspect=-50, y=10)], "ok")
    return {"asset": ASSET, "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S17b: `lensProfile` v1 and `lensManual` v1 (OP-LENS-1; S17 brief section 5 with the S17b encoding
# documented at the top of PhotoParsers/Recipes/LensOperationParsers.swift). Written here by hand from
# that documentation, independently of the Swift encoder. Every lens, key and number is synthetic
# (shapes borrowed from the oracle's fixtures, Tests/Fixtures/lens/lens-fixtures.json); no Lensfun or
# Adobe profile data is copied. Whole doubles are written as integers (JSONEncoder prints a whole
# Double without a fraction); every other number is chosen so Python's repr and Swift's shortest
# representation agree.
LENS_SCALES_DEFAULT = {"distortion": 100, "tca": 100, "vignetting": 100}
LENS_SHOT_NONE = {"apertureSource": "none", "distanceM": None, "fNumber": None, "focalMM": None, "focalSource": "none"}
LENS_MANUAL_DEFAULT = {"distortion": 0, "vignetting": {"amount": 0, "midpoint": 50}}
LENSFUN_COMMIT = "0" * 40  # a synthetic pinned-database version
LCP_SHA = "5" * 8 + "a" * 56  # a synthetic imported-file SHA-256 (lowercase hexadecimal)
LENS_FLAGS = ("focusDistanceAssumed", "distortionOutsideCalibratedRange", "chromaticAberrationOutsideCalibratedRange",
              "vignettingOutsideCalibratedRange", "vignettingNoNearbySample", "noFocalLength", "noAperture", "unsupportedModel",
              "lcpConventionUnverified", "lcpSensorUnknown", "focalFromProfile")


def lens_whole(value):
    """Whole floats as integers, recursively (so json.dumps prints what JSONEncoder prints)."""
    if isinstance(value, bool) or value is None:
        return value
    if isinstance(value, float):
        return int(value) if value.is_integer() else value
    if isinstance(value, dict):
        return {key: lens_whole(item) for key, item in value.items()}
    if isinstance(value, list):
        return [lens_whole(item) for item in value]
    return value


def lens_reference(key, name, source="lensfun", mount="native", aspect=1.5, crop=1.6, version=LENSFUN_COMMIT):
    return {"calibAspect": aspect, "calibCrop": crop, "key": key, "mountRelation": mount, "name": name, "source": source,
            "sourceVersion": version}


def lens_resolution(distortion=None, tca=None, vignetting=None, flags=(), crop=1.613, orientation=1, focal=40, center=(0, 0)):
    return {"center": list(center), "distortion": distortion, "flags": list(flags), "imageCrop": crop, "orientation": orientation,
            "realFocal": focal, "tca": tca, "vignetting": vignetting}


def lens_terms(model, *terms):
    return {"model": model, "terms": list(terms)}


def lens_acm(terms, focal=(1.7, 1.7), center=(0.502, 0.497), model="acm", scale=None):
    out = {"focal": list(focal), "imageCenter": list(center), "terms": list(terms)}
    if model is not None:
        out["model"] = model
    if scale is not None:
        out["scale"] = scale
    return out


def lens_shot(focal=40, fnumber=5.6, focal_source="exif", aperture_source="exif", distance=None):
    return {"apertureSource": aperture_source if fnumber is not None else "none", "distanceM": distance, "fNumber": fnumber,
            "focalMM": focal, "focalSource": focal_source if focal is not None else "none"}


def lens_profile_params(enable=True, profile=None, resolved=None, scales=None, mode="auto", rule=None, shot=None):
    return lens_whole({"enable": enable, "profile": profile, "resolved": resolved, "scales": dict(scales or LENS_SCALES_DEFAULT),
                       "selection": {"mode": mode, "ruleID": rule}, "shot": dict(shot or LENS_SHOT_NONE)})


def lens_profile_operation(params, version=1):
    return {"id": "lensProfile", "params": params, "version": version}


def lens_manual_operation(distortion=0, amount=0, midpoint=50, version=1):
    return {"id": "lensManual", "params": {"distortion": distortion, "vignetting": {"amount": amount, "midpoint": midpoint}},
            "version": version}


# The synthetic profiles of the S17b goldens and seeds.
LENS_PTLENS_PA = lens_profile_params(
    profile=lens_reference("Synthetic|17-40-like ptlens", "17-40-like ptlens"),
    resolved=lens_resolution(distortion=lens_terms("ptlens", -0.003, 0.02, -0.001), vignetting=lens_terms("pa", -0.8, 0.3, -0.1),
                             flags=["focusDistanceAssumed"]),
    shot=lens_shot(40, 5.6))
LENS_POLY3_LINEAR = lens_profile_params(
    profile=lens_reference("Synthetic|tca linear", "tca linear"),
    resolved=lens_resolution(distortion=lens_terms("poly3", -0.01), tca=lens_terms("linear", 1.0004, 0.9997), focal=30),
    shot=lens_shot(30, 4.0))
LENS_POLY5_POLY3 = lens_profile_params(
    profile=lens_reference("Synthetic|poly5 24mm", "poly5 24mm", crop=1.5),
    resolved=lens_resolution(distortion=lens_terms("poly5", -0.04, 0.008),
                             tca=lens_terms("poly3", 1.0002, 0.9998, 0.0003, -0.0002, -0.0001, 0.0002), crop=1.5, focal=24,
                             flags=["distortionOutsideCalibratedRange", "focusDistanceAssumed"]),
    shot=lens_shot(24, 8.0))
LENS_ACM_MANUAL = lens_profile_params(
    profile=lens_reference("userLCP|" + LCP_SHA[:16], "Synthetic 40mm LCP (other mount)", source="userLCP", mount="otherMount",
                           crop=1.5, version=LCP_SHA),
    resolved=lens_resolution(
        distortion=lens_acm([-0.12, 0.15, -0.07, 0.0004, -0.0003]),
        tca={"blue": lens_acm([-0.0006, 0.0015, -0.0008, -0.0001, 5e-05], model=None, scale=0.9995), "model": "acm",
             "red": lens_acm([0.0008, -0.002, 0.001, 0.0001, -0.0001], model=None, scale=1.0004)},
        vignetting=lens_acm([-0.9, 0.35, -0.08], center=(0.501, 0.498)),
        flags=["lcpConventionUnverified", "lcpSensorUnknown"]),
    mode="manual", shot=lens_shot(40, 2.8))
LENS_RULE = lens_profile_params(
    profile=lens_reference("Synthetic|75mm manual prime", "75mm manual prime", crop=1.5),
    resolved=lens_resolution(distortion=lens_terms("poly3", 0.004), vignetting=lens_terms("pa", -0.5, 0.2, -0.05), focal=75,
                             flags=["focusDistanceAssumed"]),
    mode="rule", rule="rule-r7-no-lens-data", shot=lens_shot(75, 1.2, focal_source="rule", aperture_source="manual"))
LENS_ENABLED_NO_PROFILE = lens_profile_params()
LENS_DISABLED = dict(LENS_PTLENS_PA, enable=False)
LENS_UNRESOLVED = lens_profile_params(profile=lens_reference("Synthetic|zoom without focal", "zoom without focal"), shot=LENS_SHOT_NONE)
LENS_SCALES_ZERO = dict(LENS_PTLENS_PA, scales={"distortion": 0, "tca": 0, "vignetting": 0})
LENS_SCALES_EDGES = dict(LENS_POLY3_LINEAR, scales={"distortion": 200, "tca": 0, "vignetting": 200})
LENS_PORTRAIT = lens_profile_params(
    profile=lens_reference("Synthetic|orientation 6", "orientation 6"),
    resolved=lens_resolution(distortion=lens_terms("ptlens", -0.003, 0.02, -0.001), vignetting=lens_terms("pa", -0.8, 0.3, -0.1),
                             orientation=6, center=(0.1, -0.05), flags=["focusDistanceAssumed"]),
    shot=lens_shot(40, 5.6, distance=2.5))


def lens_renders(params):
    """The profile components that render (render identity: disabled, nothing resolved, or each component at 0)."""
    if not params["enable"] or params["resolved"] is None:
        return []
    resolved, scales = params["resolved"], params["scales"]
    return [name for name, key in (("distortion", "distortion"), ("chromaticAberration", "tca"), ("vignetting", "vignetting"))
            if resolved[key] is not None and scales[key] > 0]


def s17b_fixtures():
    def golden(name, profile=None, manual=None, exposure=False, tone=False, perspective=False, crop=False, note=""):
        operations = []
        if profile is not None:
            operations.append(lens_profile_operation(profile))
        if manual is not None:
            operations.append(lens_manual_operation(*manual))
        if exposure:
            operations.append(G3_EXPOSURE)
        if tone:
            operations.append(g3_tone(contrast=12))
        if perspective:
            operations.append(perspective_operation(vertical=-24))
        if crop:
            operations.append(crop_operation(left=0.1, top=0.1, right=0.9, bottom=0.9, aspect="free", constrain=True))
        manual_params = None if manual is None else lens_manual_operation(*manual)["params"]
        return {"name": name, "bytes": g3_bytes(operations), "lensProfile": profile, "lensManual": manual_params,
                "profileOperation": None if profile is None else json.dumps(lens_profile_operation(profile), sort_keys=True,
                                                                            separators=(",", ":")),
                "kinds": [o["id"] for o in operations], "exposureHundredths": 37 if exposure else 0, "withTone": tone,
                "withPerspective": perspective, "withCrop": crop, "profileRenders": [] if profile is None else lens_renders(profile),
                "manualRenders": manual is not None and (manual[0] != 0 or manual[1] != 0), "note": note}

    recipes = [
        golden("lensfun-ptlens-pa-auto", LENS_PTLENS_PA, note="an exact native Lensfun match (Auto), ptlens distortion and pa vignetting"),
        golden("lensfun-poly3-linear-tca", LENS_POLY3_LINEAR),
        golden("lensfun-poly5-poly3-tca", LENS_POLY5_POLY3, note="two flags, sorted"),
        golden("lcp-acm-manual-other-mount", LENS_ACM_MANUAL,
               note="an imported LCP chosen in Assign Lens (Manual, other mount): acm distortion, CA and vignette"),
        golden("rule-selection", LENS_RULE, note="a lens rule: the focal length from the rule, the aperture entered by hand"),
        golden("enabled-without-profile", LENS_ENABLED_NO_PROFILE,
               note="Enable Profile Corrections with no profile for the lens: stored (the user's choice), renders nothing"),
        golden("disabled-with-profile", LENS_DISABLED, note="the assignment is kept while the corrections are off: renders nothing"),
        golden("profile-unresolved", LENS_UNRESOLVED, note="a profile with nothing resolved (no focal length): renders nothing"),
        golden("scales-zero", LENS_SCALES_ZERO, note="every amount 0: recipe identity is not render identity"),
        golden("scales-edges", LENS_SCALES_EDGES, note="amounts 200, 0 and 200"),
        golden("portrait-orientation-6", LENS_PORTRAIT, note="resolved for EXIF orientation 6, with a centre offset and a focus distance"),
        golden("manual-only", manual=(25, -40, 30)),
        golden("manual-midpoint-only", manual=(0, 0, 70), note="a midpoint alone is stored and renders nothing"),
        golden("both-with-everything", LENS_PTLENS_PA, manual=(-20, 15, 50), exposure=True, tone=True, perspective=True, crop=True,
               note="canonical order: lensProfile, lensManual, exposure, basicTone, perspective, crop"),
    ]

    seeds = {}

    def seed(name, operations, parser, graph=3, raw=None):
        codec = {"ok": "ok", "malformed": "integrity", "limitExceeded": "integrity", "unsupported": "unsupported"}[parser]
        data = raw if raw is not None else g3_bytes(operations, graph)
        seeds[f"s17b-{len(seeds) + 1:02d}-{name}.json"] = {"bytes": data, "parser": parser, "codec": codec}

    def profile(**changes):
        return lens_profile_operation(dict(LENS_PTLENS_PA, **changes))

    def resolved(**changes):
        return profile(resolved=dict(LENS_PTLENS_PA["resolved"], **changes))

    def reference(**changes):
        return profile(profile=dict(LENS_PTLENS_PA["profile"], **changes))

    ptlens_text = json.dumps(lens_profile_operation(LENS_PTLENS_PA), sort_keys=True, separators=(",", ":"))

    seed("lensfun-ptlens-pa", [lens_profile_operation(LENS_PTLENS_PA)], "ok")
    seed("lcp-acm-manual", [lens_profile_operation(LENS_ACM_MANUAL)], "ok")
    seed("rule-selection", [lens_profile_operation(LENS_RULE)], "ok")
    seed("enabled-without-profile", [lens_profile_operation(LENS_ENABLED_NO_PROFILE)], "ok")
    seed("manual-only", [lens_manual_operation(25, -40, 30)], "ok")
    seed("manual-midpoint-only", [lens_manual_operation(0, 0, 70)], "ok")
    seed("both-with-everything", [lens_profile_operation(LENS_PTLENS_PA), lens_manual_operation(-20, 15, 50), G3_EXPOSURE,
                                  g3_tone(contrast=12), perspective_operation(vertical=-24),
                                  crop_operation(left=0.1, top=0.1, right=0.9, bottom=0.9, aspect="free", constrain=True)], "ok")
    seed("profile-all-defaults-invalid", [lens_profile_operation(lens_profile_params(enable=False))], "malformed")
    seed("resolved-without-profile-invalid", [profile(profile=None)], "malformed")
    seed("rule-mode-without-rule-id-invalid", [profile(selection={"mode": "rule", "ruleID": None})], "malformed")
    seed("rule-id-without-rule-mode-invalid", [profile(selection={"mode": "manual", "ruleID": "rule-a"})], "malformed")
    seed("manual-mode-without-profile-invalid", [lens_profile_operation(lens_profile_params(mode="manual"))], "malformed")
    seed("flags-unsorted-invalid", [resolved(flags=["noAperture", "focusDistanceAssumed"])], "malformed")
    seed("flags-duplicate-invalid", [resolved(flags=["focusDistanceAssumed", "focusDistanceAssumed"])], "malformed")
    seed("flags-unknown-invalid", [resolved(flags=["guessed"])], "malformed")
    seed("orientation-0-invalid", [resolved(orientation=0)], "malformed")
    seed("orientation-9-invalid", [resolved(orientation=9)], "malformed")
    seed("mixed-acm-lensfun-invalid", [resolved(vignetting=lens_acm([-0.9, 0.35, -0.08]))], "malformed")
    seed("ptlens-sum-one-invalid", [resolved(distortion=lens_terms("ptlens", 0.25, 0.5, 0.25))], "malformed")
    seed("number-overflow-invalid", None, "limitExceeded", raw=g3_bytes([lens_profile_operation(LENS_PTLENS_PA)]).replace(
        '"realFocal":40', '"realFocal":1e400'))
    seed("nan-literal-invalid", None, "malformed", raw=g3_bytes([lens_profile_operation(LENS_PTLENS_PA)]).replace(
        '"imageCrop":1.613', '"imageCrop":NaN'))
    seed("poly5-three-terms-invalid", [resolved(distortion=lens_terms("poly5", -0.04, 0.008, 0.001))], "malformed")
    seed("tca-poly3-five-terms-invalid", [resolved(tca=lens_terms("poly3", 1.0002, 0.9998, 0.0003, -0.0002, -0.0001))], "malformed")
    seed("scale-201-invalid", [profile(scales=dict(LENS_SCALES_DEFAULT, tca=201))], "malformed")
    seed("scale-negative-invalid", [profile(scales=dict(LENS_SCALES_DEFAULT, vignetting=-1))], "malformed")
    seed("scale-fraction-invalid", [profile(scales=dict(LENS_SCALES_DEFAULT, distortion=99.5))], "malformed")
    seed("scale-string-invalid", [profile(scales=dict(LENS_SCALES_DEFAULT, distortion="100"))], "malformed")
    seed("manual-distortion-101-invalid", [lens_manual_operation(101, 0, 50)], "malformed")
    seed("manual-amount-minus-101-invalid", [lens_manual_operation(0, -101, 50)], "malformed")
    seed("manual-midpoint-negative-invalid", [lens_manual_operation(10, 0, -1)], "malformed")
    seed("manual-all-defaults-invalid", [lens_manual_operation()], "malformed")
    seed("profile-extra-key-invalid", [lens_profile_operation(dict(LENS_PTLENS_PA, upright=0))], "malformed")
    seed("profile-missing-key-invalid", [lens_profile_operation({k: v for k, v in LENS_PTLENS_PA.items() if k != "shot"})], "malformed")
    seed("reference-missing-name-invalid", [profile(profile={k: v for k, v in LENS_PTLENS_PA["profile"].items() if k != "name"})],
         "malformed")
    seed("resolved-extra-key-invalid", [resolved(digest="x")], "malformed")
    seed("shot-source-disagrees-invalid", [profile(shot=dict(LENS_PTLENS_PA["shot"], focalSource="none"))], "malformed")
    seed("acm-center-out-of-range-invalid", [lens_profile_operation(dict(LENS_ACM_MANUAL, resolved=dict(
        LENS_ACM_MANUAL["resolved"], distortion=lens_acm([-0.12, 0.15, -0.07, 0.0004, -0.0003], center=(1.2, 0.5)))))], "malformed")
    seed("calib-aspect-out-of-range-invalid", [reference(calibAspect=5)], "malformed")
    seed("key-control-character-invalid", [reference(key="Synthetic|\u0007bell")], "malformed")
    seed("key-too-long-invalid", [reference(key="k" * 257)], "malformed")
    seed("source-unknown-invalid", [reference(source="adobe")], "malformed")
    seed("enable-number-invalid", [profile(enable=1)], "malformed")
    seed("lensProfile-graph2-invalid", [lens_profile_operation(LENS_PTLENS_PA)], "malformed", graph=2)
    seed("lensProfile-after-exposure-invalid", [G3_EXPOSURE, lens_profile_operation(LENS_PTLENS_PA)], "malformed")
    seed("lensProfile-twice-invalid", [lens_profile_operation(LENS_PTLENS_PA), lens_profile_operation(LENS_RULE)], "malformed")
    seed("lensManual-before-lensProfile-invalid", [lens_manual_operation(10), lens_profile_operation(LENS_PTLENS_PA)], "malformed")
    seed("lensManual-graph1-invalid", [lens_manual_operation(10)], "malformed", graph=1)
    seed("lensProfile-params-array-invalid", [{"id": "lensProfile", "params": [], "version": 1}], "malformed")
    seed("lensProfile-version-2-unsupported", [lens_profile_operation(LENS_PTLENS_PA, version=2)], "unsupported")
    seed("lensManual-version-2-unsupported", [lens_manual_operation(10, version=2)], "unsupported")
    # S18a made cameraLook available: the reserved kind after the lens operations used here is dehaze (the seed keeps its name).
    seed("lens-then-reserved-look", [lens_profile_operation(LENS_PTLENS_PA), g3_operation("dehaze", version=RESERVED_VERSION)], "unsupported")
    assert ptlens_text in seeds["s17b-01-lensfun-ptlens-pa.json"]["bytes"]
    return {"asset": ASSET, "flags": list(LENS_FLAGS), "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S17c: `caAuto` v1 (OP-CA-AUTO-1; S17 brief section 5 with the S17c encoding documented at the top
# of PhotoParsers/Recipes/CAAutoOperationParser.swift): `{enabled, resolved}`, `resolved` null
# (pending), `{c1B, c1R, c3B, c3R, status: "estimated"}` or `{status}` for a skipped or rejected
# estimate; off with nothing stored is no operation. Synthetic numbers chosen so Python's repr and
# Swift's shortest representation agree.
CA_ESTIMATED = {"c1B": -0.00029, "c1R": 0.00031, "c3B": -0.00021, "c3R": 0.00019, "status": "estimated"}
CA_ZERO = {"c1B": 0, "c1R": 0, "c3B": 0, "c3R": 0, "status": "estimated"}
# ADR-131: `caAuto` v2 (OP-CA-AUTO-1 v2). The params are the same `{enabled, resolved}`; an estimated v2 result is exactly
# `{c1B, c1R, c3B, c3R, status, txB, txR, tyB, tyR}`, the translations finite within ±4 source px (storage bound; the
# acceptance bound is 1 px on the length). Skipped and rejected results are `{status}` in both versions. A v1 result never
# carries translation keys, and a v2 estimate never lacks them.
CA_V2_ESTIMATED = dict(CA_ESTIMATED, txB=-0.58, txR=0.06, tyB=-0.33, tyR=-0.04)
CA_V2_RADIAL = dict(CA_ESTIMATED, txB=0, txR=0, tyB=0, tyR=0)
CA_V2_RED_ONLY = {"c1B": 0, "c1R": 0.00031, "c3B": 0, "c3R": 0.00019, "status": "estimated", "txB": 0, "txR": 0.12, "tyB": 0, "tyR": -0.25}


def ca_operation(enabled=True, resolved=None, version=1, params=None):
    return {"id": "caAuto", "params": params if params is not None else {"enabled": enabled, "resolved": resolved}, "version": version}


def s17c_fixtures():
    def golden(name, enabled, resolved, with_lens=False, with_geometry=False, note="", version=1):
        operations = []
        if with_lens:
            operations.append(lens_profile_operation(LENS_PTLENS_PA))
            operations.append(lens_manual_operation(-20, 15, 50))
        if with_geometry:
            operations.append(G3_EXPOSURE)
        operations.append(ca_operation(enabled, resolved, version=version))
        if with_geometry:
            operations.append(perspective_operation(vertical=-24))
            operations.append(crop_operation(left=0.1, top=0.1, right=0.9, bottom=0.9, aspect="free", constrain=True))
        renders = bool(enabled and resolved is not None and resolved.get("status") == "estimated"
                       and any(resolved.get(k, 0) != 0 for k in ("c1R", "c3R", "c1B", "c3B", "txR", "tyR", "txB", "tyB")))
        return {"name": name, "bytes": g3_bytes(operations), "caAuto": {"enabled": enabled, "resolved": resolved, "version": version},
                "operation": json.dumps(ca_operation(enabled, resolved, version=version), sort_keys=True, separators=(",", ":")),
                "kinds": [o["id"] for o in operations], "pending": bool(enabled and resolved is None), "renders": renders, "note": note}

    recipes = [
        golden("pending", True, None, note="Remove Chromatic Aberration on (Lens Defaults at import); the estimate is made in Develop or at export"),
        golden("estimated", True, CA_ESTIMATED, note="the photo's estimate stored by its next commit; renders"),
        golden("estimated-off", False, CA_ESTIMATED, note="switched off after an estimate: the estimate is kept, nothing renders"),
        golden("estimated-zero", True, CA_ZERO, note="an estimate with nothing to remove (a corrected file): renders nothing"),
        golden("skipped", True, {"status": "skipped:lowEdges"}, note="too few strong edges: no correction, the reason is shown"),
        golden("rejected-bounds", True, {"status": "rejected:bounds"}),
        golden("rejected-residual", True, {"status": "rejected:residual"}, note="S17c status: the fit's residual RMS was too large"),
        golden("with-lens-and-geometry", True, CA_ESTIMATED, with_lens=True, with_geometry=True,
               note="canonical order: lensProfile, lensManual, exposure, caAuto, perspective, crop"),
        # ADR-131: version 2 (new operations since OP-CA-AUTO-1 v2; v1 recipes above keep their bytes and render).
        golden("v2-pending", True, None, version=2, note="v2: Remove Chromatic Aberration on, estimate pending (the v2 estimator)"),
        golden("v2-estimated", True, CA_V2_ESTIMATED, version=2, note="v2: radial terms and a translation per channel; renders"),
        golden("v2-estimated-radial-only", True, CA_V2_RADIAL, version=2, note="v2: a zero translation is still written"),
        golden("v2-estimated-red-only", True, CA_V2_RED_ONLY, version=2,
               note="v2: channels are accepted on their own; the blue channel stores 0 (not accepted or negligible)"),
        golden("v2-estimated-off", False, CA_V2_ESTIMATED, version=2, note="v2: switched off after an estimate; renders nothing"),
        golden("v2-skipped", True, {"status": "skipped:lowEdges"}, version=2, note="v2: too few content tiles"),
        golden("v2-rejected-residual", True, {"status": "rejected:residual"}, version=2,
               note="v2: the fit's RMS was too large, or the quadrant guard refused every scale"),
        golden("v2-with-lens-and-geometry", True, CA_V2_ESTIMATED, with_lens=True, with_geometry=True, version=2,
               note="v2: canonical order: lensProfile, lensManual, exposure, caAuto, perspective, crop"),
    ]
    seeds = {}

    def seed(name, operations, parser, graph=3, raw=None):
        codec = {"ok": "ok", "malformed": "integrity", "limitExceeded": "integrity", "unsupported": "unsupported"}[parser]
        data = raw if raw is not None else g3_bytes(operations, graph)
        seeds[f"s17c-{len(seeds) + 1:02d}-{name}.json"] = {"bytes": data, "parser": parser, "codec": codec}

    seed("pending", [ca_operation(True, None)], "ok")
    seed("estimated", [ca_operation(True, CA_ESTIMATED)], "ok")
    seed("estimated-off", [ca_operation(False, CA_ESTIMATED)], "ok")
    seed("skipped", [ca_operation(True, {"status": "skipped:lowEdges"})], "ok")
    seed("rejected-off", [ca_operation(False, {"status": "rejected:bounds"})], "ok")
    seed("with-lens-and-geometry", [lens_profile_operation(LENS_PTLENS_PA), G3_EXPOSURE, ca_operation(True, CA_ESTIMATED),
                                    perspective_operation(vertical=-24)], "ok")
    seed("storage-bound", [ca_operation(True, dict(CA_ESTIMATED, c1R=0.01, c3B=-0.01))], "ok")
    seed("off-without-estimate-invalid", [ca_operation(False, None)], "malformed")
    seed("unknown-status-invalid", [ca_operation(True, {"status": "guessed"})], "malformed")
    seed("estimated-missing-key-invalid", [ca_operation(True, {k: v for k, v in CA_ESTIMATED.items() if k != "c3B"})], "malformed")
    seed("estimated-extra-key-invalid", [ca_operation(True, dict(CA_ESTIMATED, arm="ringTiles"))], "malformed")
    seed("skipped-with-numbers-invalid", [ca_operation(True, {"c1R": 0.0001, "status": "skipped:lowEdges"})], "malformed")
    seed("coefficient-over-bound-invalid", [ca_operation(True, dict(CA_ESTIMATED, c1R=0.011))], "malformed")
    seed("coefficient-string-invalid", [ca_operation(True, dict(CA_ESTIMATED, c3R="0.0001"))], "malformed")
    seed("nan-literal-invalid", None, "malformed", raw=g3_bytes([ca_operation(True, CA_ESTIMATED)]).replace('"c1R":0.00031', '"c1R":NaN'))
    seed("number-overflow-invalid", None, "limitExceeded", raw=g3_bytes([ca_operation(True, CA_ESTIMATED)]).replace(
        '"c1B":-0.00029', '"c1B":-1e400'))
    seed("enabled-number-invalid", [ca_operation(params={"enabled": 1, "resolved": None})], "malformed")
    seed("resolved-array-invalid", [ca_operation(params={"enabled": True, "resolved": []})], "malformed")
    seed("params-extra-key-invalid", [ca_operation(params={"enabled": True, "resolved": None, "amount": 100})], "malformed")
    seed("params-missing-key-invalid", [ca_operation(params={"enabled": True})], "malformed")
    seed("caAuto-graph2-invalid", [ca_operation(True, None)], "malformed", graph=2)
    seed("caAuto-twice-invalid", [ca_operation(True, None), ca_operation(True, CA_ESTIMATED)], "malformed")
    seed("caAuto-after-perspective-invalid", [perspective_operation(vertical=-24), ca_operation(True, None)], "malformed")
    seed("lensManual-after-caAuto-invalid", [ca_operation(True, None), lens_manual_operation(10)], "malformed")
    # ADR-131 made version 2 decode: this seed (formerly caAuto-version-2-unsupported) now carries version 3.
    seed("caAuto-version-3-unsupported", [ca_operation(True, None, version=3)], "unsupported")
    # S17d made defringe available: the reserved kind is dehaze, before caAuto.
    seed("reserved-dehaze-then-caAuto", [g3_operation("dehaze", version=RESERVED_VERSION), ca_operation(True, None)], "unsupported")
    # ADR-131: `caAuto` version 2 (s17c-27…).
    seed("v2-pending", [ca_operation(True, None, version=2)], "ok")
    seed("v2-estimated", [ca_operation(True, CA_V2_ESTIMATED, version=2)], "ok")
    seed("v2-estimated-off", [ca_operation(False, CA_V2_ESTIMATED, version=2)], "ok")
    seed("v2-skipped", [ca_operation(True, {"status": "skipped:lowEdges"}, version=2)], "ok")
    seed("v2-translation-storage-bound", [ca_operation(True, dict(CA_V2_ESTIMATED, txR=4, tyB=-4), version=2)], "ok")
    seed("v2-with-lens-and-geometry", [lens_profile_operation(LENS_PTLENS_PA), G3_EXPOSURE, ca_operation(True, CA_V2_ESTIMATED, version=2),
                                       perspective_operation(vertical=-24)], "ok")
    seed("v2-estimated-without-translation-invalid", [ca_operation(True, CA_ESTIMATED, version=2)], "malformed")
    seed("v2-estimated-missing-tyB-invalid", [ca_operation(True, {k: v for k, v in CA_V2_ESTIMATED.items() if k != "tyB"}, version=2)],
         "malformed")
    seed("v1-estimated-with-translation-invalid", [ca_operation(True, CA_V2_ESTIMATED, version=1)], "malformed")
    seed("v2-translation-over-bound-invalid", [ca_operation(True, dict(CA_V2_ESTIMATED, txB=4.01), version=2)], "malformed")
    seed("v2-translation-string-invalid", [ca_operation(True, dict(CA_V2_ESTIMATED, tyR="0.1"), version=2)], "malformed")
    seed("v2-translation-nan-literal-invalid", None, "malformed",
         raw=g3_bytes([ca_operation(True, CA_V2_ESTIMATED, version=2)]).replace('"txR":0.06', '"txR":NaN'))
    seed("v2-skipped-with-translation-invalid", [ca_operation(True, {"status": "skipped:lowEdges", "txR": 0.1}, version=2)], "malformed")
    seed("v2-off-without-estimate-invalid", [ca_operation(False, None, version=2)], "malformed")
    seed("v2-extra-key-invalid", [ca_operation(True, dict(CA_V2_ESTIMATED, guardScale=1), version=2)], "malformed")
    return {"asset": ASSET, "statuses": ["estimated", "skipped:lowEdges", "rejected:bounds", "rejected:residual"], "storageBound": 0.01,
            "translationStorageBound": 4.0, "versions": [1, 2], "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


# ---------------------------------------------------------------------------------------------
# S17d: `defringe` v1 (OP-DEFRINGE-1, a candidate until experiment E-DF; S17 brief section 5):
# exactly `{greenAmount, greenHueHi, greenHueLo, purpleAmount, purpleHueHi, purpleHueLo}`, the two
# amounts integers in 0…20, the four hue endpoints integers in 0…100 with each colour's HueLo not
# above its HueHi; every field at its default (0, 30, 70, 0, 40, 60) is no operation. Canonical
# position: after crop, before postCropVignette. The node exists only when an amount is not 0.
DEFRINGE_DEFAULTS = {"greenAmount": 0, "greenHueHi": 60, "greenHueLo": 40, "purpleAmount": 0, "purpleHueHi": 70, "purpleHueLo": 30}


def defringe_operation(version=1, params=None, **changes):
    return {"id": "defringe", "params": params if params is not None else dict(DEFRINGE_DEFAULTS, **changes), "version": version}


def s17d_fixtures():
    def golden(name, before=(), after=(), note="", **changes):
        operation = defringe_operation(**changes)
        operations = list(before) + [operation] + list(after)
        values = operation["params"]
        return {"name": name, "bytes": g3_bytes(operations), "defringe": values,
                "operation": json.dumps(operation, sort_keys=True, separators=(",", ":")),
                "kinds": [o["id"] for o in operations], "renders": bool(values["purpleAmount"] or values["greenAmount"]), "note": note}

    recipes = [
        golden("purple-amount", purpleAmount=5, note="the brief's example: Purple Amount 5 at the default windows"),
        golden("green-amount", greenAmount=20),
        golden("both-amounts-moved-windows", purpleAmount=12, purpleHueLo=20, purpleHueHi=85, greenAmount=7, greenHueLo=10, greenHueHi=90),
        golden("window-only", purpleHueLo=42, purpleHueHi=62,
               note="a moved hue window with both amounts 0: stored (recipe identity is not render identity), no graph node (DF-1)"),
        golden("green-window-only", greenHueLo=0, greenHueHi=100),
        golden("equal-endpoints", purpleAmount=3, purpleHueLo=50, purpleHueHi=50, note="a window that is its two feathers only"),
        golden("range-ends", purpleAmount=20, purpleHueLo=0, purpleHueHi=100, greenAmount=20, greenHueLo=0, greenHueHi=100),
        golden("sampled", purpleAmount=5, purpleHueLo=42, purpleHueHi=62, note="what the fringe eyedropper writes for a hue of 302 degrees"),
        golden("with-geometry-and-effects", before=[G3_EXPOSURE, ca_operation(True, CA_ESTIMATED), perspective_operation(vertical=-24),
                                                     crop_operation(left=0.1, top=0.1, right=0.9, bottom=0.9, aspect="free", constrain=True)],
               after=[s15_vignette(amount=-30), s15_grain(amount=25)], purpleAmount=8,
               note="canonical order: exposure, caAuto, perspective, crop, defringe, postCropVignette, grain"),
    ]
    seeds = {}

    def seed(name, operations, parser, graph=3, raw=None):
        codec = {"ok": "ok", "malformed": "integrity", "limitExceeded": "integrity", "unsupported": "unsupported"}[parser]
        data = raw if raw is not None else g3_bytes(operations, graph)
        seeds[f"s17d-{len(seeds) + 1:02d}-{name}.json"] = {"bytes": data, "parser": parser, "codec": codec}

    seed("purple-amount", [defringe_operation(purpleAmount=5)], "ok")
    seed("green-amount-max", [defringe_operation(greenAmount=20)], "ok")
    seed("window-only", [defringe_operation(purpleHueLo=42, purpleHueHi=62)], "ok")
    seed("equal-endpoints", [defringe_operation(greenAmount=1, greenHueLo=55, greenHueHi=55)], "ok")
    seed("range-ends", [defringe_operation(purpleAmount=20, purpleHueLo=0, purpleHueHi=100, greenAmount=20, greenHueLo=0, greenHueHi=100)], "ok")
    seed("after-crop-before-effects", [crop_operation(left=0.1, top=0.1, right=0.9, bottom=0.9, aspect="free"), defringe_operation(purpleAmount=8),
                                       s15_vignette(amount=-30), s15_grain(amount=25)], "ok")
    seed("all-defaults-invalid", [defringe_operation()], "malformed")
    seed("amount-over-range-invalid", [defringe_operation(purpleAmount=21)], "malformed")
    seed("amount-negative-invalid", [defringe_operation(greenAmount=-1)], "malformed")
    seed("hue-over-range-invalid", [defringe_operation(purpleAmount=5, purpleHueHi=101)], "malformed")
    seed("hue-negative-invalid", [defringe_operation(greenAmount=5, greenHueLo=-1)], "malformed")
    seed("purple-window-inverted-invalid", [defringe_operation(purpleAmount=5, purpleHueLo=71)], "malformed")
    seed("green-window-inverted-invalid", [defringe_operation(greenAmount=5, greenHueLo=61)], "malformed")
    seed("amount-fraction-invalid", [defringe_operation(purpleAmount=2.5)], "malformed")
    seed("amount-string-invalid", [defringe_operation(purpleAmount="5")], "malformed")
    seed("amount-boolean-invalid", [defringe_operation(purpleAmount=True)], "malformed")
    seed("hue-null-invalid", [defringe_operation(purpleAmount=5, greenHueLo=None)], "malformed")
    seed("missing-key-invalid", [defringe_operation(params={k: v for k, v in dict(DEFRINGE_DEFAULTS, purpleAmount=5).items()
                                                            if k != "greenHueHi"})], "malformed")
    seed("extra-key-invalid", [defringe_operation(params=dict(DEFRINGE_DEFAULTS, purpleAmount=5, radius=3))], "malformed")
    seed("params-array-invalid", [defringe_operation(params=[5, 30, 70, 0, 40, 60])], "malformed")
    seed("params-number-invalid", [defringe_operation(params=5)], "malformed")
    seed("nan-literal-invalid", None, "malformed", raw=g3_bytes([defringe_operation(purpleAmount=5)]).replace('"purpleAmount":5', '"purpleAmount":NaN'))
    seed("number-overflow-invalid", None, "limitExceeded",
         raw=g3_bytes([defringe_operation(purpleAmount=5)]).replace('"purpleAmount":5', '"purpleAmount":1e400'))
    seed("defringe-graph2-invalid", [defringe_operation(purpleAmount=5)], "malformed", graph=2)
    seed("defringe-twice-invalid", [defringe_operation(purpleAmount=5), defringe_operation(greenAmount=5)], "malformed")
    seed("defringe-before-crop-invalid", [defringe_operation(purpleAmount=5), crop_operation(left=0.1, top=0.1, right=0.9, bottom=0.9,
                                                                                             aspect="free")], "malformed")
    seed("vignette-before-defringe-invalid", [s15_vignette(amount=-30), defringe_operation(purpleAmount=5)], "malformed")
    seed("defringe-version-2-unsupported", [defringe_operation(version=2, purpleAmount=5)], "unsupported")
    seed("reserved-dehaze-then-defringe", [g3_operation("dehaze", version=RESERVED_VERSION), defringe_operation(purpleAmount=5)], "unsupported")
    # Batch B1-J: the reserved kind is dehaze (S18a made the camera look available).
    seed("reserved-then-malformed-defringe", [g3_operation("dehaze", version=RESERVED_VERSION), defringe_operation(purpleAmount=21)], "malformed")
    return ({"asset": ASSET, "defaults": DEFRINGE_DEFAULTS, "amountRange": [0, 20], "hueRange": [0, 100], "recipes": recipes},
            {"asset": ASSET, "seeds": seeds})


# ---------------------------------------------------------------------------------------------
# ADR-140 (packet P1): `postCropVignette` version 2 (VG-1) and `toneCurve` version 2 (V5-PC) have version 1's
# parameters. The parser reads versions 1 and 2 and records the element's version; the catalog codec renders
# version 2 only with ToneProcessV3 on, so in the shipped build a version-2 recipe is "unsupported" (read) and
# refused (write). "codec" is the shipped outcome, "codecSwitchOn" the outcome with the switch on (tests set it
# task-locally). A version 3 is unsupported at the parser.
ADR140_VIGNETTE = {"amount": -9, "feather": 70, "highlights": 0, "midpoint": 42, "roundness": 0, "style": "highlightPriority"}
ADR140_CURVE_MASTER = [[0, 20], [64, 70], [192, 200], [255, 250]]


def adr140_vignette(version, **changes):
    return {"id": "postCropVignette", "params": dict(ADR140_VIGNETTE, **changes), "version": version}


def adr140_curve(version, **changes):
    operation = s11_curve(master=ADR140_CURVE_MASTER, **changes)
    operation["version"] = version
    return operation


def adr140_fixtures():
    recipes = []

    def recipe(name, operations, codec, codec_on, note=""):
        versions = {o["id"]: o["version"] for o in operations if o["id"] in ("postCropVignette", "toneCurve")}
        recipes.append({"name": name, "bytes": g3_bytes(operations), "versions": versions, "codec": codec,
                        "codecSwitchOn": codec_on, "note": note})

    recipe("vignette-v1", [adr140_vignette(1)], "ok", "ok", "version 1 re-encodes byte for byte in both states")
    recipe("curve-v1", [adr140_curve(1)], "ok", "ok", "version 1 re-encodes byte for byte in both states")
    recipe("vignette-v2", [adr140_vignette(2)], "unsupported", "ok", "the user's -9/42/70 at version 2")
    recipe("curve-v2", [adr140_curve(2)], "unsupported", "ok")
    recipe("both-v2", [G3_EXPOSURE, adr140_curve(2), adr140_vignette(2), s15_grain(amount=25)], "unsupported", "ok")
    recipe("mixed-curve-v1-vignette-v2", [adr140_curve(1), adr140_vignette(2)], "unsupported", "ok")
    recipe("mixed-curve-v2-vignette-v1", [adr140_curve(2), adr140_vignette(1)], "unsupported", "ok")
    recipe("vignette-v2-color-priority", [adr140_vignette(2, style="colorPriority")], "unsupported", "unsupported",
           "Styles 2/3 stay refused at every version (ADR-140 Q6)")
    seeds = {}

    def seed(name, operations, parser, codec, codec_on, graph=3):
        seeds[f"adr140-{1 + len(seeds):02d}-{name}.json"] = {"bytes": g3_bytes(operations, graph), "parser": parser, "codec": codec,
                                                             "codecSwitchOn": codec_on}

    seed("vignette-v2", [adr140_vignette(2)], "ok", "unsupported", "ok")
    seed("curve-v2", [adr140_curve(2)], "ok", "unsupported", "ok")
    seed("vignette-v3-unsupported", [adr140_vignette(3)], "unsupported", "unsupported", "unsupported")
    seed("curve-v3-unsupported", [adr140_curve(3)], "unsupported", "unsupported", "unsupported")
    seed("vignette-v2-alldefault-invalid", [{"id": "postCropVignette", "params": VIGNETTE_DEFAULT, "version": 2}], "malformed", "integrity",
         "integrity")
    seed("curve-v2-alldefault-invalid", [dict(s11_curve(), version=2)], "malformed", "integrity", "integrity")
    seed("vignette-v2-graph2-invalid", [adr140_vignette(2)], "malformed", "integrity", "integrity", graph=2)
    seed("vignette-v2-extra-key-invalid", [adr140_vignette(2, color=0)], "malformed", "integrity", "integrity")
    seed("curve-v2-one-knot-invalid", [adr140_curve(2, red=[[0, 0]])], "malformed", "integrity", "integrity")
    seed("vignette-v2-paint-overlay", [adr140_vignette(2, style="paintOverlay")], "ok", "unsupported", "unsupported")
    seed("both-v2-with-grain", [adr140_curve(2), adr140_vignette(2), s15_grain(amount=25)], "ok", "unsupported", "ok")
    seed("vignette-v2-after-grain-invalid", [s15_grain(amount=25), adr140_vignette(2)], "malformed", "integrity", "integrity")
    return {"asset": ASSET, "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


ADR144_TONE = {"blacks": -5, "contrast": 12, "highlights": -30, "shadows": 18, "whites": 9}
ADR144_PRESENCE = {"saturation": -3, "vibrance": 11}
ADR144_GRAIN = {"amount": 15, "roughness": 36, "seed": 0x54524731, "size": 18}


def adr144_tone(version, **changes):
    return {"id": "basicTone", "params": dict(ADR144_TONE, **changes), "version": version}


def adr144_presence(version, **changes):
    return {"id": "presence", "params": dict(ADR144_PRESENCE, **changes), "version": version}


def adr144_grain(version, **changes):
    return {"id": "grain", "params": dict(ADR144_GRAIN, **changes), "version": version}


def adr144_fixtures():
    """ADR-144 (process bump 2; PLAN §4): `presence` and `basicTone` versions 1 and 2 and `grain` versions 1, 4 and 5 have
    the same parameters. The parser reads every one of them in every state; the codec ("codec": ProcessBump2 off, the
    state this build ships until packet P5; "codecSwitchOn": on) refuses presence/basicTone 2 and grain 5 while the switch
    is off (unsupported on read, refused on write) and keeps the recorded version when it is on. Presence 3, basicTone 3
    and grain 6 are unsupported in both states."""
    recipes = []

    def recipe(name, operations, codec, codec_on, note=""):
        versions = {o["id"]: o["version"] for o in operations if o["id"] in ("presence", "basicTone", "grain")}
        recipes.append({"name": name, "bytes": g3_bytes(operations), "versions": versions, "codec": codec,
                        "codecSwitchOn": codec_on, "note": note})

    recipe("presence-v1", [adr144_presence(1)], "ok", "ok", "version 1 re-encodes byte for byte in both states")
    recipe("basicTone-v1", [adr144_tone(1)], "ok", "ok", "version 1 re-encodes byte for byte in both states")
    recipe("grain-v1", [s15_grain(amount=25)], "ok", "ok", "S15's version 1 (variant-derived seed) is kept")
    recipe("grain-v4", [adr144_grain(4)], "ok", "ok", "ADR-103's version 4 is kept")
    recipe("presence-v2", [adr144_presence(2)], "unsupported", "ok")
    recipe("presence-v2-negative-vibrance", [adr144_presence(2, vibrance=-20, saturation=10)], "unsupported", "ok",
           "version 2 with Vibrance <= 0 is version 1's maths, but the recorded version is still 2")
    recipe("basicTone-v2", [adr144_tone(2)], "unsupported", "ok")
    recipe("basicTone-v2-contrast-only", [adr144_tone(2, blacks=0, highlights=0, shadows=0, whites=0)], "unsupported", "ok",
           "a sidecar with only Contrast2012 creates a version-2 operation (one operation, one version)")
    recipe("grain-v5", [adr144_grain(5)], "unsupported", "ok")
    recipe("all-v2", [G3_EXPOSURE, adr144_tone(2), adr144_presence(2), adr140_curve(2), adr140_vignette(2), adr144_grain(5)], "unsupported", "ok",
           "the combined recipe: every process-bump operation at its current version")
    recipe("mixed-tone-v1-presence-v2", [adr144_tone(1), adr144_presence(2)], "unsupported", "ok")
    recipe("mixed-tone-v2-presence-v1-grain-v4", [adr144_tone(2), adr144_presence(1), adr144_grain(4)], "unsupported", "ok")
    recipe("all-v1", [G3_EXPOSURE, adr144_tone(1), adr144_presence(1), adr140_curve(1), adr140_vignette(1), s15_grain(amount=25)], "ok", "ok",
           "a pre-bump recipe: renders and re-encodes unchanged in both states")
    seeds = {}

    def seed(name, operations, parser, codec, codec_on, graph=3):
        seeds[f"adr144-{1 + len(seeds):02d}-{name}.json"] = {"bytes": g3_bytes(operations, graph), "parser": parser, "codec": codec,
                                                             "codecSwitchOn": codec_on}

    seed("presence-v2", [adr144_presence(2)], "ok", "unsupported", "ok")
    seed("basicTone-v2", [adr144_tone(2)], "ok", "unsupported", "ok")
    seed("grain-v5", [adr144_grain(5)], "ok", "unsupported", "ok")
    seed("presence-v3-unsupported", [adr144_presence(3)], "unsupported", "unsupported", "unsupported")
    seed("basicTone-v3-unsupported", [adr144_tone(3)], "unsupported", "unsupported", "unsupported")
    seed("grain-v6-unsupported", [adr144_grain(6)], "unsupported", "unsupported", "unsupported")
    seed("presence-v2-allzero-invalid", [adr144_presence(2, saturation=0, vibrance=0)], "malformed", "integrity", "integrity")
    seed("basicTone-v2-allzero-invalid", [adr144_tone(2, blacks=0, contrast=0, highlights=0, shadows=0, whites=0)], "malformed", "integrity",
         "integrity")
    seed("basicTone-v2-graph2", [adr144_tone(2)], "ok", "unsupported", "ok", graph=2)
    seed("presence-v2-graph2-invalid", [adr144_presence(2)], "malformed", "integrity", "integrity", graph=2)
    seed("basicTone-v2-range-invalid", [adr144_tone(2, whites=101)], "malformed", "integrity", "integrity")
    seed("presence-v2-extra-key-invalid", [adr144_presence(2, hue=0)], "malformed", "integrity", "integrity")
    seed("grain-v5-seed-range-invalid", [adr144_grain(5, seed=4294967296)], "malformed", "integrity", "integrity")
    seed("grain-v5-before-vignette-invalid", [adr144_grain(5), adr140_vignette(2)], "malformed", "integrity", "integrity")
    seed("all-v2-with-curve-v1", [adr144_tone(2), adr144_presence(2), adr140_curve(1), adr140_vignette(2), adr144_grain(5)], "ok", "unsupported",
         "ok")
    seed("presence-v3-after-basicTone-v2", [adr144_tone(2), adr144_presence(3)], "unsupported", "unsupported", "unsupported")
    return {"asset": ASSET, "recipes": recipes}, {"asset": ASSET, "seeds": seeds}


def main():
    fixtures = [
        golden("baseline-v1", 1, pinned=False, note="the S03 import baseline (As Shot: no whiteBalance operation); never rewritten"),
        golden("exposure-v1-pinned", 1, hundredths=37, note="an S05-era edit: graph 1, renders bit-identically under graph v2"),
        golden("exposure-v2", 2, hundredths=37, note="an exposure edit written by this build"),
        golden("exposure-back-to-zero-v2", 2, note="an edit that returned every value to identity: pinned, graph 2, no operations"),
        golden("tone-contrast-v2", 2, contrast=24, note="one field; the other four are written as 0"),
        golden("tone-whites-blacks-v2", 2, whites=9, blacks=-5),
        golden("tone-extremes-v2", 2, contrast=-100, whites=100, blacks=-100),
        golden("exposure-tone-v2", 2, hundredths=-150, contrast=12, whites=9, blacks=-5,
               note="canonical order: exposure, then basicTone"),
        golden("auto-tone-v2", 2, hundredths=270, whites=100, blacks=-37, note="what an Auto Tone revision looks like"),
        golden("tone-all-five-v2", 2, contrast=12, highlights=-30, shadows=18, whites=9, blacks=-5,
               note="all five fields (operator sheet 0.6); Highlights and Shadows render since S09b"),
        golden("tone-highlights-only-v2", 2, highlights=1),
        golden("tone-shadows-only-v2", 2, shadows=-100),
    ]
    with open(os.path.join(HERE, "s09-golden.json"), "w", encoding="utf-8") as handle:
        json.dump({"asset": ASSET, "fixtures": fixtures}, handle, indent=1, sort_keys=True)
        handle.write("\n")

    # parser: the strict PhotoParsers outcome; codec: the catalog codec's outcome at read.
    seeds = {
        "05-graph2-exposure.json": {"parser": "ok", "codec": "ok"},
        "06-graph2-tone.json": {"parser": "ok", "codec": "ok"},
        "07-graph2-exposure-tone.json": {"parser": "ok", "codec": "ok"},
        "08-graph2-tone-reserved.json": {"parser": "ok", "codec": "ok"},
        "09-graph2-empty.json": {"parser": "ok", "codec": "ok"},
        "10-graph1-tone-invalid.json": {"parser": "malformed", "codec": "integrity"},
        "11-graph2-order-invalid.json": {"parser": "malformed", "codec": "integrity"},
        # S08 made whiteBalance available: the seed keeps its number and now decodes.
        "12-graph2-whitebalance.json": {"parser": "ok", "codec": "ok"},
        "13-graph2-tone-allzero-invalid.json": {"parser": "malformed", "codec": "integrity"},
        "14-graph2-tone-fraction-invalid.json": {"parser": "malformed", "codec": "integrity"},
        "15-graph2-tone-range-invalid.json": {"parser": "malformed", "codec": "integrity"},
        "16-graph2-tone-twice-invalid.json": {"parser": "malformed", "codec": "integrity"},
        "17-graph2-tone-missing-key-invalid.json": {"parser": "malformed", "codec": "integrity"},
        "18-graph4-unsupported.json": {"parser": "unsupported", "codec": "unsupported"},
    }
    with open(os.path.join(HERE, "s09-seed-expect.json"), "w", encoding="utf-8") as handle:
        json.dump({"asset": ASSET, "seeds": seeds}, handle, indent=1, sort_keys=True)
        handle.write("\n")
    print(f"wrote {len(fixtures)} golden recipes and {len(seeds)} seed expectations")

    g3_golden, g3_seeds = g3_fixtures()
    for name, content in (("g3-golden.json", g3_golden), ("g3-seed-expect.json", g3_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(g3_golden['reserved'])} reserved-kind samples, {len(g3_golden['recipes'])} graph-3 recipes "
          f"and {len(g3_seeds['seeds'])} G3 seeds")

    s08_golden, s08_seeds = s08_fixtures()
    for name, content in (("s08-golden.json", s08_golden), ("s08-seed-expect.json", s08_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s08_golden['fixtures'])} S08 golden recipes and {len(s08_seeds['seeds'])} S08 seeds")

    s13_golden, s13_seeds = s13_fixtures()
    for name, content in (("s13-golden.json", s13_golden), ("s13-seed-expect.json", s13_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s13_golden['fixtures'])} S13 golden recipes and {len(s13_seeds['seeds'])} S13 seeds")

    s14_golden, s14_seeds = s14_fixtures()
    for name, content in (("s14-golden.json", s14_golden), ("s14-seed-expect.json", s14_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s14_golden['fixtures'])} S14 golden recipes and {len(s14_seeds['seeds'])} S14 seeds")

    s10_golden, s10_seeds = s10_fixtures()
    for name, content in (("s10-golden.json", s10_golden), ("s10-seed-expect.json", s10_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s10_golden['recipes'])} S10 golden recipes and {len(s10_seeds['seeds'])} S10 seeds")

    s11_golden, s11_seeds = s11_fixtures()
    for name, content in (("s11-golden.json", s11_golden), ("s11-seed-expect.json", s11_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s11_golden['recipes'])} S11 golden recipes and {len(s11_seeds['seeds'])} S11 seeds")

    s12_golden, s12_seeds = s12_fixtures()
    for name, content in (("s12-golden.json", s12_golden), ("s12-seed-expect.json", s12_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s12_golden['recipes'])} S12 golden recipes and {len(s12_seeds['seeds'])} S12 seeds")

    s15_golden, s15_seeds = s15_fixtures()
    for name, content in (("s15-golden.json", s15_golden), ("s15-seed-expect.json", s15_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s15_golden['recipes'])} S15 golden recipes and {len(s15_seeds['seeds'])} S15 seeds")

    s16_golden, s16_seeds = s16_fixtures()
    for name, content in (("s16-golden.json", s16_golden), ("s16-seed-expect.json", s16_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s16_golden['recipes'])} crop recipes and {len(s16_seeds['seeds'])} crop seeds")

    s16b_golden, s16b_seeds = s16b_fixtures()
    for name, content in (("s16b-golden.json", s16b_golden), ("s16b-seed-expect.json", s16b_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s16b_golden['recipes'])} perspective recipes and {len(s16b_seeds['seeds'])} perspective seeds")

    s17b_golden, s17b_seeds = s17b_fixtures()
    for name, content in (("s17b-golden.json", s17b_golden), ("s17b-seed-expect.json", s17b_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s17b_golden['recipes'])} lens recipes and {len(s17b_seeds['seeds'])} lens seeds")

    s17c_golden, s17c_seeds = s17c_fixtures()
    for name, content in (("s17c-golden.json", s17c_golden), ("s17c-seed-expect.json", s17c_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s17c_golden['recipes'])} caAuto recipes and {len(s17c_seeds['seeds'])} caAuto seeds")

    s17d_golden, s17d_seeds = s17d_fixtures()
    for name, content in (("s17d-golden.json", s17d_golden), ("s17d-seed-expect.json", s17d_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(s17d_golden['recipes'])} defringe recipes and {len(s17d_seeds['seeds'])} defringe seeds")

    adr140_golden, adr140_seeds = adr140_fixtures()
    for name, content in (("adr140-golden.json", adr140_golden), ("adr140-seed-expect.json", adr140_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(adr140_golden['recipes'])} ADR-140 recipes and {len(adr140_seeds['seeds'])} ADR-140 seeds")

    adr144_golden, adr144_seeds = adr144_fixtures()
    for name, content in (("adr144-golden.json", adr144_golden), ("adr144-seed-expect.json", adr144_seeds)):
        with open(os.path.join(HERE, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=1, sort_keys=True)
            handle.write("\n")
    print(f"wrote {len(adr144_golden['recipes'])} ADR-144 recipes and {len(adr144_seeds['seeds'])} ADR-144 seeds")


if __name__ == "__main__":
    main()
