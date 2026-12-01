"""S05 checks of the independent catalog verifier (V32–V41, V43). Standard library only.

Imported by verify_catalog.py for schema-3 and later packages (S05a: schema 4 adds the
`metadata` history action and the `metadata.set` / `batch.undo` / `batch.redo` command kinds;
their own checks V44–V50 are catalog_metadata_checks.py). Everything here is derived from the
catalog bytes and the package's files, read-only; nothing trusts an app status. The recipe
parser below is an independent Python implementation of recipe schema 1 (S05 brief section
4.4), not a port of the Swift decoder: it shares only the specification.
"""

import catalog_sidecar_checks
import catalog_lightroom_checks
import catalog_versions
import hashlib
import json
import math
import os
import re
import struct
import uuid

RECIPE_KEYS = {"acceptedArtifacts", "graphVersion", "maskRoots", "operations", "profileDependencies", "providerConfig",
               "schemaVersion", "sourceAssetID"}
IMPORT_KINDS = {"import.start", "import.registerAsset", "import.cancel", "import.reconcile", "import.resume", "import.retryFailed"}
S05_KINDS = {"edit.exposure", "edit.undo", "edit.redo", "edit.recover", "edit.discardCheckpoint", "snapshot.create",
             "snapshot.apply", "snapshot.delete", "edit.artifacts"}
# S09 (C-22): one Basic tone field per gesture, and Auto Tone (exposure plus tone in one revision).
# No schema change: the operations live in the recipe bytes.
S09_KINDS = {"edit.tone", "edit.autoTone"}
# S16: one crop session, a quarter turn, a flip or Reset Crop: one revision each. No schema change.
S16_KINDS = {"edit.geometry"}
# S08: the white balance (a row gesture or reset, the picker, "As Shot"; Auto when it ships). No
# schema change: the operation lives in the recipe bytes.
S08_KINDS = {"edit.whiteBalance"}
# S13: one sharpening field (edit.detail) or one noise-reduction field (edit.noise) per gesture. No
# schema change: the operations live in the recipe bytes.
S13_KINDS = {"edit.detail", "edit.noise"}
# S14: one Clarity or Texture field (edit.detailBand) per gesture. ADR-130: one Dehaze amount (edit.dehaze) per
# gesture (dehaze v1, approximate — not matching Lightroom). No schema change: the operations live in the recipe bytes.
S14_KINDS = {"edit.detailBand", "edit.dehaze"}
# S10 (C-38): one Presence field, the color mixer (one band, a field reset or a targeted drag) and
# the treatment toggle. No schema change: the operations live in the recipe bytes.
S10_KINDS = {"edit.presence", "edit.mixer", "edit.treatment"}
# S15 (C-38): one post-crop vignette field, one grain field (the first one also stores the seed). No
# schema change: the operations live in the recipe bytes.
S15_KINDS = {"edit.vignette", "edit.grain"}
# S12 (C-38): one color grading field per gesture. No schema change: the operation lives in the recipe bytes.
S12_KINDS = {"edit.grade"}
# S11 (C-38): the tone curve (one point curve's knot list, one parametric field, or a targeted drag
# on the master curve). No schema change: the operation lives in the recipe bytes.
S11_KINDS = {"edit.curve"}
# S22a: a develop preset applied to one photo is one new revision, like an exposure edit. The
# kind needs no schema change (commands.kind is free text), so it is known at every schema.
S22A_KINDS = {"develop.applyPreset"}
# INT-2 (orchestrator decision 2026-10-03, rehearsal item 9): the Develop edit kinds — one photo, one
# gesture or command, one revision, one `edit` history event — exactly Swift's
# `EditCommandKind.developEdits`. `develop.applyPreset` is one of them although its token starts with
# `develop.`: no check may classify a kind by that prefix (the develop *batch* kinds are listed below).
# S17b: one Lens Corrections edit (Enable Profile Corrections, an assignment, an amount or a Manual control) is one
# `edit.lens` revision; Apply Lens Defaults / Rules and Update Lens Corrections are develop batches (schema ≥ 4) whose
# chunks make one `edit` revision per applied item, like S20a's. No schema change: the operations live in the recipe.
# Their own checks are V170–V174 (catalog_lens_checks.py).
S17B_KINDS = {"edit.lens"}
# Batch B1-H (ADR-083 item 3): after an import the lens defaults are the lens part of the one import-defaults step,
# `develop.importDefaults` ("Import Defaults"); S18b adds its camera part to the same batch.
S17B_BATCH_KINDS = {"develop.lensDefaults", "develop.lensUpdate", "develop.importDefaults"}
# S18a/S18b (batch B1-J): the camera profile (`cameraLook` v1: a reference to one look by id, version and SHA-256). The
# Profile menu makes one `edit.cameraLook` revision; the camera part of the import-defaults step is in the one
# `develop.importDefaults` batch above, and Apply Camera Default to Selected is `develop.cameraDefaults` (ADR-083 item 3).
# Their own checks are V180–V185 (catalog_look_checks.py).
S18_KINDS = {"edit.cameraLook"}
S18_BATCH_KINDS = {"develop.cameraDefaults"}
LOOK_ID = re.compile(r"^[a-z0-9.-]{1,64}$")
DEVELOP_EDIT_KINDS = {"edit.exposure"} | S09_KINDS | S08_KINDS | S13_KINDS | S14_KINDS | S10_KINDS | S11_KINDS | S12_KINDS \
    | S15_KINDS | S16_KINDS | S22A_KINDS | S17B_KINDS | S18_KINDS
REVISION_KINDS = {"edit.recover", "snapshot.apply", "edit.artifacts"} | DEVELOP_EDIT_KINDS
TONE_FIELDS = ("contrast", "highlights", "shadows", "whites", "blacks")
# S08 (whiteBalance v1; S08/S09 operator sheet 0.6, ADR-046 item 1), written from the specification.
WB_KEYS = {"mode", "temperature", "tint"}
WB_MODES = ("custom", "auto")
WB_TEMPERATURE = (2000, 50000)
WB_TINT = (-150, 150)
# The `change` of an edit.whiteBalance intent and the history label it must carry.
WB_CHANGE_LABELS = {"temperature": "Temperature", "tint": "Tint", "picker": "White Balance (picker)",
                    "auto": "Auto White Balance", "asShot": "White Balance: As Shot"}
# S13 (sharpen v1 and noiseReduction v1; S10-S15 operator sheets 0.10, ADR-053 item 1, ADR-058 items 1
# and 3, ADR-060 item 2), written from the specification: field -> (minimum, maximum, default).
SHARPEN_FIELDS = {"amount": (0, 150, 0), "radiusTenths": (5, 30, 10), "detail": (0, 100, 25), "masking": (0, 100, 0)}
NOISE_FIELDS = {"luminance": (0, 100, 0), "luminanceDetail": (0, 100, 50), "luminanceContrast": (0, 100, 0),
                "color": (0, 100, 25), "colorDetail": (0, 100, 50), "colorSmoothness": (0, 100, 50)}
# Fields of noiseReduction v1 with no method in the app under test: a stored recipe keeps their default.
NOISE_RESERVED_FIELDS = ("luminanceDetail", "colorDetail", "colorSmoothness")
# The provider decoders Luminance noise reduction is enabled for (ADR-060 item 2).
NOISE_LUMINANCE_DECODERS = ("8",)
# S14 (detailBand v1; S10-S15 operator sheets 0.10), written from the specification: field -> (minimum,
# maximum, default), and the history label of a gesture on it.
DETAIL_BAND_FIELDS = {"clarity": (-100, 100, 0), "texture": (-100, 100, 0)}
DETAIL_BAND_LABELS = {"clarity": "Clarity", "texture": "Texture"}
# ADR-095.3: the detailBand versions a stored recipe may record (1: OP-DETAIL-BAND-1, 2: OP-DETAIL-BAND-2). Version 2 only
# while the app's DetailBandV2Switch is on (PhotoParsers/Recipes/DetailBandV2Switch.swift; off since the merge into main,
# 2026-11-15). This mirror is checked against the Swift source by S14RecipeDecoderTests.
DETAIL_BAND_V2_ENABLED = False
DETAIL_BAND_VERSIONS = (1, 2) if DETAIL_BAND_V2_ENABLED else (1,)
# ADR-130: `dehaze` v1, written from the specification: exactly {amount}, an integer within ±100, never 0 (0 is no
# operation); the only version the app under test renders.
DEHAZE_RANGE = (-100, 100)
DEHAZE_VERSIONS = (1,)
SHARPEN_LABELS = {"amount": "Sharpening Amount", "radiusTenths": "Sharpening Radius", "detail": "Sharpening Detail",
                  "masking": "Sharpening Masking"}
NOISE_LABELS = {"luminance": "Luminance Noise Reduction", "luminanceDetail": "Luminance Noise Reduction Detail",
                "luminanceContrast": "Luminance Noise Reduction Contrast", "color": "Color Noise Reduction",
                "colorDetail": "Color Noise Reduction Detail", "colorSmoothness": "Color Noise Reduction Smoothness"}
# S10: presence v1 and colorMixer v1 (S10-S15 operator sheets 0.10), written here from the sheets.
PRESENCE_FIELDS = ("saturation", "vibrance")
MIXER_FIELDS = ("hue", "saturation", "luminance", "gray")
MIXER_MODES = ("color", "grayscale")
MIXER_BANDS = ("red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta")
BAND_LABELS = {"red": "Red", "orange": "Orange", "yellow": "Yellow", "green": "Green", "aqua": "Aqua", "blue": "Blue",
               "purple": "Purple", "magenta": "Magenta"}
MIXER_FIELD_LABELS = {"hue": "Hue", "saturation": "Saturation", "luminance": "Luminance", "gray": "B&W Mix"}
PRESENCE_LABELS = {"saturation": "Saturation", "vibrance": "Vibrance"}
TREATMENT_LABELS = {"color": "Treatment: Color", "grayscale": "Treatment: Black & White"}
# S11: toneCurve v1 (S10-S15 operator sheets 0.10, 2.1, 2.2), written here from the sheets.
CURVE_KINDS = ("master", "red", "green", "blue")
CURVE_REGIONS = ("shadows", "darks", "lights", "highlights")
CURVE_SPLIT_FIELDS = ("shadowSplit", "midtoneSplit", "highlightSplit")
CURVE_DEFAULT_SPLITS = [25, 50, 75]
CURVE_SPLIT_GAP = 5     # the editor keeps two splits at least this far apart
CURVE_IDENTITY = [[0, 0], [255, 255]]
CURVE_MAX_KNOTS = 64
CURVE_LABELS = {"master": "Tone Curve", "red": "Red Channel Curve", "green": "Green Channel Curve", "blue": "Blue Channel Curve"}
CURVE_FIELD_LABELS = {"shadows": "Curve Shadows", "darks": "Curve Darks", "lights": "Curve Lights", "highlights": "Curve Highlights",
                      "shadowSplit": "Curve Shadow Split", "midtoneSplit": "Curve Midtone Split",
                      "highlightSplit": "Curve Highlight Split"}
CURVE_TARGETED_LABEL = "Tone Curve (targeted)"
# S12: colorGrade v1 (S10-S15 operator sheets 0.10 and 3; ADR-053 item 2: Blending 50 by default), written here from the sheets.
GRADE_RANGES = ("shadows", "midtones", "highlights", "global")
GRADE_LIMITS_RANGE = {"hue": (0, 359), "sat": (0, 100), "lum": (-100, 100)}
GRADE_DEFAULT_BLENDING = 50
GRADE_RANGE_LABELS = {"shadows": "Shadows", "midtones": "Midtones", "highlights": "Highlights", "global": "Global"}
GRADE_COMPONENT_LABELS = {"hue": "Hue", "sat": "Saturation", "lum": "Luminance"}
GRADE_FIELD_LABELS = {"balance": "Color Grading Balance", "blending": "Color Grading Blending"}
# S15: postCropVignette v1 and grain v1 (S10-S15 operator sheets 0.10, 6.1, 6.2), written here from the sheets:
# field -> (minimum, maximum, default).
VIGNETTE_FIELDS = {"amount": (-100, 100, 0), "midpoint": (0, 100, 50), "roundness": (-100, 100, 0), "feather": (0, 100, 50),
                   "highlights": (0, 100, 0)}
VIGNETTE_STYLES = ("highlightPriority", "colorPriority", "paintOverlay")
GRAIN_FIELDS = {"amount": (0, 100, 0), "size": (0, 100, 25), "roughness": (0, 100, 50)}
# ADR-103: the grain versions a stored recipe may record, and the one seed every version-4 operation stores ("TRG1").
# ADR-144 (process bump 2): grain version 5 (G12) keeps the same fixed seed (research/process-and-gate.md §0), so the
# fixed-seed rule holds for versions 4 and 5. GRAIN_VERSIONS and GRAIN_CURRENT_VERSION follow the ProcessBump2 mirror
# below (configure_process_bump2).
GRAIN_VERSIONS = (1, 4)
GRAIN_CURRENT_VERSION = 4
GRAIN_FIXED_SEED_VERSIONS = (4, 5)
FIXED_GRAIN_SEED = 0x54524731
# ADR-140 (process bump 1; ADR-120 items 5 and 9; P5v, written from the plan's §6 and the ADR, not from the Swift code):
# the operations that carry a tone-process version, the versions a stored recipe may record, the version a newly
# created operation records once the switch is on, and the legacy version every existing operation keeps until
# Update to Current Process. The parameters are the same at every version (PLAN 6.1: "Params keys are unchanged").
# ADR-144 (process bump 2; PLAN §4) adds `presence` (vibrance v2) and `basicTone` (10-WB Whites/Blacks) at versions 1
# and 2, with the same parameters, while its switch is on (configure_process_bump2). With it off, basicTone and
# presence stay version 1 only, exactly as before ADR-144.
TONE_PROCESS_VERSIONS = {"postCropVignette": (1, 2), "toneCurve": (1, 2)}
TONE_PROCESS_CURRENT = {"postCropVignette": 2, "toneCurve": 2}
TONE_PROCESS_LEGACY = 1
# ADR-144 P5v (PLAN §4, research/process-and-gate.md §1.3/§1.9/§1.11; written from the plan, not from the Swift code):
# the verifier's mirror of `PhotoDomain/Develop/ProcessBump2.swift` `shipped` (as DETAIL_BAND_V2_ENABLED mirrors
# DetailBandV2Switch). P5 flips this line together with the Swift switch. The environment variable
# TR_VERIFIER_PROCESS_BUMP2 (1/0) overrides it for one run (the self-checks exercise both states). It gates:
#   - the versions a stored recipe may record: presence and basicTone {1} -> {1, 2}, grain {1, 4} -> {1, 4, 5};
#   - the current versions: presence/basicTone 2, grain 5 (Update to Current Process targets them; new operations
#     record them);
#   - grain joins the K/U/C/S version rules of tone_version_problems (V-A140-1) with the bump on;
#   - the current-process token (the develop batch's `source.provider` of Update to Current Process).
PROCESS_BUMP2_SHIPPED = True
PROCESS_BUMP2_ENV = "TR_VERIFIER_PROCESS_BUMP2"
PROCESS_BUMP2_ENABLED = False
PROCESS_BUMP2_OPERATIONS = ("presence", "basicTone")
# ADR-131 item 3 / ORACLE-V2-SPEC C4: the current process's source provider token (the develop batch's `source.provider`).
# ADR-140 P5: the tone process ships (ToneProcessV3), so the token names the vignette and curve versions too. ADR-144
# (PLAN §4 "CurrentProcess identifier"): with ProcessBump2 on, grain5 and the presence/basicTone versions.
CURRENT_PROCESS_TOKEN_BUMP1 = "process/embeddedLens2/grain4/caAuto2/vignette2/toneCurve2"
CURRENT_PROCESS_TOKEN_BUMP2 = "process/embeddedLens2/grain5/caAuto2/vignette2/toneCurve2/presence2/basicTone2"
CURRENT_PROCESS_TOKEN = CURRENT_PROCESS_TOKEN_BUMP1
# Callbacks other verifier modules register (preset_field_oracle: its BETA1 capability versions) so that one switch
# moves every mirror together.
PROCESS_BUMP2_LISTENERS = []


def process_bump2_requested():
    """The ProcessBump2 state this run verifies: TR_VERIFIER_PROCESS_BUMP2=1/0 when set, else the shipped mirror."""
    value = os.environ.get(PROCESS_BUMP2_ENV, "").strip().lower()
    if value in ("1", "on", "true", "yes"):
        return True
    if value in ("0", "off", "false", "no"):
        return False
    return PROCESS_BUMP2_SHIPPED


def configure_process_bump2(enabled):
    """Set every ADR-144 mirror to the switched-on (True) or switched-off (False) state. Tables are updated in place, so a
    module that imported a dict by name (TONE_PROCESS_VERSIONS, preset_field_oracle.BETA1) sees the same state."""
    global PROCESS_BUMP2_ENABLED, GRAIN_VERSIONS, GRAIN_CURRENT_VERSION, CURRENT_PROCESS_TOKEN
    PROCESS_BUMP2_ENABLED = bool(enabled)
    GRAIN_VERSIONS = (1, 4, 5) if enabled else (1, 4)
    GRAIN_CURRENT_VERSION = 5 if enabled else 4
    CURRENT_PROCESS_TOKEN = CURRENT_PROCESS_TOKEN_BUMP2 if enabled else CURRENT_PROCESS_TOKEN_BUMP1
    for name in PROCESS_BUMP2_OPERATIONS:
        if enabled:
            TONE_PROCESS_VERSIONS[name] = (1, 2)
            TONE_PROCESS_CURRENT[name] = 2
        else:
            TONE_PROCESS_VERSIONS.pop(name, None)
            TONE_PROCESS_CURRENT.pop(name, None)
    for listener in PROCESS_BUMP2_LISTENERS:
        listener(PROCESS_BUMP2_ENABLED)


def version_rule_operations():
    """{operation id: (allowed versions, current version)} of the operations under the K/U/C/S version rules
    (tone_version_problems): the tone-process operations, and grain while ProcessBump2 is on."""
    out = {name: (versions, TONE_PROCESS_CURRENT[name]) for name, versions in TONE_PROCESS_VERSIONS.items()}
    if PROCESS_BUMP2_ENABLED:
        out["grain"] = (GRAIN_VERSIONS, GRAIN_CURRENT_VERSION)
    return out


configure_process_bump2(process_bump2_requested())
VIGNETTE_LABELS = {"amount": "Vignette Amount", "midpoint": "Vignette Midpoint", "roundness": "Vignette Roundness",
                   "feather": "Vignette Feather", "highlights": "Vignette Highlights"}
GRAIN_LABELS = {"amount": "Grain Amount", "size": "Grain Size", "roughness": "Grain Roughness"}
# Graph v3 (G3; S10-S15 operator sheets 0.7/0.10 amended by C16-1 and C17-1): every declared
# operation in the canonical recipe array order, with the first graph version that may carry it.
# Written here by hand from the specification, independently of the app's tables.
GRAPH_OPERATIONS = (
    ("whiteBalance", 2), ("noiseReduction", 3), ("lensProfile", 3), ("lensManual", 3), ("cameraLook", 3), ("exposure", 1),
    ("dehaze", 3), ("detailBand", 3), ("basicTone", 2), ("presence", 3), ("toneCurve", 3), ("colorMixer", 3),
    ("colorGrade", 3), ("sharpen", 3), ("caAuto", 3), ("perspective", 3), ("crop", 3), ("defringe", 3),
    ("postCropVignette", 3), ("grain", 3),
)
GRAPH_ORDER = {name: index for index, (name, _) in enumerate(GRAPH_OPERATIONS)}
GRAPH_SINCE = dict(GRAPH_OPERATIONS)
GRAPH_VERSIONS = (1, 2, 3)
# The operations the app under test can render, so the only ones a stored recipe may carry
# (V77). A slice that fills a slot adds its id here together with its parser below.
AVAILABLE_OPERATIONS = {"whiteBalance", "noiseReduction", "exposure", "detailBand", "basicTone", "sharpen", "presence", "toneCurve",
                        "colorMixer", "colorGrade", "postCropVignette", "grain", "crop", "perspective", "lensProfile", "lensManual",
                        "caAuto", "cameraLook", "defringe", "dehaze"}
# S17d: `defringe` v1 (OP-DEFRINGE-1, a candidate until E-DF; S17 brief section 5): exactly the six integers below, each
# within its range, each colour's HueLo not above its HueHi; every field at its default is no operation.
DEFRINGE_FIELDS = {"purpleAmount": (0, 20, 0), "purpleHueLo": (0, 100, 30), "purpleHueHi": (0, 100, 70),
                   "greenAmount": (0, 20, 0), "greenHueLo": (0, 100, 40), "greenHueHi": (0, 100, 60)}
DEFRINGE_DEFAULT = {field: default for field, (_, _, default) in DEFRINGE_FIELDS.items()}
# S17c: `caAuto` v1 (and, ADR-131 item 3, v2 below) (OP-CA-AUTO-1; S17 brief section 5 and the S17c encoding documented with the strict parser): exactly
# {enabled, resolved}; resolved null (pending), {c1B, c1R, c3B, c3R, status: "estimated"} with finite numbers within
# ±0.01 (the storage bound), or {status} of a skipped or rejected estimate; off with nothing stored is no operation.
CA_AUTO_STATUSES = {"estimated", "skipped:lowEdges", "rejected:bounds", "rejected:residual"}
CA_AUTO_BOUND = 0.01
# ADR-131 item 3 (OP-CA-AUTO-1 v2; ORACLE-V2-SPEC section A): `caAuto` op versions 1 and 2. Version 2's estimated result is
# exactly v1's keys plus txB, txR, tyB, tyR: finite numbers (never booleans or strings) within the storage bound ±4 source
# px (acceptance is 1 px, not judged here). A v1 result never carries translation keys; a v2 estimate carries all four.
# The parsed value is {enabled, version, resolved: None | {status, c1R, c3R, c1B, c3B, txR, tyR, txB, tyB}} with numbers 0
# when absent (v1) or not estimated. Version 2 is the current process (ADR-100.1): every new operation records it.
CA_AUTO_VERSIONS = (1, 2)
CA_AUTO_CURRENT_VERSION = 2
CA_AUTO_TRANSLATION_BOUND = 4.0
CA_AUTO_COEFFICIENT_KEYS = ("c1R", "c3R", "c1B", "c3B")
CA_AUTO_TRANSLATION_KEYS = ("txR", "tyR", "txB", "tyB")
CA_AUTO_ESTIMATE_KEYS = {1: set(CA_AUTO_COEFFICIENT_KEYS) | {"status"},
                         2: set(CA_AUTO_COEFFICIENT_KEYS) | set(CA_AUTO_TRANSLATION_KEYS) | {"status"}}
# S16: `crop` v1 (brief section 1). Edges are exact millionths, the angle exact hundredths.
CROP_KEYS = {"angle", "aspect", "bottom", "constrain", "flipH", "left", "quarterTurns", "right", "top"}
CROP_DEFAULT = {"left": 0, "top": 0, "right": 1_000_000, "bottom": 1_000_000, "angleHundredths": 0, "aspect": "original",
                "quarterTurns": 0, "flipH": False, "constrain": False}  # ADR-067: Constrain defaults to off
# S16b: `perspective` v1 (candidate OP-PERSPECTIVE-1). Integers for vertical, horizontal, aspect and
# scale; exact tenths for rotate (degrees), x and y. Values are returned in stored units (tenths).
PERSPECTIVE_KEYS = {"aspect", "horizontal", "rotate", "scale", "vertical", "x", "y"}
PERSPECTIVE_DEFAULT = {"vertical": 0, "horizontal": 0, "rotateTenths": 0, "aspect": 0, "scale": 100, "xTenths": 0, "yTenths": 0}
# S17b: `lensProfile` v1 and `lensManual` v1 (OP-LENS-1; S17 brief section 5 and the S17b encoding documented with
# the strict parser). Written here from that documentation, not from the Swift parser. Every number is finite and
# bounded; a list has exactly its model's number of terms; flags are known tokens, sorted and unique.
LENS_PROFILE_KEYS = {"enable", "profile", "resolved", "scales", "selection", "shot"}
LENS_REFERENCE_KEYS = {"calibAspect", "calibCrop", "key", "mountRelation", "name", "source", "sourceVersion"}
LENS_RESOLUTION_KEYS = {"center", "distortion", "flags", "imageCrop", "orientation", "realFocal", "tca", "vignetting"}
LENS_SHOT_KEYS = {"apertureSource", "distanceM", "fNumber", "focalMM", "focalSource"}
LENS_FLAGS = {"focusDistanceAssumed", "distortionOutsideCalibratedRange", "chromaticAberrationOutsideCalibratedRange",
              "vignettingOutsideCalibratedRange", "vignettingNoNearbySample", "noFocalLength", "noAperture", "unsupportedModel",
              "lcpConventionUnverified", "lcpSensorUnknown", "focalFromProfile"}
LENS_MOUNT_RELATIONS = {"native", "adaptedViaCompat", "otherMount"}
LENS_SOURCES = {"lensfun", "userLCP", "projectCalibration"}
LENS_MODES = {"auto", "rule", "manual"}
LENS_VALUE_SOURCES = {"exif", "manual", "rule", "none"}
LENS_DISTORTION_TERMS = {"poly3": 1, "poly5": 2, "ptlens": 3}
LENS_TCA_TERMS = {"linear": 2, "poly3": 6}
LENS_MAX_TERM = 1e15  # ADR-142 item 10 (A5): long-focal Adobe LCP terms exceed 1e6
LENS_MAX_TEXT = 256
LENS_RULE_ID = re.compile(r"^rule-[a-z0-9-]{1,48}$")
LENS_SCALES_DEFAULT = {"distortion": 100, "tca": 100, "vignetting": 100}
LENS_PROFILE_DEFAULT = {"enable": False, "profile": None, "resolved": None, "scales": LENS_SCALES_DEFAULT,
                        "selection": {"mode": "auto", "ruleID": None},
                        "shot": {"apertureSource": "none", "distanceM": None, "fNumber": None, "focalMM": None, "focalSource": "none"}}
LENS_MANUAL_DEFAULT = {"distortion": 0, "vignetting": {"amount": 0, "midpoint": 50}}
# ADR-099.3: the perspective versions a stored recipe may record (1: OP-PERSPECTIVE-1, 2: OP-PERSPECTIVE-2,
# Lightroom's measured Rotate/Aspect/offset response; the same parameters).
PERSPECTIVE_VERSIONS = (1, 2)
# S05a (schema 4): batch chunks create one revision (metadata.set) or one head move (batch.undo/
# batch.redo) per moved item; V47 checks them item by item.
S05A_KINDS = {"metadata.set", "batch.undo", "batch.redo"}
# S05b (schema 5): backup settings change through one command with no revision or history event.
S05B_KINDS = {"backup.configure"}
# S06 (schema 6): export job commands. Items are not commands. Export never creates a revision or a
# history event (S06 brief section 2.3); V61/V71 in catalog_export_checks.py check the jobs and items.
S06_KINDS = {"export.enqueue", "export.cancel", "export.retry", "export.retryItem", "export.reconcile", "export.resume",
             "export.discard",
             # S21d (on S06's schema 6, no migration): a "same folder as original" write grant and its revocation
             # (ExportGrantCommandKind); no revision or history event; verify_presets_s21d.py V113b checks the grants.
             "export.grantSourceFolder", "export.revokeSourceFolder"}
# S07 (schema 7): preview-build job commands (create, pause, resume, cancel, retry). They persist intent
# only: no revision or history event; each names a previewBuild job (V73 checks the jobs themselves).
S07_KINDS = {"previewBuild.create", "previewBuild.cancel", "previewBuild.pause", "previewBuild.resume", "previewBuild.retry"}
# S04b (schema 4, no schema change): a decoder upgrade is a batch chunk that creates one `edit` revision
# per applied item (V144–V146 in catalog_decoder_checks.py check the revisions themselves).
S04B_KINDS = {"decoder.upgrade"}
# S19b (schema 8; dispatched as 9, renumbered by the merge rehearsal): Library ops (collections, membership, Remove from Catalog and their Library
# undo/redo) and folder commands create no revision and no history event; V87 and V92 check them.
S19B_KINDS = {"collection.create", "collection.rename", "collection.move", "collection.delete", "collection.setRule",
              "collection.setTarget", "collection.add", "collection.remove", "collection.clear", "catalog.remove", "library.undo",
              "library.redo", "folder.rename", "folder.move", "folder.create", "folder.finish", "folder.relocate"}
# S19c (schema 9; dispatched as 10): descriptive batch chunks create one revision per changed item (`descriptive.set`,
# and `keyword.delete` when photos carried the keyword); keyword definition commands without photo
# targets and template commands create no revision and no history event (V86, V96 check the rest).
S19C_BATCH_KINDS = {"descriptive.set", "keyword.delete"}
S19C_DEFINITION_KINDS = {"keyword.create", "keyword.rename", "keyword.move", "keyword.edit"}
S19C_TEMPLATE_KINDS = {"template.save", "template.delete"}
S19C_KINDS = S19C_BATCH_KINDS | S19C_DEFINITION_KINDS | S19C_TEMPLATE_KINDS
# Batch B1-H (orchestrator correction 2026-10-12): the kinds whose revisions keep the develop recipe (one revision with
# the same recipe per changed photo): flags, ratings and colour labels, and the descriptive batches. Everything else
# that makes a revision is a develop change for the import-defaults scope (V173): edits, develop batches (a Library
# rotate or flip among them), a decoder upgrade, a recovered gesture, an applied snapshot.
METADATA_ONLY_KINDS = {"metadata.set"} | S19C_BATCH_KINDS
# S20b (no migration; schema ≥ 3): a History-panel click is one `edit.historyMove` command whose k
# undo/redo events each have their own `edit.historyMove.step` command row (history_events is
# UNIQUE per variant and command), all in one transaction; snapshots gain rename and update.
# Their own checks are V102/V103 (catalog_history_panel_checks.py).
S20B_KINDS = {"edit.historyMove", "edit.historyMove.step", "snapshot.rename", "snapshot.update"}
# S20a (no migration; schema ≥ 4): one chunk of a develop batch (Paste, Paste from Previous, Sync,
# Reset, Auto Tone on each photo) creates one `edit` revision per applied item; V100/V101/V109
# (catalog_develop_batch_checks.py) check them item by item.
S20A_KINDS = {"develop.paste", "develop.pastePrevious", "develop.sync", "develop.reset", "develop.autoTone",
              "develop.resetToDefaults"}  # S22b Reset to Defaults
# INT-2 (rehearsal item 8): S16's Library ⌘[ / ⌘] and Photo ▸ Flip are develop batches on the same path
# (`source.kind = "relative"`), checked by the same V100/V101/V109.
INT2_TURN_KINDS = {"develop.rotateLeft", "develop.rotateRight", "develop.flipHorizontal", "develop.flipVertical"}
# Batch B1-H: the settings batches (a source revision, baseline, Auto or a relative turn merged row by row) are V100/V101/V109's;
# S17b's lens batches resolve each photo for itself and are V173's. Both are develop batches (one `edit` revision per applied item).
SETTINGS_BATCH_KINDS = S20A_KINDS | INT2_TURN_KINDS
# ADR-100.1 / ADR-101: Photo ▸ Develop Settings ▸ Update to Current Process, one `edit` revision per applied item labelled
# "Update to Current Process"; the new recipe differs from its base only in providerConfig (the recorded built-in lens
# correction set by a current policy, and a decoder pin when the base had none).
PROCESS_BATCH_KINDS = {"develop.updateProcess"}
PROCESS_HISTORY_LABEL = "Update to Current Process"
CURRENT_EMBEDDED_LENS_POLICY = 2  # EmbeddedLensPolicy v2 (batch-3 Lightroom observations)
DEVELOP_BATCH_KINDS = SETTINGS_BATCH_KINDS | S17B_BATCH_KINDS | S18_BATCH_KINDS | PROCESS_BATCH_KINDS
assert not DEVELOP_BATCH_KINDS & DEVELOP_EDIT_KINDS, "a kind is either one photo's Develop edit or a develop batch"
# S19d (schema 11): a companion attached as a sidecar (no revision, no event, one asset_sidecars row), the
# metadata step at import (one `metadata` revision and event; V46/V86 check its set), and Synchronize
# Folder's availability marks (a Library op: no revision, no event; V87/V91 check the rest).
S19D_KINDS = {"import.attachSidecar", "import.applyMetadata", "folder.syncMark"}
SNAPSHOT_CREATING_KINDS = {"snapshot.create", "snapshot.update"}
# S20c (schema 10; dispatched as 11): virtual copies (`variant.createCopy` makes one variant, root revision and
# `variant.create` event per copy), copy names and stacks (no revision, no event); V104–V107 check them.
S20C_KINDS = {"variant.createCopy", "variant.rename", "stack.group", "stack.unstack", "stack.remove", "stack.moveToTop", "stack.move",
              "stack.setCollapsed"}
ACTIONS = {"import", "edit", "undo", "redo", "recover", "snapshot.apply", "metadata", "variant.create"}
# The first event of a variant: `import` for a master, `variant.create` for a virtual copy (S20c).
FIRST_ACTIONS = {"import", "variant.create"}
CREATING_ACTIONS = {"edit", "recover", "snapshot.apply", "metadata"}
TOKEN = re.compile(r"^[\x21-\x7e]{1,64}$")
LOWER_UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
LOWER_HEX64 = re.compile(r"^[0-9a-f]{64}$")
# S19d-1 (ADR-047): the rendered-format provider a recipe may name.
RENDERED_PROVIDER = "imageio-rendered"
RENDERED_VERSION = 1


class RecipeError(Exception):
    pass


def strict_json(data):
    """json.loads that rejects duplicate keys, NaN/Infinity, a BOM and integers outside Int64."""
    if data[:3] == b"\xef\xbb\xbf":
        raise RecipeError("byte order mark")

    def pairs(items):
        keys = [key for key, _ in items]
        if len(keys) != len(set(keys)):
            raise RecipeError("duplicate key")
        return dict(items)

    def constant(name):
        raise RecipeError(f"non-finite number {name}")

    def integer(text):
        value = int(text)
        if not -(2 ** 63) <= value < 2 ** 63:
            raise RecipeError("integer outside Int64")
        return value

    def floating(text):
        value = float(text)
        if not math.isfinite(value):
            raise RecipeError("number overflows binary64")
        return value

    try:
        return json.loads(data.decode("utf-8"), object_pairs_hook=pairs, parse_constant=constant, parse_int=integer,
                          parse_float=floating)
    except (UnicodeDecodeError, json.JSONDecodeError, ValueError) as error:
        raise RecipeError(f"not strict JSON: {type(error).__name__}")


def parse_crop(params):
    """`crop` v1 params -> {left, top, right, bottom (millionths), angleHundredths, aspect ('free' | 'original' | 'WxH'),
    quarterTurns, flipH, constrain}. Raises RecipeError for anything the S16 brief does not allow."""
    if not isinstance(params, dict) or set(params) != CROP_KEYS:
        raise RecipeError("crop params are not exactly the nine fields")

    def number(value):
        return not isinstance(value, bool) and isinstance(value, (int, float))

    out = {}
    for key in ("left", "top", "right", "bottom"):
        value = params[key]
        if not number(value):
            raise RecipeError(f"crop {key} is not a number")
        scaled = round(value * 1_000_000)
        if not 0 <= scaled <= 1_000_000 or scaled / 1_000_000 != value:
            raise RecipeError(f"crop {key} is not an exact millionth within 0...1")
        out[key] = scaled
    if not (out["left"] < out["right"] and out["top"] < out["bottom"]):
        raise RecipeError("crop edges are not ordered")
    angle = params["angle"]
    if not number(angle):
        raise RecipeError("crop angle is not a number")
    hundredths = round(angle * 100)
    if abs(hundredths) > 4500 or hundredths / 100 != angle:
        raise RecipeError("crop angle is not an exact hundredth within ±45")
    out["angleHundredths"] = hundredths
    aspect = params["aspect"]
    if aspect in ("free", "original") and isinstance(aspect, str):
        out["aspect"] = aspect
    elif isinstance(aspect, dict) and set(aspect) == {"h", "w"} and all(type(aspect[k]) is int and 1 <= aspect[k] <= 9999 for k in "hw") \
            and math.gcd(aspect["w"], aspect["h"]) == 1:
        out["aspect"] = f"{aspect['w']}x{aspect['h']}"
    else:
        raise RecipeError("crop aspect is not free, original or a reduced {h, w} within 1...9999")
    turns = params["quarterTurns"]
    if type(turns) is not int or not 0 <= turns <= 3:
        raise RecipeError("crop quarterTurns is not an integer 0...3")
    out["quarterTurns"] = turns
    if type(params["flipH"]) is not bool or type(params["constrain"]) is not bool:
        raise RecipeError("crop flipH or constrain is not a boolean")
    out["flipH"], out["constrain"] = params["flipH"], params["constrain"]
    if out == CROP_DEFAULT:
        raise RecipeError("crop with every field at its default")
    return out


def parse_perspective(params):
    """`perspective` v1 params -> {vertical, horizontal, rotateTenths, aspect, scale, xTenths, yTenths}. Raises
    RecipeError for anything the S16b encoding does not allow (written from the S16 brief section 7 and
    the S16b recipe encoding, not from the Swift parser)."""
    if not isinstance(params, dict) or set(params) != PERSPECTIVE_KEYS:
        raise RecipeError("perspective params are not exactly the seven fields")
    out = {}
    for key, low, high in (("vertical", -100, 100), ("horizontal", -100, 100), ("aspect", -100, 100), ("scale", 50, 150)):
        value = params[key]
        if type(value) is not int or not low <= value <= high:
            raise RecipeError(f"perspective {key} is not an integer within {low}...{high}")
        out[key] = value
    for key, name, limit in (("rotate", "rotateTenths", 100), ("x", "xTenths", 1000), ("y", "yTenths", 1000)):
        value = params[key]
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise RecipeError(f"perspective {key} is not a number")
        tenths = round(value * 10)
        if abs(tenths) > limit or tenths / 10 != value:
            raise RecipeError(f"perspective {key} is not an exact tenth within the range")
        out[name] = tenths
    if out == PERSPECTIVE_DEFAULT:
        raise RecipeError("perspective with every field at its default")
    return out


def lens_number(value, low, high, what):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or not low <= value <= high:
        raise RecipeError(f"lensProfile {what} is not a finite number within {low}...{high}")
    return value


def lens_numbers(value, count, bound, what):
    if not isinstance(value, list) or len(value) != count:
        raise RecipeError(f"lensProfile {what} is not a list of {count} numbers")
    return [lens_number(item, -bound, bound, what) for item in value]


def lens_text(value, what):
    if not isinstance(value, str) or not value or len(value.encode("utf-8")) > LENS_MAX_TEXT or any(ord(c) < 0x20 for c in value):
        raise RecipeError(f"lensProfile {what} is not 1...{LENS_MAX_TEXT} bytes of text without control characters")
    return value


def lens_token(value, allowed, what):
    if not isinstance(value, str) or value not in allowed:
        raise RecipeError(f"lensProfile {what} is not one of {sorted(allowed)}")
    return value


def lens_acm(model, terms, scaled, what):
    keys = {"focal", "imageCenter", "terms"} | ({"scale"} if scaled else {"model"})
    if not isinstance(model, dict) or set(model) != keys:
        raise RecipeError(f"lensProfile {what} is not an acm model with exactly {sorted(keys)}")
    focal = lens_numbers(model["focal"], 2, 100, what + " focal")
    if any(value < 0.01 for value in focal):
        raise RecipeError(f"lensProfile {what} focal is below 0.01")
    center = lens_numbers(model["imageCenter"], 2, 1, what + " imageCenter")
    if any(value < 0 for value in center):
        raise RecipeError(f"lensProfile {what} imageCenter is outside 0...1")
    lens_numbers(model["terms"], terms, LENS_MAX_TERM, what + " terms")
    if scaled:
        lens_number(model["scale"], 0.5, 2, what + " scale")
    elif model["model"] != "acm":
        raise RecipeError(f"lensProfile {what} model is not acm")


def parse_lens_profile(params):
    """`lensProfile` v1 params -> the params themselves (validated). Raises RecipeError for anything the S17b encoding does
    not allow: the six keys exactly; `profile` null or the seven reference keys; `resolved` null or the eight resolution
    keys (never without a profile), LCP (acm) and Lensfun models never mixed, flags sorted, unique and known, orientation
    1...8; scales integers 0...200; rule mode exactly when a rule ID is set; rule and manual mode only with a profile; a
    shot value present exactly when its source is not `none`; never every field at its default."""
    if not isinstance(params, dict) or set(params) != LENS_PROFILE_KEYS:
        raise RecipeError("lensProfile params are not exactly the six fields")
    if type(params["enable"]) is not bool:
        raise RecipeError("lensProfile enable is not a boolean")
    profile = params["profile"]
    if profile is not None:
        if not isinstance(profile, dict) or set(profile) != LENS_REFERENCE_KEYS:
            raise RecipeError("lensProfile profile is not exactly the seven reference fields")
        lens_number(profile["calibAspect"], 0.25, 4, "calibAspect")
        lens_number(profile["calibCrop"], 0.1, 20, "calibCrop")
        for key in ("key", "name", "sourceVersion"):
            lens_text(profile[key], "profile " + key)
        lens_token(profile["mountRelation"], LENS_MOUNT_RELATIONS, "mountRelation")
        lens_token(profile["source"], LENS_SOURCES, "profile source")
    resolved = params["resolved"]
    if resolved is not None:
        if profile is None:
            raise RecipeError("lensProfile resolved terms without a profile")
        if not isinstance(resolved, dict) or set(resolved) != LENS_RESOLUTION_KEYS:
            raise RecipeError("lensProfile resolved is not exactly the eight resolution fields")
        lens_numbers(resolved["center"], 2, 2, "center")
        lens_number(resolved["imageCrop"], 0.1, 20, "imageCrop")
        lens_number(resolved["realFocal"], 0.1, 5000, "realFocal")
        if type(resolved["orientation"]) is not int or not 1 <= resolved["orientation"] <= 8:
            raise RecipeError("lensProfile orientation is not an integer 1...8")
        flags = resolved["flags"]
        if not isinstance(flags, list) or any(not isinstance(flag, str) or flag not in LENS_FLAGS for flag in flags):
            raise RecipeError("lensProfile flags are not known tokens")
        if flags != sorted(set(flags)):
            raise RecipeError("lensProfile flags are not sorted and unique")
        families = []
        distortion = resolved["distortion"]
        if distortion is not None:
            if not isinstance(distortion, dict) or distortion.get("model") not in set(LENS_DISTORTION_TERMS) | {"acm"}:
                raise RecipeError("lensProfile distortion model is not poly3, poly5, ptlens or acm")
            if distortion["model"] == "acm":
                lens_acm(distortion, 5, False, "acm distortion")
            else:
                if set(distortion) != {"model", "terms"}:
                    raise RecipeError("lensProfile distortion is not exactly model and terms")
                terms = lens_numbers(distortion["terms"], LENS_DISTORTION_TERMS[distortion["model"]], LENS_MAX_TERM, "distortion terms")
                if distortion["model"] == "ptlens" and 1 - terms[0] - terms[1] - terms[2] == 0:
                    raise RecipeError("lensProfile ptlens terms with a + b + c = 1 cannot be normalized")
            families.append(distortion["model"] == "acm")
        tca = resolved["tca"]
        if tca is not None:
            if not isinstance(tca, dict) or tca.get("model") not in set(LENS_TCA_TERMS) | {"acm"}:
                raise RecipeError("lensProfile tca model is not linear, poly3 or acm")
            if tca["model"] == "acm":
                if set(tca) != {"blue", "model", "red"}:
                    raise RecipeError("lensProfile acm tca is not exactly blue, model and red")
                lens_acm(tca["red"], 5, True, "acm tca red")
                lens_acm(tca["blue"], 5, True, "acm tca blue")
            else:
                if set(tca) != {"model", "terms"}:
                    raise RecipeError("lensProfile tca is not exactly model and terms")
                lens_numbers(tca["terms"], LENS_TCA_TERMS[tca["model"]], LENS_MAX_TERM, "tca terms")
            families.append(tca["model"] == "acm")
        vignetting = resolved["vignetting"]
        if vignetting is not None:
            if not isinstance(vignetting, dict) or vignetting.get("model") not in ("pa", "acm"):
                raise RecipeError("lensProfile vignetting model is not pa or acm")
            if vignetting["model"] == "acm":
                lens_acm(vignetting, 3, False, "acm vignetting")
            else:
                if set(vignetting) != {"model", "terms"}:
                    raise RecipeError("lensProfile vignetting is not exactly model and terms")
                lens_numbers(vignetting["terms"], 3, LENS_MAX_TERM, "vignetting terms")
            families.append(vignetting["model"] == "acm")
        if any(families) and not all(families):
            raise RecipeError("lensProfile mixes LCP (acm) and Lensfun models")
    scales = params["scales"]
    if not isinstance(scales, dict) or set(scales) != set(LENS_SCALES_DEFAULT) \
            or any(type(scales[key]) is not int or not 0 <= scales[key] <= 200 for key in LENS_SCALES_DEFAULT):
        raise RecipeError("lensProfile scales are not exactly distortion, tca and vignetting, integers 0...200")
    selection = params["selection"]
    if not isinstance(selection, dict) or set(selection) != {"mode", "ruleID"}:
        raise RecipeError("lensProfile selection is not exactly mode and ruleID")
    mode = lens_token(selection["mode"], LENS_MODES, "selection mode")
    rule = selection["ruleID"]
    if rule is not None and (not isinstance(rule, str) or not LENS_RULE_ID.match(rule)):
        raise RecipeError("lensProfile ruleID is not a rule ID")
    if (mode == "rule") != (rule is not None):
        raise RecipeError("lensProfile rule mode and rule ID disagree")
    if mode != "auto" and profile is None:
        raise RecipeError("lensProfile rule or manual mode without a profile")
    shot = params["shot"]
    if not isinstance(shot, dict) or set(shot) != LENS_SHOT_KEYS:
        raise RecipeError("lensProfile shot is not exactly the five fields")
    for key, low, high in (("focalMM", 0.1, 5000), ("fNumber", 0.5, 128), ("distanceM", 0.01, 100_000)):
        if shot[key] is not None:
            lens_number(shot[key], low, high, "shot " + key)
    for key, value in (("focalSource", "focalMM"), ("apertureSource", "fNumber")):
        lens_token(shot[key], LENS_VALUE_SOURCES, "shot " + key)
        if (shot[value] is None) != (shot[key] == "none"):
            raise RecipeError(f"lensProfile shot {value} and {key} disagree")
    if params == LENS_PROFILE_DEFAULT:
        raise RecipeError("lensProfile with every field at its default")
    return params


def parse_lens_manual(params):
    """`lensManual` v1 params -> {distortion, amount, midpoint}: exactly {distortion, vignetting: {amount, midpoint}}, integers
    −100…100, −100…100 and 0…100, never all at their defaults (0, 0, 50)."""
    if not isinstance(params, dict) or set(params) != {"distortion", "vignetting"}:
        raise RecipeError("lensManual params are not exactly distortion and vignetting")
    vignetting = params["vignetting"]
    if not isinstance(vignetting, dict) or set(vignetting) != {"amount", "midpoint"}:
        raise RecipeError("lensManual vignetting is not exactly amount and midpoint")
    values = {"distortion": params["distortion"], "amount": vignetting["amount"], "midpoint": vignetting["midpoint"]}
    for key, low, high in (("distortion", -100, 100), ("amount", -100, 100), ("midpoint", 0, 100)):
        if type(values[key]) is not int or not low <= values[key] <= high:
            raise RecipeError(f"lensManual {key} is not an integer within {low}...{high}")
    if values == {"distortion": 0, "amount": 0, "midpoint": 50}:
        raise RecipeError("lensManual with every field at its default")
    return values


def _ca_auto_number(resolved, key, bound):
    value = resolved[key]
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or abs(value) > bound:
        raise RecipeError(f"caAuto {key} is not a finite number within ±{bound:g}")
    return float(value)


def parse_ca_auto_resolved(resolved, version):
    """A `caAuto` `resolved` object of op `version` -> None (pending) | {status, c1R, c3R, c1B, c3B, txR, tyR, txB, tyB}
    (numbers 0 when absent (v1) or not estimated). The same object is an intent's `estimate` / `autoCAStored` body."""
    if type(version) is not int or version not in CA_AUTO_VERSIONS:
        raise RecipeError("unknown operation or version")
    if resolved is None:
        return None
    if not isinstance(resolved, dict) or resolved.get("status") not in CA_AUTO_STATUSES:
        raise RecipeError("caAuto resolved is not null or a known status")
    out = {"status": resolved["status"], **{key: 0.0 for key in CA_AUTO_COEFFICIENT_KEYS + CA_AUTO_TRANSLATION_KEYS}}
    if resolved["status"] == "estimated":
        if set(resolved) != CA_AUTO_ESTIMATE_KEYS[version]:
            raise RecipeError("an estimated caAuto v1 result is not exactly c1B, c1R, c3B, c3R and status" if version == 1 else
                              "an estimated caAuto v2 result is not exactly c1B, c1R, c3B, c3R, status, txB, txR, tyB and tyR")
        for key in CA_AUTO_COEFFICIENT_KEYS:
            out[key] = _ca_auto_number(resolved, key, CA_AUTO_BOUND)
        if version == 2:
            for key in CA_AUTO_TRANSLATION_KEYS:
                out[key] = _ca_auto_number(resolved, key, CA_AUTO_TRANSLATION_BOUND)
    elif set(resolved) != {"status"}:
        raise RecipeError("a skipped or rejected caAuto result carries numbers")
    return out


def parse_ca_auto(params, version=1):
    """S17c `caAuto` params of op `version` (1 or 2; ADR-131) -> {enabled, version, resolved: None | {status, c1R, c3R, c1B,
    c3B, txR, tyR, txB, tyB}} (numbers 0 when absent or not estimated). `version` defaults to 1 for S17c-era callers."""
    if type(version) is not int or version not in CA_AUTO_VERSIONS:
        raise RecipeError("unknown operation or version")
    if not isinstance(params, dict) or set(params) != {"enabled", "resolved"}:
        raise RecipeError("caAuto params are not exactly enabled and resolved")
    if type(params["enabled"]) is not bool:
        raise RecipeError("caAuto enabled is not a boolean")
    out = parse_ca_auto_resolved(params["resolved"], version)
    if not params["enabled"] and out is None:
        raise RecipeError("caAuto off with nothing stored (the default is no operation)")
    return {"enabled": params["enabled"], "version": version, "resolved": out}


def ca_auto_estimate(body):
    """An intent's estimate body (`setCAAuto` `estimate`, `autoCAStored`) -> (version, resolved) or None for null. An
    estimated body states its version by its keys (all four translations: 2; none: 1; some: malformed); a skipped or rejected
    body ({status}) is the same in both versions, so its version is None (either)."""
    if body is None:
        return None
    if isinstance(body, dict) and body.get("status") == "estimated":
        present = [key for key in CA_AUTO_TRANSLATION_KEYS if key in body]
        version = 2 if present else 1
        return version, parse_ca_auto_resolved(body, version)
    return None, parse_ca_auto_resolved(body, 1)


BUILTIN_LENS_KEY = "builtInLensCorrection"


def builtin_lens_correction(provider):
    """ADR-101: the optional `builtInLensCorrection` member of a camera RAW providerConfig, checked independently of the app:
    exactly {policy, rule, value} with a positive integer policy, a 1…64-character printable token rule and value on|off.
    Returns (enabled, policy, rule) or None when absent; raises RecipeError when malformed."""
    if BUILTIN_LENS_KEY not in provider:
        return None
    value = provider[BUILTIN_LENS_KEY]
    if not isinstance(value, dict) or set(value) != {"policy", "rule", "value"}:
        raise RecipeError("builtInLensCorrection keys")
    if type(value["policy"]) is not int or not 1 <= value["policy"] <= 0x7FFFFFFF:
        raise RecipeError("builtInLensCorrection policy")
    if not isinstance(value["rule"], str) or not TOKEN.match(value["rule"]):
        raise RecipeError("builtInLensCorrection rule")
    if value["value"] not in ("on", "off"):
        raise RecipeError("builtInLensCorrection value")
    return (value["value"] == "on", value["policy"], value["rule"])


def without_builtin_lens(provider):
    """The providerConfig without ADR-101's optional member (after builtin_lens_correction accepted it)."""
    return {key: value for key, value in provider.items() if key != BUILTIN_LENS_KEY} if isinstance(provider, dict) else provider


def neutral_baseline(content):
    """True for a parsed recipe that is an untouched import baseline: providerDefault (unpinned), graph 1, EV 0,
    every operation at its default (V33; S22b's V-SC2 uses it for sidecars whose settings were not applied)."""
    return not (content["pinned"] or content["hundredths"] != 0 or content["graph"] != 1 or any(content["tone"].values())
                or content["whiteBalance"] is not None or content["sharpen"] is not None
                or content["noiseReduction"] is not None or content["detailBand"] is not None
                or any(content["presence"].values()) or content["mixer"] != default_mixer()
                or content["curve"] != default_curve() or content["grade"] != default_grade()
                or content["vignette"] != default_vignette() or content["grain"] != default_grain()
                or content["crop"] is not None or content["perspective"] is not None
                or content["lensProfile"] is not None or content["lensManual"] is not None or content["caAuto"] is not None
                or content.get("dehaze") is not None)
def parse_defringe(params):
    """S17d `defringe` v1 params -> the six integers {purpleAmount, purpleHueLo, purpleHueHi, greenAmount, greenHueLo, greenHueHi}."""
    if not isinstance(params, dict) or set(params) != set(DEFRINGE_FIELDS):
        raise RecipeError("defringe params are not exactly its six fields")
    for field, (low, high, _) in DEFRINGE_FIELDS.items():
        if type(params[field]) is not int or not low <= params[field] <= high:
            raise RecipeError(f"defringe {field} is not an integer within {low}...{high}")
    if params["purpleHueLo"] > params["purpleHueHi"] or params["greenHueLo"] > params["greenHueHi"]:
        raise RecipeError("a defringe hue window has its low endpoint above its high endpoint")
    if params == DEFRINGE_DEFAULT:
        raise RecipeError("defringe with every field at its default (the default is no operation)")
    return dict(params)


def parse_recipe(data, owner):
    """Returns {'pinned': bool, 'decoder': str|None, 'rendered': bool (S19d-1, ADR-047: a rendered source's providerConfig is
    exactly {"provider": "imageio-rendered", "version": 1}, never pinned), 'hundredths': int, 'artifacts': [(hash, role, format, version)],
    'graph': 1|2|3, 'tone': {contrast, highlights, shadows, whites, blacks}, 'whiteBalance': None | {mode, temperature,
    tint}, 'sharpen': None | {amount, radiusTenths, detail, masking}, 'noiseReduction': None | {six fields}} (S09: graph
    v2 and basicTone v1; G3: graph v3, whose other declared operations no stored recipe may carry until their slice
    makes them available; S08: whiteBalance v1, None meaning As Shot; S13: sharpen v1 and noiseReduction v1, None
    meaning every field at its default; S14: 'detailBand': None | {clarity, texture}, None meaning both 0, and
    'detailBandVersion': None | 1 | 2, the operation version the recipe recorded (ADR-095.3: 2 is OP-DETAIL-BAND-2, the same
    parameters); S10: 'presence': {saturation, vibrance},
    'mixer': {mode, hue, saturation, luminance, gray}, absent values being the defaults; S11: 'curve': {master, red, green,
    blue, parametric [shadows, darks, lights, highlights], splits}, the identity curves and 25/50/75 when absent; S12: 'grade': {shadows,
    midtones, highlights, global: {hue, sat, lum}, balance, blending}, colorGrade v1, absent being the defaults with
    blending 50; S15: 'vignette': {amount, midpoint, roundness, feather, highlights, style} and 'grain': {amount,
    size, roughness, seed} with seed None when the operation is absent; S16: 'crop': {…}|None, crop v1,
    see parse_crop; S17b: 'lensProfile': params|None (parse_lens_profile) and 'lensManual': {distortion, amount,
    midpoint}|None (parse_lens_manual), None meaning no operation; S17d: 'defringe': the six integers|None
    (parse_defringe), None meaning no operation; ADR-101: 'builtInLens': (enabled, policy, rule)|None, the camera RAW
    providerConfig's optional recorded built-in lens correction)."""
    if not 2 <= len(data) <= 1 << 20:
        raise RecipeError("size out of bounds")
    document = strict_json(data)
    if not isinstance(document, dict) or set(document) != RECIPE_KEYS:
        raise RecipeError("top-level keys differ from schema 1")
    canonical = json.dumps(document, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    if canonical != data:
        raise RecipeError("bytes are not sorted-key compact JSON")
    if document["schemaVersion"] != 1 or type(document["schemaVersion"]) is not int:
        raise RecipeError("schemaVersion is not 1")
    graph = document["graphVersion"]
    if type(graph) is not int or graph not in GRAPH_VERSIONS:
        raise RecipeError("graphVersion is not 1, 2 or 3")
    asset = document["sourceAssetID"]
    if not isinstance(asset, str) or not LOWER_UUID.match(asset) or asset != owner:
        raise RecipeError("sourceAssetID is not the owning asset")
    if document["maskRoots"] != [] or document["profileDependencies"] != []:
        raise RecipeError("mask roots or profile dependencies in an S05 recipe")
    provider = document["providerConfig"]
    rendered = isinstance(provider, dict) and "provider" in provider
    if rendered:
        if set(provider) != {"provider", "version"}:
            raise RecipeError("rendered config keys")
        builtin = None
        if provider["provider"] != RENDERED_PROVIDER or type(provider["version"]) is not int or provider["version"] != RENDERED_VERSION:
            raise RecipeError("unknown rendered provider or version")
        pinned, decoder = False, None
    elif not isinstance(provider, dict) or provider.get("kind") != "cameraRaw":
        raise RecipeError("providerConfig kind")
    elif provider.get("decoderSelection") == "providerDefault":
        builtin = builtin_lens_correction(provider)
        if set(without_builtin_lens(provider)) != {"decoderSelection", "kind"}:
            raise RecipeError("providerDefault has extra keys")
        pinned, decoder = False, None
    elif provider.get("decoderSelection") == "pinned":
        builtin = builtin_lens_correction(provider)
        if set(without_builtin_lens(provider)) != {"decoderSelection", "decoderVersion", "kind", "providerID"}:
            raise RecipeError("pinned config keys")
        if not all(isinstance(provider[k], str) and TOKEN.match(provider[k]) for k in ("decoderVersion", "providerID")):
            raise RecipeError("pinned config values")
        pinned, decoder = True, provider["decoderVersion"]
    else:
        raise RecipeError("unknown decoder selection")
    operations = document["operations"]
    if not isinstance(operations, list) or len(operations) > len(GRAPH_OPERATIONS):
        raise RecipeError("operations")
    hundredths = 0
    tone = dict.fromkeys(TONE_FIELDS, 0)
    white_balance = None
    sharpen = None
    noise_reduction = None
    detail_band = None
    presence = dict.fromkeys(PRESENCE_FIELDS, 0)
    mixer = default_mixer()
    curve = default_curve()
    grade = default_grade()
    vignette = default_vignette()
    grain = default_grain()
    crop = None
    perspective = None
    lens_profile = None
    lens_manual = None
    ca_auto = None
    camera_look = None
    defringe = None
    dehaze = None
    perspective_version = None
    detail_band_version = None
    last_slot = -1
    for operation in operations:
        if not isinstance(operation, dict) or set(operation) != {"id", "params", "version"}:
            raise RecipeError("operation keys")
        name = operation["id"]
        if not isinstance(name, str) or name not in GRAPH_ORDER:
            raise RecipeError("unknown operation or version")
        if GRAPH_ORDER[name] <= last_slot:
            raise RecipeError("operations duplicated or not in the graph order")
        last_slot = GRAPH_ORDER[name]
        if GRAPH_SINCE[name] > graph:
            raise RecipeError(f"{name} in a graph-{graph} recipe")
        if name not in AVAILABLE_OPERATIONS:
            raise RecipeError(f"operation {name} is not available in this build")
        if name not in ("exposure", "basicTone", "whiteBalance", "sharpen", "noiseReduction", "detailBand", "presence", "toneCurve",
                        "colorMixer", "colorGrade", "postCropVignette", "grain", "crop", "perspective", "lensProfile", "lensManual",
                        "caAuto", "cameraLook", "defringe", "dehaze"):
            raise RecipeError(f"no independent parser for {name}")
        # ADR-099.3: perspective has versions 1 and 2; ADR-103: grain has versions 1 (OP-GRAIN-1) and 4 (grain v4); ADR-095.3:
        # detailBand has versions 1 (OP-DETAIL-BAND-1) and 2 (OP-DETAIL-BAND-2, only while its switch is on); ADR-130: dehaze
        # has version 1; the same parameters each. ADR-131 item 3: caAuto has versions 1 (OP-CA-AUTO-1 v1) and 2 (v2: a
        # translation per channel). ADR-140: postCropVignette and toneCurve have versions 1 and 2, with the same parameters.
        # ADR-144: with ProcessBump2 on, presence and basicTone have versions 1 and 2 and grain 1, 4 and 5 (same parameters).
        # The other operations here have version 1.
        versions = PERSPECTIVE_VERSIONS if name == "perspective" else GRAIN_VERSIONS if name == "grain" \
            else CA_AUTO_VERSIONS if name == "caAuto" else DETAIL_BAND_VERSIONS if name == "detailBand" \
            else DEHAZE_VERSIONS if name == "dehaze" else TONE_PROCESS_VERSIONS.get(name, (1,))
        if type(operation["version"]) is not int or operation["version"] not in versions or not isinstance(operation["params"], dict):
            raise RecipeError("unknown operation or version")
        if name == "whiteBalance":
            params = operation["params"]
            if set(params) != WB_KEYS:
                raise RecipeError("whiteBalance params are not exactly mode, temperature and tint")
            if not isinstance(params["mode"], str) or params["mode"] not in WB_MODES:
                raise RecipeError("whiteBalance mode is not custom or auto (As Shot is no operation)")
            if type(params["temperature"]) is not int or not WB_TEMPERATURE[0] <= params["temperature"] <= WB_TEMPERATURE[1]:
                raise RecipeError("whiteBalance temperature is not an integer within 2000…50000")
            if type(params["tint"]) is not int or not WB_TINT[0] <= params["tint"] <= WB_TINT[1]:
                raise RecipeError("whiteBalance tint is not an integer within ±150")
            white_balance = {"mode": params["mode"], "temperature": params["temperature"], "tint": params["tint"]}
        elif name in ("sharpen", "noiseReduction", "detailBand"):
            fields = {"sharpen": SHARPEN_FIELDS, "noiseReduction": NOISE_FIELDS, "detailBand": DETAIL_BAND_FIELDS}[name]
            params = operation["params"]
            if set(params) != set(fields):
                raise RecipeError(f"{name} params are not exactly its fields")
            for field, (low, high, _) in fields.items():
                if type(params[field]) is not int or not low <= params[field] <= high:
                    raise RecipeError(f"{name} {field} is not an integer within {low}…{high}")
            if all(params[field] == default for field, (_, _, default) in fields.items()):
                raise RecipeError(f"{name} with every field at its default (the default is no operation)")
            if name == "sharpen":
                sharpen = dict(params)
            elif name == "detailBand":
                detail_band = dict(params)
                detail_band_version = operation["version"]
            else:
                noise_reduction = dict(params)
        elif name == "exposure":
            if set(operation["params"]) != {"ev"}:
                raise RecipeError("exposure params")
            ev = operation["params"]["ev"]
            if isinstance(ev, bool) or not isinstance(ev, (int, float)):
                raise RecipeError("ev is not a number")
            scaled = round(ev * 100)
            if scaled == 0 or abs(scaled) > 500 or scaled / 100 != ev:
                raise RecipeError("ev is not an exact non-zero hundredth within ±5")
            hundredths = scaled
        elif name == "dehaze":
            params = operation["params"]
            if set(params) != {"amount"}:
                raise RecipeError("dehaze params are not exactly amount")
            amount = params["amount"]
            if type(amount) is not int or not DEHAZE_RANGE[0] <= amount <= DEHAZE_RANGE[1] or amount == 0:
                raise RecipeError("dehaze amount is not a non-zero integer within ±100 (0 is no operation)")
            dehaze = amount
        elif name == "presence":
            presence = parse_presence(operation["params"])
        elif name == "colorMixer":
            mixer = parse_mixer(operation["params"])
        elif name == "toneCurve":
            curve = parse_curve(operation["params"])
        elif name == "colorGrade":
            grade = parse_grade(operation["params"])
        elif name == "postCropVignette":
            vignette = parse_vignette(operation["params"])
        elif name == "grain":
            grain = parse_grain(operation["params"], operation["version"])
        elif name == "crop":
            crop = parse_crop(operation["params"])
        elif name == "perspective":
            perspective = parse_perspective(operation["params"])
            perspective_version = operation["version"]
        elif name == "lensProfile":
            lens_profile = parse_lens_profile(operation["params"])
        elif name == "lensManual":
            lens_manual = parse_lens_manual(operation["params"])
        elif name == "caAuto":
            ca_auto = parse_ca_auto(operation["params"], operation["version"])
        elif name == "cameraLook":
            # S18a: exactly {look: {id, sha256, version}}; there is no encoding of "no look".
            params = operation["params"]
            look = params.get("look") if set(params) == {"look"} else None
            if not isinstance(look, dict) or set(look) != {"id", "sha256", "version"}:
                raise RecipeError("cameraLook params are not exactly {look: {id, sha256, version}}")
            if not isinstance(look["id"], str) or not LOOK_ID.match(look["id"]) or not isinstance(look["sha256"], str) \
                    or not LOWER_HEX64.match(look["sha256"]) or type(look["version"]) is not int or not 1 <= look["version"] <= 65535:
                raise RecipeError("cameraLook reference is not a look id, a version 1...65535 and a lowercase SHA-256")
            camera_look = {"id": look["id"], "sha256": look["sha256"], "version": look["version"]}
        elif name == "defringe":
            defringe = parse_defringe(operation["params"])
        else:
            if set(operation["params"]) != set(TONE_FIELDS):
                raise RecipeError("basicTone params are not exactly the five fields")
            for field in TONE_FIELDS:
                value = operation["params"][field]
                if type(value) is not int or not -100 <= value <= 100:
                    raise RecipeError(f"basicTone {field} is not an integer within ±100")
                tone[field] = value
            if not any(tone.values()):
                raise RecipeError("basicTone with every field 0")
    artifacts = []
    for reference in document["acceptedArtifacts"]:
        if not isinstance(reference, dict) or set(reference) != {"formatID", "formatVersion", "hash", "role"}:
            raise RecipeError("artifact reference keys")
        if not LOWER_HEX64.match(str(reference["hash"])) or not TOKEN.match(str(reference["role"])) \
                or not TOKEN.match(str(reference["formatID"])) or type(reference["formatVersion"]) is not int \
                or not 1 <= reference["formatVersion"] <= 0xFFFFFFFF:
            raise RecipeError("artifact reference values")
        artifacts.append((reference["hash"], reference["role"], reference["formatID"], reference["formatVersion"]))
    if len(set((a[0], a[1]) for a in artifacts)) != len(artifacts):
        raise RecipeError("duplicate artifact reference")
    return {"pinned": pinned, "decoder": decoder, "rendered": rendered, "hundredths": hundredths, "artifacts": sorted(artifacts), "graph": graph,
            "tone": tone, "whiteBalance": white_balance, "sharpen": sharpen, "noiseReduction": noise_reduction,
            "detailBand": detail_band, "detailBandVersion": detail_band_version, "presence": presence, "mixer": mixer, "curve": curve, "grade": grade, "vignette": vignette,
            "grain": grain, "crop": crop, "perspective": perspective, "perspectiveVersion": perspective_version, "lensProfile": lens_profile, "lensManual": lens_manual,
            "caAuto": ca_auto, "cameraLook": camera_look, "defringe": defringe, "dehaze": dehaze, "builtInLens": builtin}


def default_mixer():
    return {"mode": "color", "hue": [0] * 8, "saturation": [0] * 8, "luminance": [0] * 8, "gray": [0] * 8}


def parse_presence(params):
    """presence v1: exactly {saturation, vibrance}, integers within ±100, not both zero."""
    if set(params) != set(PRESENCE_FIELDS):
        raise RecipeError("presence params are not exactly the two fields")
    for field in PRESENCE_FIELDS:
        if type(params[field]) is not int or not -100 <= params[field] <= 100:
            raise RecipeError(f"presence {field} is not an integer within ±100")
    if not any(params.values()):
        raise RecipeError("presence with every field 0")
    return {field: params[field] for field in PRESENCE_FIELDS}


def parse_mixer(params):
    """colorMixer v1: exactly {gray, hue, luminance, mode, saturation}; mode color or grayscale; four lists of
    exactly eight integers within ±100; not color mode with every value zero."""
    if set(params) != set(MIXER_FIELDS) | {"mode"}:
        raise RecipeError("colorMixer params are not exactly the five fields")
    if not isinstance(params["mode"], str) or params["mode"] not in MIXER_MODES:
        raise RecipeError("colorMixer mode is not color or grayscale")
    out = {"mode": params["mode"]}
    for field in MIXER_FIELDS:
        values = params[field]
        if not isinstance(values, list) or len(values) != 8 or any(type(v) is not int or not -100 <= v <= 100 for v in values):
            raise RecipeError(f"colorMixer {field} is not eight integers within ±100")
        out[field] = list(values)
    if out["mode"] == "color" and not any(any(out[field]) for field in MIXER_FIELDS):
        raise RecipeError("colorMixer in color mode with every value 0")
    return out


def default_curve():
    return {"master": [list(k) for k in CURVE_IDENTITY], "red": [list(k) for k in CURVE_IDENTITY],
            "green": [list(k) for k in CURVE_IDENTITY], "blue": [list(k) for k in CURVE_IDENTITY],
            "parametric": [0, 0, 0, 0], "splits": list(CURVE_DEFAULT_SPLITS)}


def knot_list_fault(knots):
    """Why a list is not a point curve (None when it is one): 2...64 knots [x, y] of integers within 0...255, x from 0
    to 255 strictly increasing."""
    if not isinstance(knots, list) or not 2 <= len(knots) <= CURVE_MAX_KNOTS:
        return "does not have 2...64 knots"
    for knot in knots:
        if not isinstance(knot, list) or len(knot) != 2 or any(type(c) is not int or not 0 <= c <= 255 for c in knot):
            return "has a knot that is not two integers within 0...255"
    if knots[0][0] != 0 or knots[-1][0] != 255:
        return "does not run from x 0 to x 255"
    if any(b[0] <= a[0] for a, b in zip(knots, knots[1:])):
        return "has x values that are not strictly increasing"
    return None


def parse_curve(params):
    """toneCurve v1: exactly {blue, green, master, parametric, red}; four knot lists; parametric exactly {darks,
    highlights, lights, shadows, splits} with region values within ±100 and three strictly increasing splits within
    1...99; never every value at its default."""
    if set(params) != set(CURVE_KINDS) | {"parametric"}:
        raise RecipeError("toneCurve params are not exactly the five fields")
    out = {}
    for kind in CURVE_KINDS:
        fault = knot_list_fault(params[kind])
        if fault:
            raise RecipeError(f"toneCurve {kind} {fault}")
        out[kind] = [list(knot) for knot in params[kind]]
    parametric = params["parametric"]
    if not isinstance(parametric, dict) or set(parametric) != set(CURVE_REGIONS) | {"splits"}:
        raise RecipeError("toneCurve parametric is not exactly the five fields")
    for field in CURVE_REGIONS:
        if type(parametric[field]) is not int or not -100 <= parametric[field] <= 100:
            raise RecipeError(f"toneCurve parametric {field} is not an integer within ±100")
    splits = parametric["splits"]
    if (not isinstance(splits, list) or len(splits) != 3 or any(type(v) is not int or not 1 <= v <= 99 for v in splits)
            or not splits[0] < splits[1] < splits[2]):
        raise RecipeError("toneCurve parametric splits are not three strictly increasing integers within 1...99")
    out["parametric"] = [parametric[field] for field in CURVE_REGIONS]
    out["splits"] = list(splits)
    if out == default_curve():
        raise RecipeError("toneCurve with every value at its default")
    return out


def curve_renders(curve):
    """Render identity (operator sheet 0.6): a node only when a point curve is not the identity or a region value is
    not 0; moved splits alone are stored without rendering."""
    return any(curve[kind] != CURVE_IDENTITY for kind in CURVE_KINDS) or any(curve["parametric"])


def curve_patch_expectation(patch, before, after):
    """S11: what a command's patch must have done to the recipe (V123) and the history label it must carry (V124).
    `before` and `after` are parsed recipes (the base and the created revision). Returns (problems, label), or
    (None, None) when the patch is not an S11 patch."""
    if not isinstance(patch, dict) or len(patch) != 1:
        return ["the intent has no single patch"], None
    (kind, body), = patch.items()
    if kind not in ("setToneCurve", "setParametric", "applyTargetedCurve"):
        return None, None
    problems = []
    # Rehearsal: also the S08/S13/S14 operations.
    if any(before.get(key) != after.get(key) for key in ("hundredths", "tone", "presence", "mixer", "whiteBalance", "sharpen",
                                                         "noiseReduction", "detailBand", "grade", "vignette", "grain",
                                                         "crop", "lensProfile", "lensManual")):
        problems.append("exposure, Basic tone, presence, the color mixer or another operation changed")
    expected = {key: [list(k) if isinstance(k, list) else k for k in value] for key, value in before["curve"].items()}
    label = None
    if not isinstance(body, dict):
        return problems + ["the patch has no body"], None
    if kind in ("setToneCurve", "applyTargetedCurve"):
        which = body.get("kind") if kind == "setToneCurve" else "master"
        if which not in CURVE_KINDS:
            return problems + ["unknown curve kind"], None
        knots = body.get("knots")
        fault = knot_list_fault(knots)
        if fault:
            return problems + [f"the patch's knot list {fault}"], None
        expected[which] = [list(knot) for knot in knots]
        label = CURVE_LABELS[which] if kind == "setToneCurve" else CURVE_TARGETED_LABEL
        if kind == "applyTargetedCurve":
            # One drag moves one knot in y, or inserts one knot: x of every base knot is kept.
            base_x = [knot[0] for knot in before["curve"]["master"]]
            new_x = [knot[0] for knot in knots]
            added = [x for x in new_x if x not in base_x]
            if any(x not in new_x for x in base_x) or len(added) > 1:
                problems.append("a targeted drag keeps every knot's x and inserts at most one knot")
            changed = [knot for knot in knots if knot[0] in base_x and knot not in before["curve"]["master"]]
            if len(changed) + len(added) != 1:
                problems.append("a targeted drag changes exactly one knot")
    else:
        field = body.get("field")
        value = body.get("value")
        if field in CURVE_REGIONS:
            if type(value) is not int or not -100 <= value <= 100:
                return problems + ["the parametric value is not an integer within ±100"], None
            expected["parametric"][CURVE_REGIONS.index(field)] = value
        elif field in CURVE_SPLIT_FIELDS:
            index = CURVE_SPLIT_FIELDS.index(field)
            if type(value) is not int:
                return problems + ["the split value is not an integer"], None
            # A split is kept at least 5 from its neighbors when it is applied (operator sheet 2.2; when the base's
            # neighbors are closer than that, only strictly between them; unchanged when no other value fits).
            base = before["curve"]["splits"]
            stored = base[index]
            for gap in (CURVE_SPLIT_GAP, 1):
                lower = 1 if index == 0 else base[index - 1] + gap
                upper = 99 if index == 2 else base[index + 1] - gap
                if lower <= upper:
                    stored = min(max(value, lower), upper)
                    break
            expected["splits"][index] = stored
        else:
            return problems + ["unknown parametric field"], None
        label = CURVE_FIELD_LABELS[field]
    if after["curve"] != expected:
        problems.append(f"the tone curve is not the base with exactly the {kind} patch applied")
    return problems, label


def default_vignette():
    out = {field: default for field, (_, _, default) in VIGNETTE_FIELDS.items()}
    out["style"] = "highlightPriority"
    return out


def default_grain():
    out = {field: default for field, (_, _, default) in GRAIN_FIELDS.items()}
    out["seed"] = None
    out["version"] = None
    return out


def parse_vignette(params):
    """postCropVignette v1: exactly {amount, feather, highlights, midpoint, roundness, style}; integers within each
    field's range; style one of the three declared strings; not every field at its default with the default style."""
    if set(params) != set(VIGNETTE_FIELDS) | {"style"}:
        raise RecipeError("postCropVignette params are not exactly the six fields")
    out = {}
    for field, (low, high, _) in VIGNETTE_FIELDS.items():
        if type(params[field]) is not int or not low <= params[field] <= high:
            raise RecipeError(f"postCropVignette {field} is not an integer within {low}...{high}")
        out[field] = params[field]
    if not isinstance(params["style"], str) or params["style"] not in VIGNETTE_STYLES:
        raise RecipeError("postCropVignette style is not a declared style")
    out["style"] = params["style"]
    if out == default_vignette():
        raise RecipeError("postCropVignette with every field at its default")
    return out


def parse_grain(params, version=1):
    """grain v1 and v4 (ADR-103): exactly {amount, roughness, seed, size}; three integers within 0...100 and a UInt32
    seed. Every field at its default is valid: the operation is present exactly when it has a seed. The recorded
    version is kept with the values."""
    if set(params) != set(GRAIN_FIELDS) | {"seed"}:
        raise RecipeError("grain params are not exactly the four fields")
    out = {}
    for field, (low, high, _) in GRAIN_FIELDS.items():
        if type(params[field]) is not int or not low <= params[field] <= high:
            raise RecipeError(f"grain {field} is not an integer within {low}...{high}")
        out[field] = params[field]
    if type(params["seed"]) is not int or not 0 <= params["seed"] <= 0xFFFFFFFF:
        raise RecipeError("grain seed is not a UInt32")
    out["seed"] = params["seed"]
    out["version"] = version
    return out


def derived_grain_seed(variant):
    """The seed a variant's first grain edit stores (operator sheet 6.2): the first four bytes, big-endian, of
    SHA-256(the variant's 16 id bytes + b"grain")."""
    return int.from_bytes(hashlib.sha256(bytes(variant) + b"grain").digest()[:4], "big")


def strip_process_fields(document):
    """A recipe document without what Update to Current Process may change: the provider configuration, the grain
    operation (ADR-101, ADR-103), the caAuto operation (ADR-131 item 3, ORACLE-V2-SPEC C4) and the operations with a
    tone-process version (ADR-140; their own rule is process_tone_version_changes)."""
    out = {k: v for k, v in document.items() if k not in ("providerConfig", "operations")}
    out["operations"] = [op for op in document.get("operations") or []
                         if not (isinstance(op, dict) and (op.get("id") in ("grain", "caAuto") or op.get("id") in TONE_PROCESS_VERSIONS))]
    return out


# CURRENT_PROCESS_TOKEN (ADR-131 item 3, ADR-140 P5, ADR-144) is defined with the ProcessBump2 mirror above.


def process_ca_auto_expected(old):
    """The caAuto operation ({id, params, version} or None) Update to Current Process must leave for `old` (ORACLE-V2-SPEC
    C4): a v1 operation that is on becomes version 2, on, with nothing resolved (re-estimated by v2; its v1 result dropped,
    whatever its status); a v1 operation that is off (it always has a stored result: off and pending is no operation)
    becomes no operation; a v2 operation, or none, is unchanged. A malformed `old` is returned unchanged (V33 reports it)."""
    if not isinstance(old, dict) or old.get("version") != 1 or not isinstance(old.get("params"), dict):
        return old
    if old["params"].get("enabled") is True:
        return {"id": "caAuto", "params": {"enabled": True, "resolved": None}, "version": 2}
    return None


def process_ca_auto_change(old_doc, new_doc):
    """(old caAuto op, new caAuto op, problem or None) of an Update to Current Process revision (ORACLE-V2-SPEC C4)."""
    def ca_op(document):
        found = [op for op in document.get("operations") or [] if isinstance(op, dict) and op.get("id") == "caAuto"]
        return found[0] if found else None
    old, new = ca_op(old_doc), ca_op(new_doc)
    want = process_ca_auto_expected(old)
    if new == want:
        return old, new, None
    if old is not None and old.get("version") == 1:
        return old, new, ("the caAuto step did not move the v1 operation to version 2 (on, nothing resolved)" if want is not None
                          else "the caAuto step did not remove the off v1 operation")
    return old, new, "the caAuto step changed a caAuto operation that was not version 1"


def process_tone_version_changes(old_doc, new_doc):
    """ADR-140 (PLAN 6.2): ([operation ids the step moved], [problems]) of an Update to Current Process revision for the
    operations with a tone-process version. Each one is unchanged, or a stored version-1 operation moved to the
    current version with every parameter kept; the step never adds, removes or downgrades one."""
    def ops(document):
        return {op.get("id"): op for op in document.get("operations") or [] if isinstance(op, dict) and op.get("id") in TONE_PROCESS_VERSIONS}
    old, new = ops(old_doc), ops(new_doc)
    moved, problems = [], []
    for name in sorted(TONE_PROCESS_VERSIONS):
        before, after = old.get(name), new.get(name)
        if before == after:
            continue
        if before is None or after is None:
            problems.append(f"the {name} step added or removed a {name} operation")
        elif before.get("params") != after.get("params"):
            problems.append(f"the {name} step changed a {name} value")
        elif before.get("version") != TONE_PROCESS_LEGACY or after.get("version") != TONE_PROCESS_CURRENT[name]:
            problems.append(f"the {name} step moved version {before.get('version')} to {after.get('version')}, not "
                            f"{TONE_PROCESS_LEGACY} to {TONE_PROCESS_CURRENT[name]}")
        else:
            moved.append(name)
    return moved, problems


def operation_versions(recipe):
    """{operation id: recorded version} of the operations under the version rules (version_rule_operations: the
    tone-process operations, and grain with ProcessBump2 on) in recipe bytes (or a decoded document); {} when the bytes
    are not a recipe object (the strict parser reports those)."""
    if isinstance(recipe, (bytes, bytearray, memoryview)):
        try:
            recipe = json.loads(bytes(recipe).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return {}
    if not isinstance(recipe, dict) or not isinstance(recipe.get("operations"), list):
        return {}
    names = version_rule_operations()
    return {op["id"]: op.get("version") for op in recipe["operations"]
            if isinstance(op, dict) and op.get("id") in names}


# ADR-140 version rules (PLAN 6.1, 6.3; ADR-140 items 2 and 10 Q5). Kinds whose recipe is made from interchange
# settings (a sidecar at registration, a Lightroom catalog photo or snapshot): every operation in it is new and records
# the version of its creation.
IMPORT_CREATION_KINDS = {"import.registerAsset", "lightroom.import.photo", "lightroom.import.snapshot"}
# Kinds that restore or copy an earlier recipe whole (a snapshot, a recovered checkpoint, a history step, a virtual
# copy, the Lightroom relink kinds): held only to the allowed versions (the strict parser), since an old recipe may
# rightly come back at version 1.
RESTORE_KINDS = {"snapshot.apply", "edit.recover", "edit.historyMove", "edit.historyMove.step", "variant.createCopy",
                 "lightroom.relink", "lightroom.relink.variant", "lightroom.relink.edits", "lightroom.relink.snapshot"}
# Every other revision with a parent edits settings through the values' `with` path (Develop edits, presets, Copy /
# Paste / Sync / Reset, the import-defaults, lens and camera batches, decoder upgrades, metadata steps): an operation
# the base already has keeps its recorded version, and one the base lacks is new.
# ADR-144 ruling Q5 (D-W2): Auto Tone (`edit.autoTone`, `develop.autoTone`) is such an edit: it keeps the destination's
# basicTone version (an existing v1 stays v1) and a basicTone it creates is new (the current version), so rule K applies
# to it unchanged and it is deliberately in none of the exempt sets.
AUTO_TONE_KINDS = {"edit.autoTone", "develop.autoTone"}


def tone_version_problems(records, require_current_from=None):
    """ADR-140 version rules over revision records in command order. Each record is a dict with `sequence` (the
    command's), `kind`, `revision`, `base` (the parent's {id: version}, or None for a parentless revision), `new`
    ({id: version}) and, for an Update to Current Process revision, `baseDoc` and `newDoc` (decoded recipes).
    The operations are those of version_rule_operations(): postCropVignette and toneCurve (ADR-140), plus presence,
    basicTone and grain while ProcessBump2 is on (ADR-144).

      K  an operation the base has keeps its version under every command with a parent that is not a RESTORE_KINDS,
         IMPORT_CREATION_KINDS or Update to Current Process command (Auto Tone included: ADR-144 ruling Q5);
      U  Update to Current Process keeps every operation or moves version 1 to the current version, values kept;
         grain (ADR-144) moves from 1 or 4 to 5 with the fixed seed and Amount/Size/Roughness kept
         (process_grain_change); with ProcessBump2 on, no presence/basicTone/grain operation is left below the current
         version after the step (CurrentProcess.update applies every pending step);
      C  a created operation records an allowed version, and never the legacy version once the catalog has recorded
         the current version of that operation (a creation or an update step at an earlier command: the switch is
         on from then; it is never turned off within one catalog's life);
      S  with `require_current_from` (a command sequence, for a hook that knows the build), every creation from that
         command on records the current version.
    Returns (problems, facts)."""
    problems = []
    current_since = {}
    counts = {"kept": 0, "created": {}, "updated": 0, "exempt": 0}
    rules = version_rule_operations()
    for record in sorted(records, key=lambda r: (r["sequence"], r.get("revisionSequence", 0))):
        kind, base, new = record["kind"], record["base"], record["new"]
        where = {"revision": record.get("revision"), "kind": kind, "sequence": record["sequence"]}
        created = []
        if kind in PROCESS_BATCH_KINDS:
            base_doc, new_doc = record.get("baseDoc") or {}, record.get("newDoc") or {}
            moved, step_problems = process_tone_version_changes(base_doc, new_doc)
            problems.extend(dict(where, problem=p) for p in step_problems)
            if "grain" in rules:
                old_grain, new_grain, grain_problem = process_grain_change(base_doc, new_doc)
                if grain_problem:
                    problems.append(dict(where, problem=grain_problem))
                elif old_grain != new_grain:
                    moved.append("grain")
            if PROCESS_BUMP2_ENABLED:
                for name, version in sorted(operation_versions(new_doc).items()):
                    if name in PROCESS_BUMP2_OPERATIONS + ("grain",) and version != rules[name][1]:
                        problems.append(dict(where, problem=f"Update to Current Process left {name} at version {version}, "
                                                            f"not the current {rules[name][1]}"))
            for name in moved:
                counts["updated"] += 1
                current_since.setdefault(name, record["sequence"])
            continue
        if kind in IMPORT_CREATION_KINDS:
            created = sorted(new)
        elif base is None or kind in RESTORE_KINDS:
            counts["exempt"] += len(new)
            continue
        else:
            for name, version in sorted(new.items()):
                if name in base:
                    counts["kept"] += 1
                    if version != base[name]:
                        problems.append(dict(where, problem=f"an edit ({kind}) changed the {name} version from {base[name]} to "
                                                            f"{version} (only Update to Current Process may)"))
                else:
                    created.append(name)
        for name in created:
            version = new[name]
            counts["created"][f"{name}/{version}"] = counts["created"].get(f"{name}/{version}", 0) + 1
            allowed, current = rules[name]
            if version not in allowed:
                problems.append(dict(where, problem=f"a new {name} records version {version}"))
            elif version == current:
                current_since.setdefault(name, record["sequence"])
            elif name in current_since and current_since[name] < record["sequence"]:
                problems.append(dict(where, problem=f"a new {name} records version {version} after command {current_since[name]} "
                                                    f"recorded version {current}"))
            if require_current_from is not None and record["sequence"] >= require_current_from and version != current:
                problems.append(dict(where, problem=f"a new {name} records version {version}, not the current {current}"))
    counts["currentSince"] = current_since
    return problems, counts


def verify_adr140(connection, report, facts, require_current_from=None):
    """ADR-140 process versions (V-A140-1): the K, U, C (and S) rules of tone_version_problems over every revision of
    the catalog, read from the recipe bytes and the commands that made them."""
    rows = connection.execute(
        "SELECT r.revision_id, r.parent_revision, r.recipe, r.sequence, c.kind, c.sequence FROM revisions r "
        "JOIN commands c ON c.command_id = r.command_id").fetchall()
    recipes = {revision: bytes(recipe) for revision, _, recipe, _, _, _ in rows}
    records = []
    for revision, parent, recipe, revision_sequence, kind, sequence in rows:
        record = {"revision": hexid(revision), "kind": kind, "sequence": sequence, "revisionSequence": revision_sequence,
                  "base": operation_versions(recipes[parent]) if parent in recipes else None,
                  "new": operation_versions(recipe)}
        if kind in PROCESS_BATCH_KINDS:
            try:
                record["baseDoc"] = json.loads(recipes[parent].decode("utf-8")) if parent in recipes else {}
                record["newDoc"] = json.loads(bytes(recipe).decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                record["baseDoc"], record["newDoc"] = {}, {}
        records.append(record)
    problems, counts = tone_version_problems(records, require_current_from)
    stored = {}
    for record in records:
        for name, version in record["new"].items():
            stored[f"{name}/{version}"] = stored.get(f"{name}/{version}", 0) + 1
    facts["adr140Versions"] = dict(counts, storedOperations=stored, processBump2=PROCESS_BUMP2_ENABLED)
    if PROCESS_BUMP2_ENABLED:
        description = ("ADR-140/ADR-144: an edit (Auto Tone included) keeps every stored postCropVignette/toneCurve/presence/"
                       "basicTone/grain version; Update to Current Process moves version 1 to 2 (grain 1 or 4 to 5, fixed seed) "
                       "with the values kept and nothing else, leaving none of presence/basicTone/grain below current; a new "
                       "operation (edit, preset, paste, sidecar or Lightroom import) records an allowed version and never an "
                       "older one once the catalog has recorded the current version of it")
    else:
        description = ("ADR-140: an edit keeps every stored postCropVignette/toneCurve version; Update to "
                       "Current Process moves version 1 to 2 with the values kept and nothing else; a new operation (edit, preset, "
                       "paste, sidecar or Lightroom import) records an allowed version and never version 1 once the catalog has "
                       "recorded version 2 of it")
    report.check("V-A140-1-process-versions", description, not problems, [], problems[:20])


def process_grain_change(old_doc, new_doc):
    """(old grain op, new grain op, problem or None) of an Update to Current Process revision: unchanged, or a stored grain
    operation of an older version moved to the current version (ADR-103: 4; ADR-144 with ProcessBump2 on: 5, from 1 or 4)
    with the fixed seed and the same Amount, Size and Roughness."""
    def grain_op(document):
        found = [op for op in document.get("operations") or [] if isinstance(op, dict) and op.get("id") == "grain"]
        return found[0] if found else None
    old, new = grain_op(old_doc), grain_op(new_doc)
    if old == new:
        return old, new, None
    if old is None or new is None:
        return old, new, "the grain step added or removed a grain operation"
    old_params, new_params = old.get("params") or {}, new.get("params") or {}
    if new.get("version") != GRAIN_CURRENT_VERSION or new_params.get("seed") != FIXED_GRAIN_SEED:
        return old, new, f"the grain step did not record grain version {GRAIN_CURRENT_VERSION} with the fixed seed"
    if old.get("version") not in GRAIN_VERSIONS or old.get("version") == GRAIN_CURRENT_VERSION:
        return old, new, f"the grain step changed a grain operation of version {old.get('version')}, not an older allowed one"
    if any(old_params.get(key) != new_params.get(key) for key in GRAIN_FIELDS):
        return old, new, "the grain step changed Amount, Size or Roughness"
    return old, new, None


def grain_seed_rule_holds(version, seed, variant):
    """ADR-103: a version-4 operation stores the one fixed seed (0x54524731); a version-1 operation (recorded before
    ADR-103) stores its variant's derived seed (S15's rule). ADR-144: a version-5 operation (G12) stores the same fixed
    seed."""
    if version in GRAIN_FIXED_SEED_VERSIONS:
        return seed == FIXED_GRAIN_SEED
    return variant is None or seed == derived_grain_seed(variant)


def effects_patch_expectation(patch, before, after, variant):
    """S15: what a command's patch must have done to the recipe (V129) and the history label it must carry (V130).
    Returns (problems, label); (None, None) when the patch is not an S15 patch."""
    if not isinstance(patch, dict) or len(patch) != 1:
        return ["the intent has no single patch"], None
    (kind, body), = patch.items()
    if kind not in ("setVignette", "setGrain"):
        return None, None
    problems = []
    # Rehearsal: also the S08/S11/S12/S13/S14 operations.
    for key in ("hundredths", "tone", "presence", "mixer", "whiteBalance", "sharpen", "noiseReduction", "detailBand", "curve", "grade",
                "crop", "lensProfile", "lensManual"):
        if before.get(key) != after.get(key):
            problems.append(f"{key} changed")
    field = body.get("field") if isinstance(body, dict) else None
    value = body.get("value") if isinstance(body, dict) else None
    if kind == "setVignette":
        if field not in VIGNETTE_FIELDS:
            return problems + ["unknown vignette field"], None
        expected = dict(before["vignette"])
        expected[field] = value
        if after["vignette"] != expected:
            problems.append("the vignette is not the base with exactly this field set")
        if after["grain"] != before["grain"]:
            problems.append("grain changed")
        return problems, VIGNETTE_LABELS[field]
    if field not in GRAIN_FIELDS:
        return problems + ["unknown grain field"], None
    if after["vignette"] != before["vignette"]:
        problems.append("the vignette changed")
    expected = dict(before["grain"])
    expected[field] = value
    if before["grain"]["seed"] is None:
        # The edit that creates the operation stores the seed its patch carries: since ADR-103 the fixed seed at
        # version 4 (ADR-144: 5, same seed); before it, the variant's derived seed at version 1.
        expected["seed"] = body.get("seed")
        expected["version"] = after["grain"]["version"]
        if after["grain"]["version"] not in GRAIN_VERSIONS or not grain_seed_rule_holds(after["grain"]["version"], body.get("seed"), variant):
            problems.append("the patch's seed is not the new-operation seed of the recorded grain version")
    elif after["grain"]["seed"] != before["grain"]["seed"]:
        problems.append("an edit changed a stored grain seed")
    elif after["grain"]["version"] != before["grain"]["version"]:
        problems.append("an edit changed the grain version")
    if after["grain"] != expected:
        problems.append("grain is not the base with exactly this field set (and the seed kept or assigned)")
    return problems, GRAIN_LABELS[field]


def mixer_renders(mixer):
    """Render identity (operator sheet 0.6): Black & White always renders; Color only with a non-zero HSL value."""
    return mixer["mode"] == "grayscale" or any(mixer["hue"]) or any(mixer["saturation"]) or any(mixer["luminance"])


def color_patch_expectation(patch, before, after):
    """S10: what a command's patch must have done to the recipe (V150) and the history label it must carry (V151).
    `before` and `after` are parsed recipes (the base and the created revision). Returns (problems, label)."""
    problems = []
    if not isinstance(patch, dict) or len(patch) != 1:
        return ["the intent has no single patch"], None
    (kind, body), = patch.items()
    # Rehearsal: "nothing else" also covers the S08/S13/S14 operations.
    others_equal = before["hundredths"] == after["hundredths"] and before["tone"] == after["tone"] \
        and all(before.get(key) == after.get(key) for key in ("whiteBalance", "sharpen", "noiseReduction", "detailBand", "curve", "grade", "vignette", "grain", "crop",
                                                         "lensProfile", "lensManual"))
    if not others_equal:
        problems.append("exposure, Basic tone or another operation changed")
    # S12: an S10 patch never touches the color grading.
    if before["grade"] != after["grade"]:
        problems.append("the color grading changed")
    label = None
    if kind == "setPresence":
        field = body.get("field")
        if field not in PRESENCE_FIELDS:
            return problems + ["unknown presence field"], None
        other = [f for f in PRESENCE_FIELDS if f != field][0]
        if after["presence"][field] != body.get("value") or after["presence"][other] != before["presence"][other]:
            problems.append("presence is not the base with exactly this field set")
        if after["mixer"] != before["mixer"]:
            problems.append("the color mixer changed")
        label = PRESENCE_LABELS[field]
    elif kind in ("setMixer", "resetMixer", "applyTargeted", "setTreatment"):
        if after["presence"] != before["presence"]:
            problems.append("presence changed")
        expected = {key: (list(value) if isinstance(value, list) else value) for key, value in before["mixer"].items()}
        if kind == "setTreatment":
            mode = body.get("mode")
            if mode not in MIXER_MODES:
                return problems + ["unknown treatment"], None
            expected["mode"] = mode
            label = TREATMENT_LABELS[mode]
        else:
            field = body.get("field")
            if field not in MIXER_FIELDS:
                return problems + ["unknown mixer field"], None
            if kind == "setMixer":
                band = body.get("band")
                if band not in MIXER_BANDS:
                    return problems + ["unknown band"], None
                expected[field][MIXER_BANDS.index(band)] = body.get("value")
                label = f"{BAND_LABELS[band]} {MIXER_FIELD_LABELS[field]}"
            elif kind == "resetMixer":
                expected[field] = [0] * 8
                label = f"Reset {MIXER_FIELD_LABELS[field]}"
            else:
                values = body.get("values")
                dominant = body.get("dominant")
                if not isinstance(values, list) or not 1 <= len(values) <= 2 or dominant not in MIXER_BANDS:
                    return problems + ["a targeted change sets one or two bands and names its dominant band"], None
                indexes = []
                for entry in values:
                    if not isinstance(entry, dict) or entry.get("band") not in MIXER_BANDS:
                        return problems + ["unknown band in a targeted change"], None
                    index = MIXER_BANDS.index(entry["band"])
                    indexes.append(index)
                    expected[field][index] = entry.get("value")
                if len(indexes) == 2 and (indexes[1] - indexes[0]) % 8 not in (1, 7):
                    problems.append("a targeted change set two bands that are not neighbors")
                label = f"Targeted: {BAND_LABELS[dominant]} {MIXER_FIELD_LABELS[field]}"
        if after["mixer"] != expected:
            problems.append(f"the color mixer is not the base with exactly the {kind} patch applied")
    else:
        return None, None  # not an S10 patch
    return problems, label


# --- S12: colorGrade v1 (S10-S15 operator sheets 0.10 and 3; ADR-053 item 2), written here from the sheets ---
def default_grade():
    return {"shadows": {"hue": 0, "sat": 0, "lum": 0}, "midtones": {"hue": 0, "sat": 0, "lum": 0},
            "highlights": {"hue": 0, "sat": 0, "lum": 0}, "global": {"hue": 0, "sat": 0, "lum": 0}, "balance": 0,
            "blending": GRADE_DEFAULT_BLENDING}


def parse_grade(params):
    """colorGrade v1: exactly {balance, blending, global, highlights, midtones, shadows}; each range exactly {hue, lum, sat}
    with hue 0...359, sat 0...100, lum -100...100; balance -100...100; blending 0...100; never every value at its default
    (blending 50, everything else 0)."""
    if set(params) != set(GRADE_RANGES) | {"balance", "blending"}:
        raise RecipeError("colorGrade params are not exactly the six fields")
    out = {}
    for name in GRADE_RANGES:
        values = params[name]
        if not isinstance(values, dict) or set(values) != set(GRADE_LIMITS_RANGE):
            raise RecipeError(f"colorGrade {name} is not exactly {{hue, lum, sat}}")
        for component, (low, high) in GRADE_LIMITS_RANGE.items():
            if type(values[component]) is not int or not low <= values[component] <= high:
                raise RecipeError(f"colorGrade {name} {component} is not an integer within {low}...{high}")
        out[name] = {component: values[component] for component in ("hue", "sat", "lum")}
    for name, (low, high) in (("balance", (-100, 100)), ("blending", (0, 100))):
        if type(params[name]) is not int or not low <= params[name] <= high:
            raise RecipeError(f"colorGrade {name} is not an integer within {low}...{high}")
        out[name] = params[name]
    if out == default_grade():
        raise RecipeError("colorGrade with every value at its default")
    return out


def grade_renders(grade):
    """Render identity (operator sheet 0.6): a node only when a saturation or a luminance is not 0."""
    return any(grade[name]["sat"] != 0 or grade[name]["lum"] != 0 for name in GRADE_RANGES)


def grade_patch_expectation(patch, before, after):
    """S12: what an edit.grade command's patch must have done to the recipe (V126) and the history label it must carry
    (V127). `before` and `after` are parsed recipes (the base and the created revision). Returns (problems, label);
    (None, None) when the patch is not an S12 patch."""
    if not isinstance(patch, dict) or len(patch) != 1:
        return ["the intent has no single patch"], None
    (kind, body), = patch.items()
    if kind != "setGrade":
        return None, None
    problems = []
    # Rehearsal: also the S08/S11/S13/S14 operations.
    for key, name in (("hundredths", "exposure"), ("tone", "Basic tone"), ("presence", "presence"), ("mixer", "the color mixer"),
                      ("whiteBalance", "white balance"), ("sharpen", "sharpening"), ("noiseReduction", "noise reduction"),
                      ("detailBand", "Clarity/Texture"), ("curve", "the tone curve"), ("vignette", "the vignette"),
                      ("grain", "grain"), ("crop", "the crop"), ("lensProfile", "the lens profile correction"),
                      ("lensManual", "the manual lens correction")):
        if before.get(key) != after.get(key):
            problems.append(f"{name} changed")
    field, value = body.get("field") if isinstance(body, dict) else None, body.get("value") if isinstance(body, dict) else None
    expected = {key: (dict(entry) if isinstance(entry, dict) else entry) for key, entry in before["grade"].items()}
    if field in ("balance", "blending"):
        expected[field] = value
        label = GRADE_FIELD_LABELS[field]
    else:
        parts = field.split(".") if isinstance(field, str) else []
        if len(parts) != 2 or parts[0] not in GRADE_RANGES or parts[1] not in GRADE_LIMITS_RANGE:
            return problems + ["unknown color grading field"], None
        expected[parts[0]][parts[1]] = value
        label = f"{GRADE_RANGE_LABELS[parts[0]]} {GRADE_COMPONENT_LABELS[parts[1]]}"
    if type(value) is not int:
        problems.append("the patch value is not an integer")
    if after["grade"] != expected:
        problems.append("the color grading is not the base with exactly this field set")
    return problems, label


def verify_s12(connection, report, facts, parsed):
    """S12 checks on the recipes V33 parsed (`parsed`: revision id -> content):

    V126  every edit.grade command changed exactly the one field its intent's patch names, to the patch's value, against
          its base revision (one range's hue, saturation or luminance; the Balance; the Blending), and nothing else.
    V127  the history label of each such command is the label derived here from its patch ("Shadows Hue", "Global
          Luminance", "Color Grading Balance", "Color Grading Blending").
    V128  recipe identity versus render identity (operator sheet 0.6): a stored colorGrade operation is never all
          defaults (Blending 50, everything else 0) and is only in graph-3 recipes; a grading that is stored without a
          render node (hues, a Balance or a Blending while every saturation and luminance is 0) is counted, not rejected.
    """
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    parents = {revision: parent for revision, parent in rows("SELECT revision_id, parent_revision FROM revisions")}
    labels = {}
    for command, label in rows("SELECT command_id, label FROM history_events"):
        labels.setdefault(command, []).append(label)
    patch_problems, label_problems = [], []
    count = 0
    for command, kind, intent in rows("SELECT command_id, kind, intent FROM commands"):
        if kind not in S12_KINDS:
            continue
        count += 1
        cid = hexid(command)
        created = [revision for (revision,) in rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)]
        try:
            document = strict_json(intent)
        except RecipeError as error:
            patch_problems.append({"command": cid, "problem": f"intent: {error}"})
            continue
        # ADR-140 rebase (orchestrator 2026-11-22): an intent that is not an object, or has no single patch, is reported,
        # never a crash.
        patch = document.get("patch") if isinstance(document, dict) else None
        if not isinstance(patch, dict) or len(patch) != 1:
            patch_problems.append({"command": cid, "kind": kind, "problem": "the intent has no single patch"})
            continue
        if len(created) != 1 or created[0] not in parsed or parents.get(created[0]) not in parsed:
            patch_problems.append({"command": cid, "problem": "the command's revision or its base did not parse"})
            continue
        problems, label = grade_patch_expectation(patch, parsed[parents[created[0]]], parsed[created[0]])
        if problems is None:
            patch_problems.append({"command": cid, "problem": f"{kind} carries a patch that is not setGrade"})
            continue
        for problem in problems:
            patch_problems.append({"command": cid, "kind": kind, "problem": problem})
        if label is not None and labels.get(command) != [label]:
            label_problems.append({"command": cid, "expected": label, "found": labels.get(command)})
    # A setGrade patch under another Develop edit kind is a fault too (a recovered gesture's intent carries no patch).
    for command, kind, intent in rows("SELECT command_id, kind, intent FROM commands"):
        if kind not in {"edit.exposure"} | S09_KINDS | S10_KINDS:
            continue
        try:
            document = strict_json(intent)
        except RecipeError:
            continue
        patch = document.get("patch") if isinstance(document, dict) else None
        if isinstance(patch, dict) and "setGrade" in patch:
            patch_problems.append({"command": hexid(command), "problem": f"patch setGrade under kind {kind}"})
    report.check("V126-grade-edit-patches", "every edit.grade command changed exactly the one color grading field its patch names "
                 "(a range's hue, saturation or luminance; Balance; Blending) against its base, and nothing else",
                 not patch_problems, [], patch_problems[:20])
    report.check("V127-grade-edit-labels", "the history label of every edit.grade command is the label of its patch", not label_problems,
                 [], label_problems[:20])
    identity_problems = []
    with_grade = stored_inert = 0
    for revision, content in parsed.items():
        has_grade = content["grade"] != default_grade()
        with_grade += has_grade
        if has_grade and content["graph"] != 3:
            identity_problems.append({"revision": hexid(revision), "problem": "colorGrade in a recipe that is not graph 3"})
        if has_grade and not grade_renders(content["grade"]):
            stored_inert += 1
    facts["s12Recipes"] = {"withColorGrade": with_grade, "gradeStoredWithoutNode": stored_inert, "commands": {"edit.grade": count}}
    report.check("V128-grade-recipe-identity", "colorGrade is stored only in graph-3 recipes and never with every value at its default; "
                 "a grading stored without a render node is allowed and counted", not identity_problems, [], identity_problems[:20])


def recipe_outline(data):
    """Returns (graphVersion, [operation id, ...]) of recipe bytes read leniently (plain JSON), or None when the
    bytes are not a JSON object with an operations list. V76/V77 use it so that an order or availability fault
    is named even when parse_recipe stops earlier for another reason."""
    try:
        document = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError, RecursionError):
        return None
    if not isinstance(document, dict) or not isinstance(document.get("operations"), list):
        return None
    names = [operation.get("id") if isinstance(operation, dict) else None for operation in document["operations"]]
    return document.get("graphVersion"), names


def tone_range_problems(data):
    """V75: the faults of the basicTone operation of recipe bytes read leniently: a field missing, not an integer or
    outside -100...100 (Highlights and Shadows included: every field is an ordinary value since S09b)."""
    try:
        document = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError, RecursionError):
        return []
    faults = []
    operations = document.get("operations") if isinstance(document, dict) else None
    for operation in operations if isinstance(operations, list) else []:
        if not isinstance(operation, dict) or operation.get("id") != "basicTone":
            continue
        params = operation.get("params")
        for field in TONE_FIELDS:
            value = params.get(field) if isinstance(params, dict) else None
            if type(value) is not int or not -100 <= value <= 100:
                faults.append(f"basicTone {field} is not an integer within ±100")
    return faults


def graph_slot_problems(graph, names):
    """The V76 faults of one recipe outline: an undeclared id, a duplicate or an order other than the canonical
    one, or an operation its graph version does not have."""
    faults = []
    last = -1
    for name in names:
        if not isinstance(name, str) or name not in GRAPH_ORDER:
            faults.append("undeclared operation")
            continue
        if GRAPH_ORDER[name] <= last:
            faults.append(f"{name} is duplicated or out of the canonical order")
        last = max(last, GRAPH_ORDER[name])
        if type(graph) is not int or GRAPH_SINCE[name] > graph:
            faults.append(f"{name} is not an operation of graph {graph}")
    return faults


# --- Artifact containers with an independent reader --------------------------------------

# PEALPHA v1 (ADR-042, document 30) is decoded by `pealpha_reader.py`, written from document
# 30 independently of the Swift codec (ADR-042 item 6). Its interface:
#   pealpha_reader.read_pealpha(data: bytes) -> {"width", "height", "manifest": bytes,
#                                                "coverage": bytes (row-major Float32 LE)}
#   raising ValueError (or a subclass) for every rejected file.
# Until that module exists, a pealpha artifact is a V40 problem ("no independent reader"), so a
# run can never pass V40 without an independent decode.
try:
    import pealpha_reader  # noqa: E402  (same folder; optional until it is committed)
except ImportError:  # pragma: no cover - reported through V40
    pealpha_reader = None


def decode_pealpha(data):
    """Returns (width, height, SHA-256 hex of the decoded row-major Float32 LE coverage)."""
    if pealpha_reader is None:
        raise ValueError("no independent reader: Tests/IndependentVerifier/pealpha_reader.py is not present")
    decoded = pealpha_reader.read_pealpha(data)
    return decoded["width"], decoded["height"], hashlib.sha256(decoded["coverage"]).hexdigest()


INDEPENDENT_READERS = {("pealpha", 1): decode_pealpha}
# S23c: kept Lightroom previews (JPEG) and Smart Previews (DNG/TIFF) are checked by their magic, not decoded as masks.
LIGHTROOM_MEDIA_MAGIC = {("lr-preview-jpeg", 1): (b"\xff\xd8\xff",), ("lr-smart-preview-dng", 1): (b"II*\x00", b"MM\x00*")}


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.digest()


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def white_balance_command_problems(intent, label, recipe, parent_recipe):
    """The V120 faults of one edit.whiteBalance command: `intent` is its parsed intent, `label` its history
    label, `recipe` and `parent_recipe` the parsed recipes (parse_recipe) of the revision it created and of
    that revision's parent (None when a recipe did not parse; V33 reports that)."""
    faults = []
    patch = intent.get("patch") if isinstance(intent, dict) else None
    payload = patch.get("setWhiteBalance") if isinstance(patch, dict) else None
    if not isinstance(payload, dict) or set(patch) != {"setWhiteBalance"}:
        return ["the intent's patch is not a setWhiteBalance"]
    change, mode = payload.get("change"), payload.get("mode")
    if change not in WB_CHANGE_LABELS:
        return [f"unknown change {change!r}"]
    if label != WB_CHANGE_LABELS[change]:
        faults.append(f"history label {label!r} is not {WB_CHANGE_LABELS[change]!r}")
    if mode == "asShot":
        expected = None
        if set(payload) != {"change", "mode"}:
            faults.append("an As Shot patch carries numbers")
    elif mode in WB_MODES and type(payload.get("temperature")) is int and type(payload.get("tint")) is int \
            and set(payload) == {"change", "mode", "temperature", "tint"}:
        expected = {"mode": mode, "temperature": payload["temperature"], "tint": payload["tint"]}
    else:
        return faults + ["the patch is not asShot, or custom/auto with an integer temperature and tint"]
    # The change and the stored mode agree: only "As Shot" removes on purpose (a row's reset may also return
    # to As Shot); only Auto stores mode auto; a row or the picker stores custom.
    if change == "asShot" and mode != "asShot":
        faults.append("change asShot with an explicit setting")
    if change == "auto" and mode != "auto":
        faults.append("change auto without mode auto")
    if change in ("temperature", "tint", "picker") and mode == "auto":
        faults.append(f"change {change} stored mode auto")
    if change == "picker" and mode != "custom":
        faults.append("a pick did not store custom")
    if (change == "auto") != (intent.get("autoWhiteBalanceAlgorithm") is not None):
        faults.append("autoWhiteBalanceAlgorithm is present exactly for change auto")
    if recipe is not None and recipe["whiteBalance"] != expected:
        faults.append("the committed recipe's white balance is not the patch's")
    if recipe is not None and parent_recipe is not None:
        if recipe["hundredths"] != parent_recipe["hundredths"] or recipe["tone"] != parent_recipe["tone"] \
                or recipe["artifacts"] != parent_recipe["artifacts"] or recipe.get("sharpen") != parent_recipe.get("sharpen") \
                or recipe.get("noiseReduction") != parent_recipe.get("noiseReduction") \
                or recipe.get("detailBand") != parent_recipe.get("detailBand") \
                or recipe.get("presence") != parent_recipe.get("presence") or recipe.get("mixer") != parent_recipe.get("mixer") \
                or recipe.get("curve") != parent_recipe.get("curve") or recipe.get("grade") != parent_recipe.get("grade") \
                or recipe.get("vignette") != parent_recipe.get("vignette") or recipe.get("grain") != parent_recipe.get("grain") \
                or recipe.get("crop") != parent_recipe.get("crop") \
                or recipe.get("lensProfile") != parent_recipe.get("lensProfile") or recipe.get("lensManual") != parent_recipe.get("lensManual") \
                or recipe.get("detailBandVersion") != parent_recipe.get("detailBandVersion"):
            faults.append("the command changed something other than the white balance")
        if recipe["whiteBalance"] == parent_recipe["whiteBalance"]:
            faults.append("the command created a revision without changing the white balance")
    return faults


def verify_white_balance(rows, report, facts, parsed, revisions):
    """S08 checks V120–V122 (numbers chosen above every number in use, so they collide with no parallel
    slice): the edit.whiteBalance commands against their revisions, and that Auto white balance, which is
    not available in this build (ADR-046 item 4), was never stored."""
    problems = []
    changes = {}
    for command, intent_bytes in rows("SELECT command_id, intent FROM commands WHERE kind = 'edit.whiteBalance'"):
        cid = hexid(command)
        created = rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)
        if len(created) != 1:
            problems.append({"command": cid, "problem": f"created {len(created)} revisions"})
            continue
        revision = created[0][0]
        try:
            intent = strict_json(intent_bytes)
        except RecipeError as error:
            problems.append({"command": cid, "problem": f"intent: {error}"})
            continue
        label = rows("SELECT label FROM history_events WHERE command_id = ?", command)
        parent = revisions.get(revision, (None, None, None))[1]
        patch = intent.get("patch", {}) if isinstance(intent, dict) else {}
        change = patch.get("setWhiteBalance", {}).get("change") if isinstance(patch.get("setWhiteBalance"), dict) else None
        changes[change] = changes.get(change, 0) + 1
        for fault in white_balance_command_problems(intent, label[0][0] if len(label) == 1 else None, parsed.get(revision),
                                                    parsed.get(parent)):
            problems.append({"command": cid, "problem": fault})
    facts["s08WhiteBalance"] = {"commands": sum(changes.values()), "changes": {str(k): v for k, v in sorted(changes.items(), key=str)}}
    report.check("V120-white-balance-commands", "every edit.whiteBalance command made one revision whose white balance is its "
                 "patch's (As Shot removes the operation), changed nothing else, and carries the label of its change",
                 not problems, [], problems[:20])

    # V121: a revision's white balance differs from its parent's only through a command that may change it
    # (edit.whiteBalance, a recovered gesture, a snapshot, a preset: INT-3 maps every Beta 1 operator, and V-P3
    # checks a preset's applied values against the independent oracle); every other revision copies it.
    creator_kind = dict(rows("SELECT r.revision_id, c.kind FROM revisions r JOIN commands c ON c.command_id = r.command_id"))
    drift = []
    for revision, content in parsed.items():
        parent = revisions.get(revision, (None, None, None))[1]
        if parent is None or parent not in parsed:
            continue
        if content["whiteBalance"] != parsed[parent]["whiteBalance"] \
                and creator_kind.get(revision) not in ("edit.whiteBalance", "edit.recover", "snapshot.apply") \
                and creator_kind.get(revision) not in DEVELOP_BATCH_KINDS | S22A_KINDS:
            drift.append({"revision": hexid(revision), "kind": creator_kind.get(revision)})
    report.check("V121-white-balance-provenance", "a revision's white balance differs from its parent's only when an "
                 "edit.whiteBalance, edit.recover, snapshot.apply or develop.applyPreset command or a develop batch created it", not drift, [], drift[:20])

    # V122: Auto white balance is not available in this build: no stored recipe has mode auto and no
    # command has change auto (remove this check when AWB-v1 ships).
    stored_auto = [hexid(revision) for revision, content in parsed.items()
                   if content["whiteBalance"] is not None and content["whiteBalance"]["mode"] == "auto"]
    report.check("V122-no-auto-white-balance", "no stored recipe has white balance mode auto and no command has change auto "
                 "(Auto white balance is disabled in this build)", not stored_auto and not changes.get("auto"), [],
                 {"revisions": stored_auto[:20], "autoCommands": changes.get("auto", 0)})


def detail_values(recipe, operation):
    """The field values of `sharpen` or `noiseReduction` in a parsed recipe, defaults filled in (an absent
    operation is every field at its default)."""
    fields = SHARPEN_FIELDS if operation == "sharpen" else NOISE_FIELDS
    stored = recipe.get(operation) or {}
    return {field: stored.get(field, default) for field, (_, _, default) in fields.items()}


def detail_command_problems(kind, intent, label, recipe, parent_recipe):
    """The V132 faults of one edit.detail or edit.noise command: `intent` is its parsed intent, `label` its
    history label, `recipe` and `parent_recipe` the parsed recipes of the revision it created and of that
    revision's parent (None when a recipe did not parse; V33 reports that)."""
    key, operation, fields, labels = (("setSharpen", "sharpen", SHARPEN_FIELDS, SHARPEN_LABELS) if kind == "edit.detail"
                                      else ("setNoiseReduction", "noiseReduction", NOISE_FIELDS, NOISE_LABELS))
    patch = intent.get("patch") if isinstance(intent, dict) else None
    payload = patch.get(key) if isinstance(patch, dict) else None
    if not isinstance(payload, dict) or set(patch) != {key} or set(payload) != {"field", "value"}:
        return [f"the intent's patch is not a {key} with a field and a value"]
    field, value = payload["field"], payload["value"]
    if field not in fields:
        return [f"unknown field {field!r}"]
    low, high, _ = fields[field]
    faults = []
    if type(value) is not int or not low <= value <= high:
        faults.append(f"value {value!r} is not an integer within {low}…{high}")
    if label != labels[field]:
        faults.append(f"history label {label!r} is not {labels[field]!r}")
    if operation == "noiseReduction" and field in NOISE_RESERVED_FIELDS:
        faults.append(f"{field} has no method in this build: no command may set it")
    if recipe is not None and detail_values(recipe, operation)[field] != value:
        faults.append("the committed recipe's field is not the patch's value")
    if recipe is not None and parent_recipe is not None:
        before, after = detail_values(parent_recipe, operation), detail_values(recipe, operation)
        if any(after[name] != before[name] for name in fields if name != field):
            faults.append("the command changed another field of the operation")
        if after[field] == before[field]:
            faults.append("the command created a revision without changing its field")
        other = "noiseReduction" if operation == "sharpen" else "sharpen"
        if recipe["hundredths"] != parent_recipe["hundredths"] or recipe["tone"] != parent_recipe["tone"] \
                or recipe["artifacts"] != parent_recipe["artifacts"] or recipe["whiteBalance"] != parent_recipe["whiteBalance"] \
                or recipe.get(other) != parent_recipe.get(other) or recipe.get("detailBand") != parent_recipe.get("detailBand") \
                or recipe.get("presence") != parent_recipe.get("presence") or recipe.get("mixer") != parent_recipe.get("mixer") \
                or recipe.get("curve") != parent_recipe.get("curve") or recipe.get("grade") != parent_recipe.get("grade") \
                or recipe.get("vignette") != parent_recipe.get("vignette") or recipe.get("grain") != parent_recipe.get("grain") \
                or recipe.get("crop") != parent_recipe.get("crop") \
                or recipe.get("lensProfile") != parent_recipe.get("lensProfile") or recipe.get("lensManual") != parent_recipe.get("lensManual") \
                or recipe.get("detailBandVersion") != parent_recipe.get("detailBandVersion"):
            faults.append("the command changed something other than its operation")
    return faults


def verify_detail(rows, report, facts, parsed, revisions):
    """S13 checks V132–V135: the edit.detail and edit.noise commands against their revisions, the provenance
    of sharpening and noise-reduction changes, the reserved noise-reduction fields, and the decoder rule of
    Luminance noise reduction (ADR-060 item 2)."""
    problems = []
    counts = {}
    for kind in sorted(S13_KINDS):
        for command, intent_bytes in rows("SELECT command_id, intent FROM commands WHERE kind = ?", kind):
            cid = hexid(command)
            created = rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)
            if len(created) != 1:
                problems.append({"command": cid, "problem": f"created {len(created)} revisions"})
                continue
            revision = created[0][0]
            try:
                intent = strict_json(intent_bytes)
            except RecipeError as error:
                problems.append({"command": cid, "problem": f"intent: {error}"})
                continue
            label = rows("SELECT label FROM history_events WHERE command_id = ?", command)
            parent = revisions.get(revision, (None, None, None))[1]
            patch = intent.get("patch", {}) if isinstance(intent, dict) else {}
            payload = patch.get("setSharpen" if kind == "edit.detail" else "setNoiseReduction") if isinstance(patch, dict) else None
            field = payload.get("field") if isinstance(payload, dict) else None
            counts[f"{kind}:{field}"] = counts.get(f"{kind}:{field}", 0) + 1
            for fault in detail_command_problems(kind, intent, label[0][0] if len(label) == 1 else None, parsed.get(revision),
                                                 parsed.get(parent)):
                problems.append({"command": cid, "kind": kind, "problem": fault})
    facts["s13Detail"] = {"commands": sum(counts.values()), "fields": dict(sorted(counts.items())),
                          "withSharpen": sum(1 for c in parsed.values() if c.get("sharpen") is not None),
                          "withNoiseReduction": sum(1 for c in parsed.values() if c.get("noiseReduction") is not None)}
    report.check("V132-detail-commands", "every edit.detail and edit.noise command made one revision in which exactly its "
                 "field has its value, changed nothing else, and carries that field's history label", not problems, [], problems[:20])

    # V133: a revision's sharpening (noise reduction) differs from its parent's only through an edit.detail
    # (edit.noise) command, a recovered gesture, a snapshot or a preset (V-P3 checks its values); every other
    # revision copies it.
    creator_kind = dict(rows("SELECT r.revision_id, c.kind FROM revisions r JOIN commands c ON c.command_id = r.command_id"))
    drift = []
    for revision, content in parsed.items():
        parent = revisions.get(revision, (None, None, None))[1]
        if parent is None or parent not in parsed:
            continue
        for operation, kind in (("sharpen", "edit.detail"), ("noiseReduction", "edit.noise")):
            if content.get(operation) != parsed[parent].get(operation) \
                    and creator_kind.get(revision) not in (kind, "edit.recover", "snapshot.apply") \
                    and creator_kind.get(revision) not in DEVELOP_BATCH_KINDS | S22A_KINDS:
                drift.append({"revision": hexid(revision), "operation": operation, "kind": creator_kind.get(revision)})
    report.check("V133-detail-provenance", "a revision's sharpen (noiseReduction) differs from its parent's only when an "
                 "edit.detail (edit.noise), edit.recover, snapshot.apply or develop.applyPreset command or a develop batch created it", not drift, [], drift[:20])

    # V134: Luminance Detail, Color Detail and Color Smoothness have no method in this build: every stored
    # recipe keeps their defaults (the app refuses to write another value).
    reserved = []
    for revision, content in parsed.items():
        values = detail_values(content, "noiseReduction")
        changed = [field for field in NOISE_RESERVED_FIELDS if values[field] != NOISE_FIELDS[field][2]]
        if changed:
            reserved.append({"revision": hexid(revision), "fields": changed})
    report.check("V134-noise-reserved-fields", "no revision has a Luminance Detail, Color Detail or Color Smoothness value "
                 "other than its default (no method in this build)", not reserved, [], reserved[:20])

    # V135: Luminance noise reduction is enabled for provider decoder 8 only (ADR-060 item 2): a stored
    # recipe with a Luminance value other than 0 is pinned to that decoder.
    wrong_decoder = []
    for revision, content in parsed.items():
        if detail_values(content, "noiseReduction")["luminance"] != NOISE_FIELDS["luminance"][2] \
                and not (content["pinned"] and content["decoder"] in NOISE_LUMINANCE_DECODERS):
            wrong_decoder.append({"revision": hexid(revision), "decoder": content["decoder"]})
    report.check("V135-luminance-noise-decoder", "every revision with a Luminance noise reduction value is pinned to provider "
                 f"decoder {' or '.join(NOISE_LUMINANCE_DECODERS)}", not wrong_decoder, [], wrong_decoder[:20])


def detail_band_values(recipe):
    """Clarity and Texture of a parsed recipe, 0 filled in (an absent operation is both at 0)."""
    stored = recipe.get("detailBand") or {}
    return {field: stored.get(field, default) for field, (_, _, default) in DETAIL_BAND_FIELDS.items()}


def detail_band_command_problems(intent, label, recipe, parent_recipe):
    """The V136 faults of one edit.detailBand command: `intent` is its parsed intent, `label` its history
    label, `recipe` and `parent_recipe` the parsed recipes of the revision it created and of its parent
    (None when a recipe did not parse; V33 reports that)."""
    patch = intent.get("patch") if isinstance(intent, dict) else None
    payload = patch.get("setDetailBand") if isinstance(patch, dict) else None
    if not isinstance(payload, dict) or set(patch) != {"setDetailBand"} or set(payload) != {"field", "value"}:
        return ["the intent's patch is not a setDetailBand with a field and a value"]
    field, value = payload["field"], payload["value"]
    if field not in DETAIL_BAND_FIELDS:
        return [f"unknown field {field!r}"]
    low, high, _ = DETAIL_BAND_FIELDS[field]
    faults = []
    if type(value) is not int or not low <= value <= high:
        faults.append(f"value {value!r} is not an integer within {low}…{high}")
    if label != DETAIL_BAND_LABELS[field]:
        faults.append(f"history label {label!r} is not {DETAIL_BAND_LABELS[field]!r}")
    if recipe is not None and detail_band_values(recipe)[field] != value:
        faults.append("the committed recipe's field is not the patch's value")
    if recipe is not None and parent_recipe is not None:
        before, after = detail_band_values(parent_recipe), detail_band_values(recipe)
        if any(after[name] != before[name] for name in DETAIL_BAND_FIELDS if name != field):
            faults.append("the command changed the other field")
        if after[field] == before[field]:
            faults.append("the command created a revision without changing its field")
        if recipe["hundredths"] != parent_recipe["hundredths"] or recipe["tone"] != parent_recipe["tone"] \
                or recipe["artifacts"] != parent_recipe["artifacts"] or recipe["whiteBalance"] != parent_recipe["whiteBalance"] \
                or recipe.get("sharpen") != parent_recipe.get("sharpen") \
                or recipe.get("noiseReduction") != parent_recipe.get("noiseReduction") \
                or recipe.get("presence") != parent_recipe.get("presence") or recipe.get("mixer") != parent_recipe.get("mixer") \
                or recipe.get("curve") != parent_recipe.get("curve") or recipe.get("grade") != parent_recipe.get("grade") \
                or recipe.get("vignette") != parent_recipe.get("vignette") or recipe.get("grain") != parent_recipe.get("grain") \
                or recipe.get("crop") != parent_recipe.get("crop") \
                or recipe.get("lensProfile") != parent_recipe.get("lensProfile") or recipe.get("lensManual") != parent_recipe.get("lensManual"):
            faults.append("the command changed something other than Clarity or Texture")
    return faults


def verify_detail_band(connection, rows, report, facts, parsed, revisions):
    """S14 checks V136–V138: the edit.detailBand commands against their revisions, the provenance of Clarity
    and Texture changes, and (ADR-130) Dehaze only as `dehaze` version 1 in every stored recipe and checkpoint, with
    `edit.dehaze` its only command kind."""
    problems = []
    counts = {}
    for command, intent_bytes in rows("SELECT command_id, intent FROM commands WHERE kind = ?", "edit.detailBand"):
        cid = hexid(command)
        created = rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)
        if len(created) != 1:
            problems.append({"command": cid, "problem": f"created {len(created)} revisions"})
            continue
        revision = created[0][0]
        try:
            intent = strict_json(intent_bytes)
        except RecipeError as error:
            problems.append({"command": cid, "problem": f"intent: {error}"})
            continue
        label = rows("SELECT label FROM history_events WHERE command_id = ?", command)
        parent = revisions.get(revision, (None, None, None))[1]
        patch = intent.get("patch", {}) if isinstance(intent, dict) else {}
        payload = patch.get("setDetailBand") if isinstance(patch, dict) else None
        field = payload.get("field") if isinstance(payload, dict) else None
        counts[str(field)] = counts.get(str(field), 0) + 1
        for fault in detail_band_command_problems(intent, label[0][0] if len(label) == 1 else None, parsed.get(revision),
                                                  parsed.get(parent)):
            problems.append({"command": cid, "problem": fault})
    facts["s14DetailBand"] = {"commands": sum(counts.values()), "fields": dict(sorted(counts.items())),
                              "withDetailBand": sum(1 for c in parsed.values() if c.get("detailBand") is not None)}
    report.check("V136-detailband-commands", "every edit.detailBand command made one revision in which exactly its field "
                 "(Clarity or Texture) has its value, changed nothing else, and carries that field's history label",
                 not problems, [], problems[:20])

    # V137: a revision's Clarity/Texture differs from its parent's only through an edit.detailBand command, a
    # recovered gesture, a snapshot, a preset (V-P3 checks its values) or a develop batch (Paste/Sync/Reset…, whose items V100/V101/V109 check row by
    # row; lease 12: a pasted Clarity was flagged before); every other revision copies it. V121 and V133 likewise.
    creator_kind = dict(rows("SELECT r.revision_id, c.kind FROM revisions r JOIN commands c ON c.command_id = r.command_id"))
    drift = []
    for revision, content in parsed.items():
        parent = revisions.get(revision, (None, None, None))[1]
        if parent is None or parent not in parsed:
            continue
        if (content.get("detailBand"), content.get("detailBandVersion")) \
                != (parsed[parent].get("detailBand"), parsed[parent].get("detailBandVersion")) \
                and creator_kind.get(revision) not in ("edit.detailBand", "edit.recover", "snapshot.apply") \
                and creator_kind.get(revision) not in DEVELOP_BATCH_KINDS | S22A_KINDS:
            drift.append({"revision": hexid(revision), "kind": creator_kind.get(revision)})
    report.check("V137-detailband-provenance", "a revision's detailBand differs from its parent's only when an edit.detailBand, "
                 "edit.recover, snapshot.apply or develop.applyPreset command or a develop batch created it", not drift, [], drift[:20])

    # V138 (ADR-130): every stored recipe or checkpoint that mentions the dehaze operation carries it as version 1 with a
    # valid amount (parsed independently here: checkpoints are not V33's), and the only command kind naming Dehaze is
    # edit.dehaze.
    found = []
    # B1-A review item 17: only a schema without recovery_checkpoints may skip that table; any other query error (a
    # missing revisions table, a renamed column, an unreadable row) is a failure of this check, never a note.
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    query_errors = []
    for table, key, column in (("revisions", "revision_id", "recipe"), ("recovery_checkpoints", "gesture_id", "recipe")):
        if table == "recovery_checkpoints" and table not in tables:
            facts.setdefault("s14Notes", []).append(f"{table}: not in this schema (searched no checkpoints)")
            continue
        try:
            for ident, data in rows(f"SELECT {key}, {column} FROM {table}"):
                if data is not None and b'"id":"dehaze"' in bytes(data):
                    fault = dehaze_fault(bytes(data))
                    if fault is not None:
                        found.append({"table": table, "row": hexid(ident), "problem": fault})
        except Exception as error:  # noqa: BLE001 - every query error fails V138
            query_errors.append({"table": table, "error": f"{type(error).__name__}: {error}"})
    found.extend({"queryError": entry} for entry in query_errors)
    dehaze_commands = [kind for (kind,) in rows("SELECT DISTINCT kind FROM commands")
                       if "dehaze" in str(kind).lower() and kind != "edit.dehaze"]
    found.extend({"commandKind": kind} for kind in dehaze_commands)
    facts["s14Dehaze"] = {"withDehaze": sum(1 for c in parsed.values() if c.get("dehaze") is not None)}
    report.check("V138-dehaze-v1", "every stored recipe or checkpoint carries Dehaze only as dehaze version 1 with a non-zero amount "
                 "within ±100, and edit.dehaze is the only Dehaze command kind (ADR-130)", not found, [], found[:20])


def dehaze_fault(data):
    """ADR-130: why a recipe's dehaze element is not `{"id":"dehaze","params":{"amount":N},"version":1}` with N a non-zero
    integer within ±100, or None."""
    try:
        document = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return "not JSON"
    operations = document.get("operations") if isinstance(document, dict) else None
    if not isinstance(operations, list):
        return "no operations array"
    elements = [o for o in operations if isinstance(o, dict) and o.get("id") == "dehaze"]
    if len(elements) != 1:
        return f"{len(elements)} dehaze elements"
    element = elements[0]
    params = element.get("params")
    if element.get("version") not in DEHAZE_VERSIONS or type(element.get("version")) is not int:
        return f"dehaze version {element.get('version')!r} is not rendered by the app under test"
    if not isinstance(params, dict) or set(params) != {"amount"}:
        return "dehaze params are not exactly amount"
    amount = params["amount"]
    if type(amount) is not int or amount == 0 or not DEHAZE_RANGE[0] <= amount <= DEHAZE_RANGE[1]:
        return "dehaze amount is not a non-zero integer within ±100"
    return None


def verify_s10(connection, report, facts, parsed):
    """S10 checks on the recipes V33 parsed (`parsed`: revision id -> content):

    V150  every edit.presence / edit.mixer / edit.treatment command changed exactly what its intent's patch says,
          against its base revision: one Presence field; one band, one field's reset or the one or two neighboring
          bands of a targeted drag; or the treatment alone (so a B&W mix survives a round trip through Color).
    V151  the history label of each such command is the label derived here from its patch ("Vibrance", "Orange
          Saturation", "Reset Hue", "Treatment: Black & White", "Targeted: Orange Saturation").
    V152  recipe identity versus render identity (operator sheet 0.6): a stored presence or colorMixer operation is
          never all defaults, is only in graph-3 recipes, and a mixer that is stored without rendering (a B&W mix in
          Color) is counted, not rejected.
    """
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    parents = {revision: parent for revision, parent in rows("SELECT revision_id, parent_revision FROM revisions")}
    labels = {}
    for command, label in rows("SELECT command_id, label FROM history_events"):
        labels.setdefault(command, []).append(label)
    kind_problems, label_problems = [], []
    counts = {kind: 0 for kind in sorted(S10_KINDS)}
    expected_kind = {"setPresence": "edit.presence", "setMixer": "edit.mixer", "resetMixer": "edit.mixer", "applyTargeted": "edit.mixer",
                     "setTreatment": "edit.treatment"}
    for command, kind, intent in rows("SELECT command_id, kind, intent FROM commands"):
        if kind not in S10_KINDS:
            continue
        counts[kind] += 1
        cid = hexid(command)
        created = [revision for (revision,) in rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)]
        try:
            document = strict_json(intent)
        except RecipeError as error:
            kind_problems.append({"command": cid, "problem": f"intent: {error}"})
            continue
        # ADR-140 rebase (orchestrator 2026-11-22): an intent that is not an object, or has no single patch, is reported,
        # never a crash.
        patch = document.get("patch") if isinstance(document, dict) else None
        if not isinstance(patch, dict) or len(patch) != 1:
            kind_problems.append({"command": cid, "kind": kind, "problem": "the intent has no single patch"})
            continue
        if len(created) != 1 or created[0] not in parsed or parents.get(created[0]) not in parsed:
            kind_problems.append({"command": cid, "problem": "the command's revision or its base did not parse"})
            continue
        problems, label = color_patch_expectation(patch, parsed[parents[created[0]]], parsed[created[0]])
        if problems is None:
            kind_problems.append({"command": cid, "problem": f"{kind} carries a patch that is not an S10 patch"})
            continue
        patch_kind = next(iter(patch))
        if expected_kind.get(patch_kind) != kind:
            problems = problems + [f"patch {patch_kind} under kind {kind}"]
        for problem in problems:
            kind_problems.append({"command": cid, "kind": kind, "problem": problem})
        if label is not None and labels.get(command) != [label]:
            label_problems.append({"command": cid, "expected": label, "found": labels.get(command)})
    report.check("V150-color-edit-patches", "every edit.presence / edit.mixer / edit.treatment command changed exactly what its patch "
                 "says against its base (one Presence field; one band, a field reset or a targeted pair of neighbors; the treatment alone)",
                 not kind_problems, [], kind_problems[:20])
    report.check("V151-color-edit-labels", "the history label of every such command is the label of its patch", not label_problems, [],
                 label_problems[:20])
    identity_problems = []
    stored_inert = 0
    with_presence = with_mixer = grayscale = 0
    for revision, content in parsed.items():
        has_presence = any(content["presence"].values())
        has_mixer = content["mixer"] != default_mixer()
        with_presence += has_presence
        with_mixer += has_mixer
        grayscale += content["mixer"]["mode"] == "grayscale"
        if (has_presence or has_mixer) and content["graph"] != 3:
            identity_problems.append({"revision": hexid(revision), "problem": "presence or colorMixer in a recipe that is not graph 3"})
        if has_mixer and not mixer_renders(content["mixer"]):
            stored_inert += 1
    facts["s10Recipes"] = {"withPresence": with_presence, "withColorMixer": with_mixer, "grayscale": grayscale,
                           "mixerStoredWithoutNode": stored_inert, "commands": counts}
    report.check("V152-color-recipe-identity", "presence and colorMixer are stored only in graph-3 recipes and never with every value at "
                 "its default; a mixer stored without a render node is allowed and counted", not identity_problems, [],
                 identity_problems[:20])


def verify_s11(connection, report, facts, parsed):
    """S11 checks on the recipes V33 parsed (`parsed`: revision id -> content):

    V123  every edit.curve command changed exactly what its intent's patch says, against its base revision: the knot
          list of one point curve (setToneCurve), one parametric field (setParametric; a split is kept strictly between
          its neighbors), or one knot of the master curve moved in y or inserted (applyTargetedCurve). Exposure, Basic
          tone, presence and the color mixer are unchanged.
    V124  the history label of each such command is the label derived here from its patch ("Tone Curve", "Red Channel
          Curve", "Curve Highlights", "Curve Midtone Split", "Tone Curve (targeted)").
    V125  recipe identity versus render identity (operator sheet 0.6): a stored toneCurve operation is never all
          defaults and only in graph-3 recipes; every stored knot list is a point curve (2...64 knots, x from 0 to 255
          strictly increasing); a curve stored without rendering (moved splits with every region value 0) is counted,
          not rejected.
    """
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    parents = {revision: parent for revision, parent in rows("SELECT revision_id, parent_revision FROM revisions")}
    labels = {}
    for command, label in rows("SELECT command_id, label FROM history_events"):
        labels.setdefault(command, []).append(label)
    kind_problems, label_problems = [], []
    patches = {"setToneCurve": 0, "setParametric": 0, "applyTargetedCurve": 0}
    for command, kind, intent in rows("SELECT command_id, kind, intent FROM commands"):
        if kind not in S11_KINDS:
            continue
        cid = hexid(command)
        created = [revision for (revision,) in rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)]
        try:
            document = strict_json(intent)
        except RecipeError as error:
            kind_problems.append({"command": cid, "problem": f"intent: {error}"})
            continue
        # ADR-140 P6 (orchestrator 2026-11-22): an intent without a single patch (or not an object) is reported, never a crash.
        patch = document.get("patch") if isinstance(document, dict) else None
        if not isinstance(patch, dict) or len(patch) != 1:
            kind_problems.append({"command": cid, "kind": kind, "problem": "the intent has no single patch"})
            continue
        if len(created) != 1 or created[0] not in parsed or parents.get(created[0]) not in parsed:
            kind_problems.append({"command": cid, "problem": "the command's revision or its base did not parse"})
            continue
        problems, label = curve_patch_expectation(patch, parsed[parents[created[0]]], parsed[created[0]])
        if problems is None:
            kind_problems.append({"command": cid, "problem": f"{kind} carries a patch that is not an S11 patch"})
            continue
        patch_kind = next(iter(patch))
        if patch_kind in patches:
            patches[patch_kind] += 1
        for problem in problems:
            kind_problems.append({"command": cid, "kind": kind, "problem": problem})
        if label is not None and labels.get(command) != [label]:
            label_problems.append({"command": cid, "expected": label, "found": labels.get(command)})
    # An S11 patch under another Develop edit kind is a fault too (a recovered gesture is edit.recover: its revision is
    # checked by V33 like every other, not here).
    for command, kind, intent in rows("SELECT command_id, kind, intent FROM commands"):
        if kind not in {"edit.exposure"} | S09_KINDS | S10_KINDS:
            continue
        try:
            document = strict_json(intent)
        except RecipeError:
            continue
        patch = document.get("patch") if isinstance(document, dict) else None
        if isinstance(patch, dict) and any(name in patches for name in patch):
            kind_problems.append({"command": hexid(command), "kind": kind, "problem": "a tone curve patch under another command kind"})
    report.check("V123-curve-edit-patches", "every edit.curve command changed exactly what its patch says against its base (one point "
                 "curve's knot list; one parametric field; one knot of the master curve moved or inserted by a targeted drag)",
                 not kind_problems, [], kind_problems[:20])
    report.check("V124-curve-edit-labels", "the history label of every such command is the label of its patch", not label_problems, [],
                 label_problems[:20])
    identity_problems = []
    with_curve = stored_inert = non_monotone = 0
    longest = 0
    for revision, content in parsed.items():
        curve = content["curve"]
        has_curve = curve != default_curve()
        with_curve += has_curve
        if has_curve and content["graph"] != 3:
            identity_problems.append({"revision": hexid(revision), "problem": "toneCurve in a recipe that is not graph 3"})
        for kind in CURVE_KINDS:
            fault = knot_list_fault(curve[kind])
            if fault:
                identity_problems.append({"revision": hexid(revision), "problem": f"{kind} {fault}"})
            longest = max(longest, len(curve[kind]))
            ys = [knot[1] for knot in curve[kind]]
            if has_curve and ys != sorted(ys) and ys != sorted(ys, reverse=True):
                non_monotone += 1
        if has_curve and not curve_renders(curve):
            stored_inert += 1
    facts["s11Recipes"] = {"withToneCurve": with_curve, "curveStoredWithoutNode": stored_inert, "nonMonotoneCurves": non_monotone,
                           "longestKnotList": longest, "patches": patches}
    report.check("V125-curve-recipe-identity", "toneCurve is stored only in graph-3 recipes, never with every value at its default, and "
                 "every stored knot list is a point curve; a curve stored without a render node is allowed and counted",
                 not identity_problems, [], identity_problems[:20])


def verify_s15(connection, report, facts, parsed):
    """S15 checks on the recipes V33 parsed (`parsed`: revision id -> content):

    V129  every edit.vignette / edit.grain command changed exactly what its intent's patch says, against its base
          revision: one vignette field, or one grain field. The edit that creates the grain operation stores the seed
          its patch carries (ADR-103: the fixed seed 0x54524731 at version 4; before ADR-103 the variant's derived seed
          at version 1, SHA-256(variant id + "grain"), first four bytes,
          big-endian, recomputed here); every later edit keeps the stored seed.
    V130  the history label of each such command is the label derived here from its patch ("Vignette Amount",
          "Grain Size").
    V131  recipe identity and the seed (operator sheets 0.6, 6.2): a stored postCropVignette or grain operation is only
          in graph-3 recipes; a stored vignette is never all defaults and always Highlight Priority (the app never
          writes another style); every stored grain seed follows its version's rule (v1: the variant's derived seed;
          v4: the fixed seed), so one variant has one seed per version
          for good. Operations stored without a render node (amount 0) are allowed and counted.
    """
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    columns = {row[1] for row in connection.execute("PRAGMA table_info(revisions)")}
    variants = {}
    if "variant_id" in columns:
        variants = {revision: variant for revision, variant in rows("SELECT revision_id, variant_id FROM revisions")}
    parents = {revision: parent for revision, parent in rows("SELECT revision_id, parent_revision FROM revisions")}
    labels = {}
    for command, label in rows("SELECT command_id, label FROM history_events"):
        labels.setdefault(command, []).append(label)
    patch_problems, label_problems = [], []
    counts = {kind: 0 for kind in sorted(S15_KINDS)}
    expected_kind = {"setVignette": "edit.vignette", "setGrain": "edit.grain"}
    for command, kind, intent in rows("SELECT command_id, kind, intent FROM commands"):
        if kind not in S15_KINDS:
            continue
        counts[kind] += 1
        cid = hexid(command)
        created = [revision for (revision,) in rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)]
        try:
            document = strict_json(intent)
        except RecipeError as error:
            patch_problems.append({"command": cid, "problem": f"intent: {error}"})
            continue
        # ADR-140 rebase (orchestrator 2026-11-22): an intent that is not an object, or has no single patch, is reported,
        # never a crash.
        patch = document.get("patch") if isinstance(document, dict) else None
        if not isinstance(patch, dict) or len(patch) != 1:
            patch_problems.append({"command": cid, "kind": kind, "problem": "the intent has no single patch"})
            continue
        if len(created) != 1 or created[0] not in parsed or parents.get(created[0]) not in parsed:
            patch_problems.append({"command": cid, "problem": "the command's revision or its base did not parse"})
            continue
        problems, label = effects_patch_expectation(patch, parsed[parents[created[0]]], parsed[created[0]], variants.get(created[0]))
        if problems is None:
            patch_problems.append({"command": cid, "problem": f"{kind} carries a patch that is not an S15 patch"})
            continue
        patch_kind = next(iter(patch))
        if expected_kind.get(patch_kind) != kind:
            problems = problems + [f"patch {patch_kind} under kind {kind}"]
        for problem in problems:
            patch_problems.append({"command": cid, "kind": kind, "problem": problem})
        if label is not None and labels.get(command) != [label]:
            label_problems.append({"command": cid, "expected": label, "found": labels.get(command)})
    report.check("V129-effects-edit-patches", "every edit.vignette / edit.grain command changed exactly what its patch says against "
                 "its base (one field; the first grain edit stores its version's new-operation seed, later edits keep seed and version)",
                 not patch_problems, [], patch_problems[:20])
    report.check("V130-effects-edit-labels", "the history label of every such command is the label of its patch", not label_problems, [],
                 label_problems[:20])
    identity_problems = []
    with_vignette = with_grain = vignette_inert = grain_inert = 0
    seeds = {}
    for revision, content in parsed.items():
        has_vignette = content["vignette"] != default_vignette()
        has_grain = content["grain"]["seed"] is not None
        with_vignette += has_vignette
        with_grain += has_grain
        if (has_vignette or has_grain) and content["graph"] != 3:
            identity_problems.append({"revision": hexid(revision), "problem": "postCropVignette or grain in a recipe that is not graph 3"})
        if content["vignette"]["style"] != "highlightPriority":
            identity_problems.append({"revision": hexid(revision), "problem": "a stored vignette style other than Highlight Priority"})
        if has_vignette and content["vignette"]["amount"] == 0:
            vignette_inert += 1
        if has_grain and content["grain"]["amount"] == 0:
            grain_inert += 1
        if not has_grain and any(content["grain"][field] != default for field, (_, _, default) in GRAIN_FIELDS.items()):
            identity_problems.append({"revision": hexid(revision), "problem": "grain values without a seed"})
        variant = variants.get(revision)
        if has_grain and variant is not None:
            seeds.setdefault((bytes(variant), content["grain"]["version"]), set()).add(content["grain"]["seed"])
            if not grain_seed_rule_holds(content["grain"]["version"], content["grain"]["seed"], variant):
                identity_problems.append({"revision": hexid(revision), "problem": "the stored grain seed does not follow its version's seed rule "
                                          "(v1: the variant's derived seed; v4: the fixed seed)"})
    for (variant, version), found in seeds.items():
        if len(found) != 1:
            identity_problems.append({"variant": hexid(variant), "problem": f"{len(found)} different version-{version} grain seeds on one variant"})
    facts["s15Recipes"] = {"withVignette": with_vignette, "withGrain": with_grain, "vignetteStoredWithoutNode": vignette_inert,
                           "grainStoredWithoutNode": grain_inert, "variantsWithGrain": len({variant for variant, _ in seeds}), "commands": counts}
    report.check("V131-effects-recipe-identity", "postCropVignette and grain are stored only in graph-3 recipes; a stored vignette is "
                 "never all defaults and is Highlight Priority; every stored grain seed follows its version's seed rule (one per version per "
                 "variant); operations stored without a render node are allowed and counted", not identity_problems, [],
                 identity_problems[:20])


def verify_s05(connection, report, facts, args, package):
    scalar = lambda sql, *a: connection.execute(sql, a).fetchone()[0]
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()

    # V32: schema 3 (or a later schema that keeps them) and its tables.
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    version = rows("SELECT schema_version, min_reader, min_writer FROM catalog_info")
    known = [catalog_versions.values(n) for n in catalog_versions.REGISTERED if n >= 3]
    report.check("V32-schema-v3", "a registered schema ≥3 (min_reader 1, min_writer = schema) with redo_entries, snapshots, "
                 "recovery_checkpoints",
                 len(version) == 1 and version[0] in known and {"redo_entries", "snapshots", "recovery_checkpoints"} <= tables,
                 known, {"versions": version, "tables": sorted(tables & {"redo_entries", "snapshots", "recovery_checkpoints"})})
    schema4 = bool(version) and version[0][0] >= 4
    schema5 = bool(version) and version[0][0] >= 5
    schema6 = bool(version) and version[0][0] >= 6
    schema7 = bool(version) and version[0][0] >= 7
    schema8 = bool(version) and version[0][0] >= 8
    schema9 = bool(version) and version[0][0] >= 9  # S19c (dispatched as schema 10)
    schema10 = bool(version) and version[0][0] >= 10  # S20c (dispatched as schema 11)
    schema11 = bool(version) and version[0][0] >= 11  # S19d
    schema13 = bool(version) and version[0][0] >= 13  # S23b (Lightroom import; dispatched as v12, v13 since batch B1-I)
    schema14 = bool(version) and version[0][0] >= 14  # S23c (Lightroom relink)
    copies = {variant for (variant,) in rows("SELECT variant_id FROM variants WHERE copy_of_variant IS NOT NULL")} if schema10 else set()
    # S22b (schema 12): variants whose import baseline holds a sidecar's develop settings.
    sidecar_baselines = catalog_sidecar_checks.applied_sidecar_variants(connection)
    # S23b: a Lightroom-imported photo's baseline carries Lightroom's mapped settings (V-L10 checks it).
    lightroom = catalog_lightroom_checks.lightroom_variants(connection)
    lightroom_snapshot_commands = catalog_lightroom_checks.lightroom_snapshot_commands(connection)

    # V33: every recipe (revisions and checkpoints) under the independent strict parser.
    owners = {variant: asset for variant, asset in rows("SELECT variant_id, asset_id FROM variants")}
    revision_artifacts = {}
    for revision, hash_, role, format_id, format_version in rows(
            """SELECT ra.revision_id, ra.artifact_hash, ra.role, a.format_id, a.format_version
               FROM revision_artifacts ra JOIN artifacts a ON a.artifact_hash = ra.artifact_hash"""):
        revision_artifacts.setdefault(revision, []).append((hash_.hex(), role, format_id, format_version))
    problems = []
    parsed = {}
    pinned_count = 0
    rendered_count = 0  # S19d-1: recipes whose provider configuration is the rendered-file provider
    variant_kinds = {}
    graph_problems = []
    tone_range = []
    local_tone = 0
    tone_revisions = 0
    graph_columns = dict(rows("SELECT revision_id, graph_version FROM revisions"))
    slot_problems = []
    unavailable = []

    def check_slots(label, identifier, recipe):
        outline = recipe_outline(recipe)
        if outline is None:
            return  # V33 reports bytes that are not a recipe object
        for fault in graph_slot_problems(*outline):
            slot_problems.append({label: identifier, "problem": fault})
        for name in outline[1]:
            if isinstance(name, str) and name in GRAPH_ORDER and name not in AVAILABLE_OPERATIONS:
                unavailable.append({label: identifier, "operation": name})
        for fault in tone_range_problems(recipe):
            tone_range.append({label: identifier, "problem": fault})

    for revision, variant, parent, recipe, recipe_hash in rows(
            "SELECT revision_id, variant_id, parent_revision, recipe, recipe_hash FROM revisions"):
        rid = hexid(revision)
        check_slots("revision", rid, recipe)
        if hashlib.sha256(recipe).digest() != recipe_hash:
            problems.append({"revision": rid, "problem": "recipe_hash != SHA-256(recipe)"})
            continue
        try:
            content = parse_recipe(recipe, hexid(owners.get(variant)))
        except RecipeError as error:
            problems.append({"revision": rid, "problem": str(error)})
            continue
        # A virtual copy's first revision copies its source's head (S20c), so it may be edited. S23b: a Lightroom
        # import baseline carries Lightroom's mapped settings (V-L10 checks it). S22b: a baseline
        # built from a sidecar's settings has its values judged by V-SC2 and, since ADR-144 F1, its decoder pin by
        # V-SC11 (catalog_sidecar_checks: pinned at import as a first edit pins; legacy rows by their own rule).
        if parent is None and variant in sidecar_baselines:
            pass
        elif parent is None and variant not in copies and variant not in lightroom and not neutral_baseline(content):
            problems.append({"revision": rid, "problem": "import baseline is not providerDefault, graph 1, at EV 0 with no tone, As Shot, no crop, "
                                                         "no perspective, no lens correction"})
        if graph_columns.get(revision) != content["graph"]:
            graph_problems.append({"revision": rid, "column": graph_columns.get(revision), "recipe": content["graph"]})
        local_tone += content["tone"]["highlights"] != 0 or content["tone"]["shadows"] != 0
        tone_revisions += any(content["tone"].values())
        if content["artifacts"] != sorted(revision_artifacts.get(revision, [])):
            problems.append({"revision": rid, "problem": "acceptedArtifacts differ from revision_artifacts rows"})
        pinned_count += content["pinned"]
        rendered_count += content["rendered"]
        parsed[revision] = content
        # S19d-1: an edit never changes a photo's provider kind (rendered stays rendered, RAW stays RAW).
        kinds = variant_kinds.setdefault(variant, set())
        kinds.add(content["rendered"])
        if len(kinds) > 1:
            problems.append({"revision": rid, "problem": "a variant mixes rendered and camera RAW provider configurations"})
    for gesture, variant, recipe, recipe_hash in rows("SELECT gesture_id, variant_id, recipe, recipe_hash FROM recovery_checkpoints"):
        check_slots("checkpoint", hexid(gesture), recipe)
        if hashlib.sha256(recipe).digest() != recipe_hash:
            problems.append({"checkpoint": hexid(gesture), "problem": "recipe_hash != SHA-256(recipe)"})
            continue
        try:
            parse_recipe(recipe, hexid(owners.get(variant)))
        except RecipeError as error:
            problems.append({"checkpoint": hexid(gesture), "problem": str(error)})
    facts["s05Recipes"] = {"revisions": len(parsed), "pinned": pinned_count, "rendered": rendered_count,
                           "graph2": sum(1 for c in parsed.values() if c["graph"] == 2),
                           "graph3": sum(1 for c in parsed.values() if c["graph"] == 3), "withTone": tone_revisions,
                           "withHighlightsOrShadows": local_tone,
                           "withWhiteBalance": sum(1 for c in parsed.values() if c["whiteBalance"] is not None),
                           "withSharpen": sum(1 for c in parsed.values() if c["sharpen"] is not None),
                           "withNoiseReduction": sum(1 for c in parsed.values() if c["noiseReduction"] is not None),
                           "withDetailBand": sum(1 for c in parsed.values() if c["detailBand"] is not None),
                           "withLensProfile": sum(1 for c in parsed.values() if c["lensProfile"] is not None),
                           "withLensManual": sum(1 for c in parsed.values() if c["lensManual"] is not None)}
    report.check("V33-recipes-strict", "every revision and checkpoint recipe parses under the independent strict parser; hashes match",
                 not problems, [], problems[:20])

    # V74 (S09, C-11): revisions.graph_version is the recipe's own graphVersion (1 for baselines and
    # S05-era edits, 2 for revisions written by an S09 build, 3 since G3; a metadata revision copies
    # its base's bytes).
    report.check("V74-graph-version", "every revision's graph_version column equals its recipe's graphVersion (1, 2 or 3)",
                 not graph_problems, [], graph_problems[:20])
    # V75 (S09b; ADR-063 item 3): Highlights and Shadows are ordinary values now. The earlier check
    # ("no revision has a non-zero Highlights or Shadows value", ADR-058.2) is retired and inverted
    # into a range check: all five basicTone fields of every stored recipe (revisions and
    # checkpoints) are integers within -100...100.
    report.check("V75-tone-field-range", "every stored basicTone field (Contrast, Highlights, Shadows, Whites, Blacks) is an integer "
                 "within -100...100", not tone_range, [], tone_range[:20])

    # V76 (G3): the operations of every stored recipe (revisions and checkpoints) are declared graph-v3
    # kinds in the canonical array order, none twice, each one an operation of the recipe's own graph
    # version (graph 1: exposure; graph 2: plus whiteBalance and basicTone; graph 3: all twenty).
    report.check("V76-graph-slots", "every stored recipe's operations are declared kinds in the canonical order, allowed by its graph version",
                 not slot_problems, [], slot_problems[:20])
    # V77 (G3): no stored recipe carries an operation the app cannot render (its slot is declared but
    # not available): the app must refuse to write one, never store it and skip it.
    report.check("V77-available-operations", "no stored recipe carries an operation that is not available in this build "
                 f"(available: {', '.join(sorted(AVAILABLE_OPERATIONS))})", not unavailable, [], unavailable[:20])

    # S10 (V150-V152; numbers chosen clear of V74-V77 and of the ranges other briefs reserve, V80-V115).
    verify_s10(connection, report, facts, parsed)
    # S11 (V123-V125).
    verify_s11(connection, report, facts, parsed)
    # S12 (V126-V128).
    verify_s12(connection, report, facts, parsed)
    # S15 (V129-V131).
    verify_s15(connection, report, facts, parsed)
    # ADR-140 (V-A140-1): process versions of postCropVignette and toneCurve.
    verify_adr140(connection, report, facts)

    # V34: parent chains acyclic, same variant, parent sequence lower.
    revisions = {r: (v, p, s) for r, v, p, s in rows("SELECT revision_id, variant_id, parent_revision, sequence FROM revisions")}
    chain_problems = []
    for revision, (variant, parent, sequence) in revisions.items():
        seen = {revision}
        current = parent
        while current is not None:
            if current in seen or current not in revisions:
                chain_problems.append({"revision": hexid(revision), "problem": "cycle or missing parent"})
                break
            if revisions[current][0] != variant:
                chain_problems.append({"revision": hexid(revision), "problem": "parent of another variant"})
                break
            seen.add(current)
            current = revisions[current][1]
        if parent is not None and parent in revisions and revisions[parent][2] >= sequence:
            chain_problems.append({"revision": hexid(revision), "problem": "parent sequence not lower"})
    report.check("V34-parent-chains", "parent chains are acyclic, same-variant and sequence-ordered", not chain_problems, [], chain_problems[:20])

    # V35: history per variant.
    history_problems = []
    creators = {}
    for command, revision in rows("SELECT command_id, revision_id FROM revisions"):
        creators[revision] = command
    for variant, head, generation in rows("SELECT variant_id, head_revision, generation FROM variants"):
        events = rows("""SELECT event_id, command_id, sequence, before_revision, after_revision, action FROM history_events
                         WHERE variant_id = ? ORDER BY sequence""", variant)
        vid = hexid(variant)
        first_action = "variant.create" if variant in copies else "import"
        if not events or events[0][5] != first_action or events[0][3] is not None:
            history_problems.append({"variant": vid, "problem": f"history does not start with the {first_action} event"})
            continue
        for previous, event in zip(events, events[1:]):
            if event[3] != previous[4]:
                history_problems.append({"variant": vid, "problem": "event before != previous after", "event": hexid(event[0])})
        for event_id, command, _, before, after, action in events:
            if action not in ACTIONS:
                history_problems.append({"variant": vid, "problem": f"unknown action {action}"})
            elif action in CREATING_ACTIONS and (revisions.get(after, (None, None))[1] != before or creators.get(after) != command):
                history_problems.append({"variant": vid, "problem": f"{action} event does not create a child of its before"})
            elif action == "undo" and revisions.get(before, (None, None))[1] != after:
                history_problems.append({"variant": vid, "problem": "undo does not go to parent(before)"})
            elif action == "redo" and revisions.get(after, (None, None))[1] != before:
                history_problems.append({"variant": vid, "problem": "redo target's parent is not before"})
        if events[-1][4] != head:
            history_problems.append({"variant": vid, "problem": "head != last event's after"})
        if generation != len(events) - 1:
            history_problems.append({"variant": vid, "problem": f"generation {generation} != events − 1 ({len(events) - 1})"})
    report.check("V35-history", "per variant: import first; before = previous after; head = last after; generation = events − 1; "
                 "edit/recover/apply create a child, undo goes to the parent, redo to a child", not history_problems, [], history_problems[:20])

    # V36: redo stacks.
    redo_problems = []
    for (variant,) in rows("SELECT DISTINCT variant_id FROM redo_entries"):
        entries = rows("SELECT position, target_revision, source_event FROM redo_entries WHERE variant_id = ? ORDER BY position", variant)
        vid = hexid(variant)
        head = scalar("SELECT head_revision FROM variants WHERE variant_id = ?", variant)
        if [e[0] for e in entries] != list(range(len(entries))):
            redo_problems.append({"variant": vid, "problem": "positions are not contiguous from 0"})
        targets = [e[1] for e in entries]
        for index, target in enumerate(targets):
            expected_parent = head if index == len(targets) - 1 else targets[index + 1]
            if revisions.get(target, (None, None))[1] != expected_parent:
                redo_problems.append({"variant": vid, "problem": "a redo target's parent is not the entry above it or the head"})
        for _, target, source in entries:
            event = rows("SELECT action, before_revision FROM history_events WHERE event_id = ? AND variant_id = ?", source, variant)
            if event != [("undo", target)]:
                redo_problems.append({"variant": vid, "problem": "source event is not the undo that left the target"})
        last_action = scalar("SELECT action FROM history_events WHERE variant_id = ? ORDER BY sequence DESC LIMIT 1", variant)
        if last_action in CREATING_ACTIONS or last_action in FIRST_ACTIONS:
            redo_problems.append({"variant": vid, "problem": f"redo stack not empty after {last_action}"})
    report.check("V36-redo-stacks", "redo stacks contiguous; targets chain to the head; sources are their undos; empty after a branch",
                 not redo_problems, [], redo_problems[:20])

    # V37: checkpoints.
    checkpoint_problems = []
    for gesture, variant, base, base_generation, sequence in rows(
            "SELECT gesture_id, variant_id, base_revision, base_generation, checkpoint_sequence FROM recovery_checkpoints"):
        generation = scalar("SELECT generation FROM variants WHERE variant_id = ?", variant)
        if revisions.get(base, (None,))[0] != variant or base_generation > generation or sequence < 1:
            checkpoint_problems.append({"gesture": hexid(gesture), "problem": "base not of the variant or generation ahead"})
    per_variant = rows("SELECT variant_id, count(*) FROM recovery_checkpoints GROUP BY variant_id HAVING count(*) > 1")
    facts["s05Checkpoints"] = scalar("SELECT count(*) FROM recovery_checkpoints")
    report.check("V37-checkpoints", "≤1 checkpoint per variant; its base belongs to the variant; base_generation ≤ generation",
                 not checkpoint_problems and not per_variant, [], checkpoint_problems[:20] + [hexid(v) for v, _ in per_variant])

    # V38: snapshots.
    snapshot_problems = []
    for snapshot, variant, revision, command, sequence in rows(
            "SELECT snapshot_id, variant_id, revision_id, command_id, sequence FROM snapshots"):
        recorded = rows("SELECT kind, sequence FROM commands WHERE command_id = ?", command)
        if revisions.get(revision, (None,))[0] != variant:
            snapshot_problems.append({"snapshot": hexid(snapshot), "problem": "revision not of the variant"})
        # S23c: a merged variant's re-created snapshot is made by `lightroom.relink.snapshot` (V-L6 checks it).
        if len(recorded) != 1 or recorded[0][0] not in SNAPSHOT_CREATING_KINDS | ({"lightroom.import.snapshot"} if lightroom_snapshot_commands else set()) \
                | ({"lightroom.relink.snapshot"} if schema14 else set()) \
                or recorded[0][1] != sequence:
            snapshot_problems.append({"snapshot": hexid(snapshot), "problem": "not created by its snapshot.create (or snapshot.update) command"})
    report.check("V38-snapshots", "snapshots pin a revision of their variant and were created by their snapshot.create or snapshot.update command",
                 not snapshot_problems, [], snapshot_problems[:20])

    # V39: commands.
    command_problems = []
    kinds = {}
    for command, sequence, kind, intent, result in rows("SELECT command_id, sequence, kind, intent, result FROM commands"):
        kinds[kind] = kinds.get(kind, 0) + 1
        cid = hexid(command)
        if kind not in IMPORT_KINDS | S05_KINDS | S20B_KINDS | S22A_KINDS | S09_KINDS | S08_KINDS | S13_KINDS | S14_KINDS | S10_KINDS | S11_KINDS | S12_KINDS \
                | S15_KINDS | S16_KINDS | S17B_KINDS | S18_KINDS \
                | (S05A_KINDS | DEVELOP_BATCH_KINDS if schema4 else set()) | (S05B_KINDS if schema5 else set()) | (S06_KINDS if schema6 else set()) \
                | (S07_KINDS if schema7 else set()) | (S04B_KINDS if schema4 else set()) | (S19B_KINDS if schema8 else set()) \
                | (S19C_KINDS if schema9 else set()) \
                | (S20C_KINDS if schema10 else set()) | (S19D_KINDS if schema11 else set()) \
                | (catalog_lightroom_checks.KINDS if schema13 else set()):
            command_problems.append({"command": cid, "problem": f"unknown kind {kind}"})
            continue
        try:
            strict_json(intent)
            outcome = strict_json(result)
        except RecipeError as error:
            command_problems.append({"command": cid, "problem": f"intent/result: {error}"})
            continue
        if kind in REVISION_KINDS | {"edit.undo", "edit.redo"}:
            if outcome.get("sequence") != sequence:
                command_problems.append({"command": cid, "problem": "result sequence differs"})
            # A result without a usable revisionID is a finding, never a crash of the verifier (a catalog written by
            # anything but the app can hold one: S16's V155 test writes such a command on purpose).
            try:
                revision = uuid.UUID(outcome.get("revisionID")).bytes
            except (AttributeError, TypeError, ValueError):
                revision = None
                command_problems.append({"command": cid, "problem": "result has no valid revisionID"})
            if revision is not None and revision not in revisions:
                command_problems.append({"command": cid, "problem": "result revision does not exist"})
        if kind in REVISION_KINDS:
            created = rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)
            if len(created) != 1 or created[0][0] != revision:
                command_problems.append({"command": cid, "problem": f"created {len(created)} revisions"})
        if kind in DEVELOP_EDIT_KINDS:
            # INT-2: every Develop edit (a preset application included) is one step of its photo's own
            # history: exactly one `edit` event, from its revision's parent to that revision.
            events = rows("SELECT action, before_revision, after_revision FROM history_events WHERE command_id = ?", command)
            created = rows("SELECT revision_id, parent_revision FROM revisions WHERE command_id = ?", command)
            if len(events) != 1 or len(created) != 1 or events[0] != ("edit", created[0][1], created[0][0]):
                command_problems.append({"command": cid, "problem": f"{kind} is not exactly one `edit` event to its revision from its parent"})
        if kind in {"edit.undo", "edit.redo"}:
            events = rows("SELECT after_revision, action FROM history_events WHERE command_id = ?", command)
            if len(events) != 1 or events[0][1] != kind.split(".")[1]:
                command_problems.append({"command": cid, "problem": "head move without exactly one matching event"})
        if kind in S07_KINDS:
            # The command's job (create: its result; the others: their intent) is a previewBuild job,
            # and the command made no revision and no history event.
            named = outcome.get("jobID") if kind == "previewBuild.create" else strict_json(intent).get("jobID")
            try:
                job_blob = uuid.UUID(str(named)).bytes
            except ValueError:
                job_blob = None
            job_kind = rows("SELECT kind FROM jobs WHERE job_id = ?", job_blob) if job_blob else []
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT count(*) FROM history_events WHERE command_id = ?", command)[0][0]
            if job_kind != [("previewBuild",)] or created or events:
                command_problems.append({"command": cid, "problem": f"{kind} names no previewBuild job, or made a revision or event"})
            if kind == "previewBuild.cancel" and job_kind == [("previewBuild",)] \
                    and rows("SELECT state FROM jobs WHERE job_id = ?", job_blob) != [("cancelled",)]:
                command_problems.append({"command": cid, "problem": "cancelled preview job is not cancelled (resurrected)"})
        if kind in S19B_KINDS:
            # Organization and folder commands never touch a revision or a photo's history (V96).
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT count(*) FROM history_events WHERE command_id = ?", command)[0][0]
            if outcome.get("sequence") != sequence or created or events:
                command_problems.append({"command": cid, "problem": "a Library or folder command made a revision or event, or its sequence differs"})
        if kind in S20B_KINDS:
            # A step is one undo or redo event to its recorded head; the move itself and the
            # snapshot commands make no revision and no event of their own (V102/V103 check more).
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT after_revision, action FROM history_events WHERE command_id = ?", command)
            if outcome.get("sequence") != sequence or created:
                command_problems.append({"command": cid, "problem": f"{kind}: result sequence differs or it made a revision"})
            if kind == "edit.historyMove.step":
                target = uuid.UUID(outcome.get("revisionID", "00000000-0000-0000-0000-000000000000")).bytes
                if len(events) != 1 or events[0][1] not in ("undo", "redo") or events[0][0] != target:
                    command_problems.append({"command": cid, "problem": "history move step without exactly one undo/redo event to its recorded head"})
            elif events:
                command_problems.append({"command": cid, "problem": f"{kind} recorded {len(events)} history events of its own"})
            if kind == "edit.historyMove" and uuid.UUID(outcome.get("revisionID", "00000000-0000-0000-0000-000000000000")).bytes not in revisions:
                command_problems.append({"command": cid, "problem": "history move result revision does not exist"})
        if kind in S20C_KINDS:
            # Copies make one variant, root revision and variant.create event per created copy; names
            # and stacks touch no revision and no history (V104–V107 check the rest).
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT action FROM history_events WHERE command_id = ?", command)
            made = len(outcome.get("created") or []) if kind == "variant.createCopy" else 0
            if outcome.get("sequence") != sequence or created != made or len(events) != made \
                    or any(action != "variant.create" for (action,) in events):
                command_problems.append({"command": cid, "problem": f"{kind} made {created} revisions / {len(events)} events for {made} copies"})
        if kind in S19D_KINDS:
            created = rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)
            events = rows("SELECT action FROM history_events WHERE command_id = ?", command)
            if outcome.get("sequence") != sequence and kind != "import.attachSidecar":
                command_problems.append({"command": cid, "problem": f"{kind}: result sequence differs"})
            if kind == "import.applyMetadata":
                revision = uuid.UUID(outcome.get("revisionID", "00000000-0000-0000-0000-000000000000")).bytes
                if len(created) != 1 or created[0][0] != revision or [action for (action,) in events] != ["metadata"]:
                    command_problems.append({"command": cid, "problem": f"import.applyMetadata made {len(created)} revisions / {len(events)} events"})
            else:
                if created or events:
                    command_problems.append({"command": cid, "problem": f"{kind} made {len(created)} revisions / {len(events)} events"})
                if kind == "import.attachSidecar" and rows("SELECT count(*) FROM asset_sidecars WHERE command_id = ?", command)[0][0] != 1:
                    command_problems.append({"command": cid, "problem": "import.attachSidecar did not record exactly one sidecar"})
        if kind in catalog_lightroom_checks.KINDS:
            # S23b: a photo command makes one parentless revision and one import/variant.create event; a
            # snapshot command one revision (a child of that baseline) and no event; the others neither.
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT action FROM history_events WHERE command_id = ?", command)
            expected = {"lightroom.import.photo": (1, 1), "lightroom.import.snapshot": (1, 0)}.get(kind, (0, 0))
            # S23c: relink.variant makes one baseline + variant.create event, relink.edits one revision + edit event,
            # relink.snapshot one revision and no event, relink itself neither (V-L17 checks their results).
            expected = {"lightroom.relink.variant": (1, 1), "lightroom.relink.edits": (1, 1), "lightroom.relink.snapshot": (1, 0)}.get(kind, expected)
            actions = ("edit",) if kind == "lightroom.relink.edits" else ("import", "variant.create")
            if outcome.get("sequence") != sequence or created != expected[0] or len(events) != expected[1] \
                    or any(action not in actions for (action,) in events):
                command_problems.append({"command": cid, "problem": f"{kind} made {created} revisions / {len(events)} events"})
        if kind in S05B_KINDS:
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT count(*) FROM history_events WHERE command_id = ?", command)[0][0]
            if outcome.get("sequence") != sequence or created or events:
                command_problems.append({"command": cid, "problem": "backup.configure made a revision or event, or its sequence differs"})
        if kind in S06_KINDS:
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT count(*) FROM history_events WHERE command_id = ?", command)[0][0]
            if created or events:
                command_problems.append({"command": cid, "problem": f"{kind} made {created} revisions / {events} history events"})
            if kind == "export.enqueue":
                job = outcome.get("jobID") if isinstance(outcome, dict) else None
                started = rows("SELECT kind FROM jobs WHERE start_command_id = ?", command)
                if not isinstance(job, str) or not LOWER_UUID.match(job) or started != [("export",)] \
                        or rows("SELECT job_id FROM jobs WHERE start_command_id = ?", command)[0][0] != uuid.UUID(job).bytes:
                    command_problems.append({"command": cid, "problem": "export.enqueue result does not name the export job it started"})
        if kind in DEVELOP_BATCH_KINDS:
            # One `edit` revision and event per applied item; nothing for the other items.
            applied = [item for item in outcome.get("items", []) if item.get("status") == "applied"]
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT action FROM history_events WHERE command_id = ?", command)
            if outcome.get("sequence") != sequence or created != len(applied) or len(events) != len(applied) \
                    or any(action != "edit" for (action,) in events):
                command_problems.append({"command": cid, "problem": f"develop chunk made {created} revisions / {len(events)} events for {len(applied)} applied items"})
            if kind in PROCESS_BATCH_KINDS:
                for revision, parent, recipe in rows("SELECT revision_id, parent_revision, recipe FROM revisions WHERE command_id = ?", command):
                    base = rows("SELECT recipe FROM revisions WHERE revision_id = ?", parent)
                    try:
                        new_doc, old_doc = json.loads(bytes(recipe).decode("utf-8")), json.loads(bytes(base[0][0]).decode("utf-8"))
                    except (IndexError, ValueError, UnicodeDecodeError):
                        command_problems.append({"command": cid, "problem": "an Update to Current Process revision or its base is unreadable"})
                        continue
                    new_config, old_config = new_doc.get("providerConfig") or {}, old_doc.get("providerConfig") or {}
                    builtin = new_config.get("builtInLensCorrection") or {}
                    # ADR-103: the grain step may also move a stored grain operation to version 4 with the fixed seed (its
                    # Amount, Size and Roughness kept; ADR-144 with ProcessBump2 on: to version 5, from 1 or 4); nothing
                    # else in the operations changes.
                    old_grain, new_grain, grain_problem = process_grain_change(old_doc, new_doc)
                    # ADR-131 item 3 (ORACLE-V2-SPEC C4): the caAuto step moves a v1 operation to version 2 (on: pending; off:
                    # no operation); catalog_lens_checks V175b judges it as well, with the batch's provider token.
                    old_ca, new_ca, ca_problem = process_ca_auto_change(old_doc, new_doc)
                    grain_problem = grain_problem or ca_problem
                    # ADR-140: and move a stored version-1 postCropVignette / toneCurve to version 2, values kept (ADR-144
                    # with ProcessBump2 on: presence and basicTone too; V-A140-1 also requires none left below current).
                    tone_moved, tone_problems = process_tone_version_changes(old_doc, new_doc)
                    if tone_problems:
                        grain_problem = "; ".join(([grain_problem] if grain_problem else []) + tone_problems)
                    others_same = {k: v for k, v in strip_process_fields(new_doc).items()} == {k: v for k, v in strip_process_fields(old_doc).items()}
                    pin_ok = (old_config.get("decoderSelection") == "pinned" and all(new_config.get(k) == old_config.get(k) for k in ("decoderVersion", "providerID"))) \
                        or (old_config.get("decoderSelection") == "providerDefault" and new_config.get("decoderSelection") == "pinned")
                    lens_changed = old_config.get("builtInLensCorrection") != new_config.get("builtInLensCorrection")
                    lens_ok = not lens_changed or builtin.get("policy") == CURRENT_EMBEDDED_LENS_POLICY
                    if not others_same or not pin_ok or not lens_ok or grain_problem or not (lens_changed or old_grain != new_grain or old_ca != new_ca or tone_moved):
                        command_problems.append({"command": cid, "revision": hexid(revision), "problem": "an Update to Current Process revision changed more "
                                                 "than the provider configuration, the grain step, the caAuto step and the tone-process steps, did not "
                                                 "record the current embedded-lens policy, or changed nothing" + (f" ({grain_problem})" if grain_problem else "")})
                labels = {label for (label,) in rows("SELECT label FROM history_events WHERE command_id = ?", command)}
                if labels - {PROCESS_HISTORY_LABEL}:
                    command_problems.append({"command": cid, "problem": f"Update to Current Process events labelled {sorted(labels)}"})
        if kind in S05A_KINDS | S04B_KINDS:
            # One revision (metadata.set) or one undo/redo event (batch.undo/redo) per moved item.
            moved = [item for item in outcome.get("items", []) if item.get("status") in ("applied", "reverted", "reapplied")]
            if outcome.get("sequence") != sequence:
                command_problems.append({"command": cid, "problem": "batch result sequence differs"})
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT action FROM history_events WHERE command_id = ?", command)
            expected_action = {"metadata.set": "metadata", "batch.undo": "undo", "batch.redo": "redo", "decoder.upgrade": "edit"}[kind]
            if created != (len(moved) if kind in ("metadata.set", "decoder.upgrade") else 0) or len(events) != len(moved) \
                    or any(action != expected_action for (action,) in events):
                command_problems.append({"command": cid, "problem": f"batch chunk made {created} revisions / {len(events)} events for {len(moved)} moved items"})
        if kind in S19C_KINDS:
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            events = rows("SELECT action FROM history_events WHERE command_id = ?", command)
            applied = [item for item in outcome.get("items", []) if item.get("status") == "applied"] if kind in S19C_BATCH_KINDS else []
            if outcome.get("sequence") != sequence:
                command_problems.append({"command": cid, "problem": "result sequence differs"})
            if created != len(applied) or len(events) != len(applied) or any(action != "metadata" for (action,) in events):
                command_problems.append({"command": cid, "problem": f"{kind} made {created} revisions / {len(events)} events for {len(applied)} applied items"})
    facts["commandKinds"] = kinds
    report.check("V39-commands", "command kinds are known; intents/results strict JSON; each edit made exactly one revision, "
                 "each Develop edit (develop.applyPreset included, INT-2) exactly one `edit` event from its parent, "
                 "each undo/redo exactly one event; result sequences match", not command_problems, [], command_problems[:20])

    verify_white_balance(rows, report, facts, parsed, revisions)
    verify_detail(rows, report, facts, parsed, revisions)
    verify_detail_band(connection, rows, report, facts, parsed, revisions)

    # V40: artifacts on disk. Each one is decoded by the independent reader, and its coverage
    # (SHA-256 of the Float32 LE bytes) must equal the production Swift decode's and the producer's
    # recorded coverage (--artifact-coverage JSON: {artifact hex: {"swift": sha, "producer": sha}}).
    artifact_problems = []
    decoded = 0
    compared = 0
    lightroom_media = 0  # S23c
    undecoded = []
    references = {}
    if getattr(args, "artifact_coverage", None):
        with open(args.artifact_coverage, encoding="utf-8") as handle:
            references = json.load(handle)
    for artifact_hash, length, format_id, format_version in rows(
            "SELECT artifact_hash, byte_length, format_id, format_version FROM artifacts"):
        hexhash = artifact_hash.hex()
        path = os.path.join(package, "artifacts", hexhash[:2], hexhash)
        if not os.path.isfile(path) or os.path.islink(path):
            artifact_problems.append({"artifact": hexhash, "problem": "file missing"})
            continue
        if os.path.getsize(path) != length or sha256_file(path) != artifact_hash:
            artifact_problems.append({"artifact": hexhash, "problem": "size or SHA-256 differs"})
            continue
        if os.stat(path).st_mode & 0o222:
            artifact_problems.append({"artifact": hexhash, "problem": "promoted artifact is writable"})
        if (format_id, format_version) in LIGHTROOM_MEDIA_MAGIC:
            # S23c: a kept Lightroom preview (JPEG) or Smart Preview (DNG) is not a mask: its magic is checked here
            # (V-L16 checks the rest); there is no coverage to compare.
            with open(path, "rb") as handle:
                head = handle.read(4)
            if not any(head.startswith(magic) for magic in LIGHTROOM_MEDIA_MAGIC[(format_id, format_version)]):
                artifact_problems.append({"artifact": hexhash, "problem": f"{format_id} file has the wrong magic bytes"})
            else:
                lightroom_media += 1
            continue
        reader = INDEPENDENT_READERS.get((format_id, format_version))
        if reader is None:
            undecoded.append(f"{format_id} v{format_version}")
            artifact_problems.append({"artifact": hexhash, "problem": f"no independent reader for {format_id} v{format_version}"})
            continue
        try:
            with open(path, "rb") as handle:
                _, _, coverage = reader(handle.read())
            decoded += 1
        except ValueError as error:
            artifact_problems.append({"artifact": hexhash, "problem": f"independent decode failed: {error}"})
            continue
        expected = references.get(hexhash)
        if not expected or not expected.get("swift"):
            artifact_problems.append({"artifact": hexhash, "problem": "no production (Swift) decode recorded to compare coverage with"})
            continue
        mismatched = {k: v for k, v in expected.items() if k in ("swift", "producer") and v != coverage}
        if mismatched:
            artifact_problems.append({"artifact": hexhash, "problem": "coverage differs", "independent": coverage, "recorded": mismatched})
            continue
        compared += 1
    facts["s05Artifacts"] = {"rows": scalar("SELECT count(*) FROM artifacts"), "independentlyDecoded": decoded,
                             "coverageCompared": compared, "noIndependentReader": sorted(set(undecoded)),
                             "lightroomMediaMagicChecked": lightroom_media}  # S23c
    report.check("V40-artifacts", "every artifacts row has its read-only file with matching size and SHA-256; the independent "
                 "reader decodes it to the same coverage as the production decode (and the producer)", not artifact_problems, [],
                 artifact_problems[:20])

    # V41: orphan report (informational: promoted orphans are reported, never swept, C5-15).
    referenced = {h.hex() for (h,) in rows("SELECT artifact_hash FROM artifacts")}
    files = []
    artifacts_dir = os.path.join(package, "artifacts")
    for shard in sorted(os.listdir(artifacts_dir)) if os.path.isdir(artifacts_dir) else []:
        shard_path = os.path.join(artifacts_dir, shard)
        if os.path.isdir(shard_path):
            files += [name for name in os.listdir(shard_path)]
    staging_dir = os.path.join(package, "staging")
    staging = sorted(os.listdir(staging_dir)) if os.path.isdir(staging_dir) else []
    orphans = {
        "promotedWithoutRow": len([f for f in files if f not in referenced]),
        "rowsUnreferenced": scalar("SELECT count(*) FROM artifacts a WHERE NOT EXISTS(SELECT 1 FROM revision_artifacts r WHERE r.artifact_hash = a.artifact_hash)"),
        "stagingCommandFolders": len([s for s in staging if LOWER_UUID.match(s)]),
        "stagingOtherEntries": len([s for s in staging if not LOWER_UUID.match(s)]),
    }
    facts["s05Orphans"] = orphans
    report.check("V41-orphan-report", "orphan report recorded (informational)", True, "report", orphans)

    # V43: originals unchanged (when a manifest of their hashes is given).
    if getattr(args, "originals_manifest", None):
        with open(args.originals_manifest, encoding="utf-8") as handle:
            manifest = json.load(handle)
        root = args.originals_root
        changed = []
        for relative, expected in sorted(manifest.get("sha256", manifest).items()):
            path = os.path.join(root, relative)
            if not os.path.isfile(path) or sha256_file(path).hex() != expected:
                changed.append(relative)
        report.check("V43-originals-unchanged", "every original listed in the manifest still has its SHA-256",
                     not changed and len(manifest.get("sha256", manifest)) > 0, "all unchanged",
                     {"checked": len(manifest.get("sha256", manifest)), "changed": len(changed)})
