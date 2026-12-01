#!/usr/bin/env python3
"""Synthetic XMP develop-preset test vectors for S22a (parser, classifier, registry, ZIP ingress).

  make_xmp_fixtures.py            (re)writes Tests/Fixtures/xmp/{presets,hostile,packs}/, MANIFEST.json and the
                                  fuzz seeds Tests/Fixtures/fuzz-seeds/{xmp,preset-library}/ (all committed)

Everything here is made by the project from public Camera Raw field names (the Exiv2 tag list, document 32)
with invented values. The files are **test vectors with no creative intent**: the project ships no preset
pack (ADR-018), and none of these is a look. No byte comes from the user's private presets (document 36);
those stay in research-fixtures/**/local/ and are used only by the local-only suite.

MANIFEST.json states, by hand, what every vector must produce: the reader's verdict, the document class,
the import status and, for develop presets, the outcome and counts under the build's capability set
(INT-3: every operation the Beta 1 graph renders, each at its current version: CAPABILITIES). The Swift tests compare the
production classifier with these statements; the statements are never computed by production code, and
the independent oracle (Tests/IndependentVerifier/preset_field_oracle.py) recomputes them in
verify_presets.py --self-test.

The ZIP vectors re-create the sixteen EXP-003 adversarial cases plus a declared-size bomb and the
ADR-054.1 "other files are listed" pack. Standard library only; deterministic (fixed timestamps).
"""

import hashlib
import json
import os
import struct
import sys
import unicodedata
import zipfile
import zlib

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
SEEDS = os.path.abspath(os.path.join(HERE, "..", "fuzz-seeds"))

X = "adobe:ns:meta/"
RDF = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
CRS = "http://ns.adobe.com/camera-raw-settings/1.0/"
TOOLKIT = "TruongRoom synthetic test vector"
GROUP = "TruongRoom Test Vectors"
COPYRIGHT = "TruongRoom project (MIT). Synthetic test vector; no creative intent."
STAMP = (1980, 1, 1, 0, 0, 0)


def escape(text):
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def alt(prefix, name, text):
    return f'   <{prefix}:{name}><rdf:Alt><rdf:li xml:lang="x-default">{escape(text)}</rdf:li></rdf:Alt></{prefix}:{name}>\n'


def seq(prefix, name, items):
    body = "".join(f"<rdf:li>{escape(item)}</rdf:li>" for item in items)
    return f"   <{prefix}:{name}><rdf:Seq>{body}</rdf:Seq></{prefix}:{name}>\n"


def uuid_hex(number):
    return f"{number:032X}"


def identity(name, number, preset_type="Normal", process="15.4", version="15.4", rgb_tables="False", restriction=""):
    attributes = [("Cluster", ""), ("UUID", uuid_hex(number)), ("SupportsAmount", "False"), ("SupportsColor", "True"),
                  ("SupportsMonochrome", "True"), ("SupportsHighDynamicRange", "True"), ("SupportsNormalDynamicRange", "True"),
                  ("SupportsSceneReferred", "True"), ("SupportsOutputReferred", "True"), ("RequiresRGBTables", rgb_tables),
                  ("CameraModelRestriction", restriction), ("Copyright", COPYRIGHT), ("Version", version), ("HasSettings", "True")]
    if preset_type is not None:
        attributes.insert(0, ("PresetType", preset_type))
    if process is not None:
        attributes.append(("ProcessVersion", process))
    return attributes, [("Name", name), ("Group", GROUP)]


def packet(attributes, alts, extra="", prefix="crs", bom=False):
    """One x:xmpmeta / rdf:RDF / rdf:Description with Camera Raw attributes (attribute form)."""
    lines = "".join(f'\n    {prefix}:{key}="{escape(value)}"' for key, value in attributes)
    elements = "".join(alt(prefix, name, text) for name, text in alts) + extra
    text = (f'<?xpacket begin="\ufeff" id="W5M0MpCehiHzreSzNTczkc9d"?>\n<x:xmpmeta xmlns:x="{X}" x:xmptk="{TOOLKIT}">\n'
            f' <rdf:RDF xmlns:rdf="{RDF}">\n  <rdf:Description rdf:about=""\n    xmlns:{prefix}="{CRS}"{lines}>\n{elements}'
            f'  </rdf:Description>\n </rdf:RDF>\n</x:xmpmeta>\n<?xpacket end="w"?>\n')
    return (b"\xef\xbb\xbf" if bom else b"") + text.encode("utf-8")


def preset(name, number, settings=(), extra="", **options):
    attributes, alts = identity(name, number, **options)
    return packet(attributes + list(settings), alts, extra)


def mask(what, name, sync, sub_type=None, category=None, inverted="false", more=""):
    parts = [f'crs:What="{what}"', 'crs:MaskActive="true"', f'crs:MaskName="{name}"', 'crs:MaskBlendMode="0"',
             f'crs:MaskInverted="{inverted}"', f'crs:MaskSyncID="{uuid_hex(sync)}"', 'crs:MaskValue="1"']
    if sub_type is not None:
        parts += ['crs:MaskVersion="1"', f'crs:MaskSubType="{sub_type}"']
        if category is not None:
            parts.append(f'crs:MaskSubCategoryID="{category}"')
        parts += ['crs:ReferencePoint="0.25 0.75"', 'crs:ErrorReason="0"']
    return "<rdf:li " + " ".join(parts) + more + "/>"


def correction(number, local, masks):
    values = "".join(f' crs:{key}="{value}"' for key, value in local)
    return (f'    <rdf:li><rdf:Description crs:What="Correction" crs:CorrectionAmount="1" crs:CorrectionActive="true"'
            f' crs:CorrectionName="TV Mask {number}" crs:CorrectionSyncID="{uuid_hex(0xC000 + number)}"{values}>\n'
            f'     <crs:CorrectionMasks><rdf:Seq>{"".join(masks)}</rdf:Seq></crs:CorrectionMasks>\n'
            f'    </rdf:Description></rdf:li>\n')


def corrections(items):
    return "   <crs:MaskGroupBasedCorrections><rdf:Seq>\n" + "".join(items) + "   </rdf:Seq></crs:MaskGroupBasedCorrections>\n"


# Mask names are invented labels: a selector is never read from a name (document 36), only from
# the structural tuple (MaskSubType, MaskSubCategoryID, MaskInverted).
SUBJECT = mask("Mask/Image", "TV Component A", 0xD001, sub_type=1)
BACKGROUND = mask("Mask/Image", "TV Component B", 0xD002, sub_type=1, inverted="true")
FACE_SKIN = mask("Mask/Image", "TV Component C", 0xD003, sub_type=3, category=2)
IRIS = mask("Mask/Image", "TV Component D", 0xD004, sub_type=3, category=3)
RADIAL = mask("Mask/CircularGradient", "TV Component E", 0xD005,
              more=' crs:Top="0.2" crs:Left="0.2" crs:Bottom="0.8" crs:Right="0.8" crs:Angle="0" crs:Midpoint="50"'
                   ' crs:Roundness="0" crs:Feather="50"')
LOCAL = [("LocalExposure2012", "0.10"), ("LocalContrast2012", "0"), ("LocalClarity2012", "0.05")]

COLOR = [("Exposure2012", "+0.25"), ("Contrast2012", "+10"), ("Highlights2012", "-20"), ("Shadows2012", "+15"),
         ("Whites2012", "+5"), ("Blacks2012", "-5"), ("Texture", "+8"), ("Clarity2012", "+6"), ("Dehaze", "+4"),
         ("Vibrance", "+12"), ("Saturation", "-3"), ("HueAdjustmentRed", "+2"), ("SaturationAdjustmentOrange", "-4"),
         ("LuminanceAdjustmentBlue", "-6"), ("SplitToningShadowHue", "220"), ("SplitToningShadowSaturation", "5"),
         ("SplitToningHighlightHue", "45"), ("SplitToningHighlightSaturation", "6"), ("SplitToningBalance", "+10"),
         ("GrainAmount", "10"), ("GrainSize", "20"), ("GrainFrequency", "40"), ("PostCropVignetteAmount", "-5"),
         ("PostCropVignetteMidpoint", "50"), ("PostCropVignetteFeather", "70"), ("Treatment", "Color"),
         ("ToneCurveName2012", "Custom")]
COLOR_CURVES = (seq("crs", "ToneCurvePV2012", ["0, 0", "64, 60", "192, 196", "255, 255"])
                + seq("crs", "ToneCurvePV2012Red", ["0, 0", "255, 255"]) + seq("crs", "ToneCurvePV2012Green", ["0, 0", "255, 255"])
                + seq("crs", "ToneCurvePV2012Blue", ["0, 0", "255, 255"]))
MONO = [("ConvertToGrayscale", "True"), ("Treatment", "Black & White"), ("GrayMixerRed", "+5"), ("GrayMixerGreen", "-5"),
        ("GrayMixerBlue", "+10"), ("Contrast2012", "+20")]


def counts(supported=0, substituted=0, deferred=0, unsupported=0, unknown=0, invalid=0):
    return {"supported": supported, "substituted": substituted, "deferred": deferred, "unsupported": unsupported,
            "unknown": unknown, "invalid": invalid}


def ready(outcome, applicable, corrections_=0, warnings=(), hundredths=None, operations=(), **kinds):
    """A develop preset that registers. `hundredths` is the exposure the supported settings set (None: untouched);
    `operations` the native operations the supported settings touch (INT-3)."""
    return {"reader": "ok", "documentClass": "developPreset", "status": "ready", "outcome": outcome, "applicable": applicable,
            "corrections": corrections_, "warnings": list(warnings), "counts": counts(**kinds), "exposureHundredths": hundredths,
            "operations": sorted(operations)}


def element_form():
    """The settings of tv-01 in element form, with another prefix, a BOM and a CDATA name."""
    attributes, _ = identity("unused", 0xA00F)
    body = "".join(f"   <cr:{key}>{escape(value)}</cr:{key}>\n" for key, value in attributes + [("Exposure2012", "+0.50")])
    body += ('   <cr:Name><rdf:Alt><rdf:li xml:lang="x-default"><![CDATA[TV 15 Element Form & CDATA]]></rdf:li>'
             '<rdf:li xml:lang="de-DE">TV 15 Elementform</rdf:li></rdf:Alt></cr:Name>\n')
    body += alt("cr", "Group", GROUP)
    text = (f'<?xml version="1.0" encoding="UTF-8"?>\n<x:xmpmeta xmlns:x="{X}" x:xmptk="{TOOLKIT}">\n <rdf:RDF xmlns:rdf="{RDF}">\n'
            f'  <rdf:Description rdf:about="" xmlns:cr="{CRS}">\n{body}  </rdf:Description>\n </rdf:RDF>\n</x:xmpmeta>\n')
    return b"\xef\xbb\xbf" + text.encode("utf-8")


# INT-3: the capability set of the build (every operation of graph v3 that renders; version 1 each).
# The build's capability set the outcomes below are stated for (INT-3: every operation the Beta 1 graph renders that a vector
# touches), each at the version this build renders and the field table's rows target, stated by hand:
#   perspective 2 (ADR-099.2a, crs-map/6); postCropVignette and toneCurve 2 (ADR-140, crs-map/13); basicTone and presence 2,
#   grain 5 (ADR-144 with ProcessBump2 shipped, crs-map/14); the others 1 (dehaze 1: ADR-130).
# An operation at another version would be deferred ("operator not available in this build"), and the hand-stated outcomes
# would not hold (verify_presets.py --self-test SELF-classification-oracle was red from 3cd9ee85 while this said version 1).
CAPABILITIES = [("basicTone", 2), ("colorGrade", 1), ("colorMixer", 1), ("crop", 1), ("dehaze", 1), ("detailBand", 1), ("exposure", 1),
                ("grain", 5), ("noiseReduction", 1), ("perspective", 2), ("postCropVignette", 2), ("presence", 2), ("sharpen", 1),
                ("toneCurve", 2), ("whiteBalance", 1)]
# ADR-130: Dehaze ships (dehaze v1, approximate — not matching Lightroom), so tv-02 is now fully applicable. The partial preset
# of the real-use scenario is tv-26, partial for a lasting reason: Lens Blur, a feature excluded by the user's decision (ADR-033),
# which no build will apply.
LENS_BLUR = ('   <crs:LensBlur>\n    <rdf:Description crs:Version="1" crs:Active="true" crs:BlurAmount="50"/>\n'
             '   </crs:LensBlur>\n')

# INT-3 vectors: invented values exercising every Beta 1 mapping and the value rules.
FULL = [("WhiteBalance", "Custom"), ("Temperature", "5600"), ("Tint", "+8"), ("Exposure2012", "-0.15"), ("Contrast2012", "+12"),
        ("Highlights2012", "-30"), ("Shadows2012", "+20"), ("Whites2012", "+4"), ("Blacks2012", "-6"), ("Texture", "+5"),
        ("Clarity2012", "+7"), ("Dehaze", "0"), ("Vibrance", "+9"), ("Saturation", "-2"), ("ParametricShadows", "+5"),
        ("ParametricDarks", "-3"), ("ParametricLights", "+2"), ("ParametricHighlights", "-4"), ("ParametricShadowSplit", "20"),
        ("ParametricMidtoneSplit", "50"), ("ParametricHighlightSplit", "80"), ("HueAdjustmentRed", "-3"), ("HueAdjustmentMagenta", "+6"),
        ("SaturationAdjustmentGreen", "-12"), ("LuminanceAdjustmentOrange", "+5"), ("GrayMixerYellow", "+4"), ("ConvertToGrayscale", "False"),
        ("SplitToningShadowHue", "360"), ("SplitToningShadowSaturation", "8"), ("SplitToningBalance", "-10"), ("ColorGradeMidtoneHue", "30"),
        ("ColorGradeMidtoneSat", "4"), ("ColorGradeMidtoneLum", "-2"), ("ColorGradeGlobalHue", "200"), ("ColorGradeGlobalSat", "3"),
        ("ColorGradeBlending", "60"), ("Sharpness", "40"), ("SharpenRadius", "+1.2"), ("SharpenDetail", "30"), ("SharpenEdgeMasking", "10"),
        ("LuminanceSmoothing", "10"), ("LuminanceNoiseReductionDetail", "50"), ("LuminanceNoiseReductionContrast", "5"),
        ("ColorNoiseReduction", "30"), ("ColorNoiseReductionDetail", "50"), ("ColorNoiseReductionSmoothness", "50"),
        ("PostCropVignetteAmount", "-12"), ("PostCropVignetteMidpoint", "40"), ("PostCropVignetteRoundness", "+10"),
        ("PostCropVignetteFeather", "60"), ("PostCropVignetteHighlightContrast", "20"), ("PostCropVignetteStyle", "1"),
        ("GrainAmount", "15"), ("GrainSize", "30"), ("GrainFrequency", "55"), ("AutoTone", "False"), ("PerspectiveVertical", "0")]
FULL_CURVES = (seq("crs", "ToneCurvePV2012", ["0, 6", "70, 64", "190, 198", "255, 250"])
               + seq("crs", "ToneCurvePV2012Red", ["0, 0", "128, 132", "255, 255"]) + seq("crs", "ToneCurvePV2012Green", ["0, 0", "255, 255"])
               + seq("crs", "ToneCurvePV2012Blue", ["0, 0", "128, 124", "255, 255"]))
# Values this build has no counterpart for (or defers): each is listed, never applied.
NO_COUNTERPART = [("Exposure2012", "+0.40"), ("WhiteBalance", "Daylight"), ("Temperature", "5500"), ("Tint", "+3"), ("Dehaze", "+15"),
                  ("AutoTone", "True"), ("ParametricShadowSplit", "20"), ("PostCropVignetteStyle", "3"), ("PostCropVignetteAmount", "-8"),
                  ("ColorNoiseReductionDetail", "70"), ("ColorNoiseReductionSmoothness", "50")]
GEOMETRY = [("PerspectiveVertical", "+12"), ("PerspectiveRotate", "1.25"), ("PerspectiveScale", "100"), ("PerspectiveX", "-2.5"),
            ("HasCrop", "True"), ("CropTop", "0.05"), ("CropLeft", "0.1"), ("CropBottom", "0.95"), ("CropRight", "0.9"),
            ("CropAngle", "2.5"), ("CropConstrainToWarp", "1")]
UPRIGHT = [("Exposure2012", "+0.10"), ("PerspectiveUpright", "2"), ("PerspectiveVertical", "+10"), ("PerspectiveHorizontal", "-5")]


def presets():
    """name -> (bytes, expected). Counts are stated by hand for the capability set ``CAPABILITIES`` (INT-3)."""
    made = {}
    made["tv-01-exposure-only.xmp"] = (
        preset("TV 01 Exposure Only", 0xA001, [("Exposure2012", "+0.50")]), ready("fully", 1, hundredths=50, supported=1, operations=("exposure",)))
    made["tv-02-global-color.xmp"] = (
        preset("TV 02 Global Color Fields", 0xA002, COLOR, COLOR_CURVES),
        # INT-3: every field is supported (ADR-130: Dehaze +4 too, approximate); the curve name is a label.
        ready("fully", 31, hundredths=25, supported=31,
              operations=("exposure", "basicTone", "detailBand", "dehaze", "presence", "colorMixer", "colorGrade", "grain",
                          "postCropVignette", "toneCurve")))
    made["tv-03-global-monochrome.xmp"] = (
        preset("TV 03 Global Monochrome Fields", 0xA003, MONO, seq("crs", "ToneCurvePV2012", ["0, 0", "128, 120", "255, 255"])),
        ready("fully", 7, supported=7, operations=("colorMixer", "basicTone", "toneCurve")))
    made["tv-04-adaptive-only.xmp"] = (
        preset("TV 04 Adaptive Only", 0xA004, extra=corrections([
            correction(1, LOCAL, [SUBJECT]), correction(2, LOCAL, [FACE_SKIN]), correction(3, LOCAL, [BACKGROUND])])),
        ready("needsAdaptive", 0, corrections_=3))
    made["tv-05-adaptive-with-global.xmp"] = (
        preset("TV 05 Adaptive With Global", 0xA005, [("Exposure2012", "-0.30"), ("Contrast2012", "+5")],
               corrections([correction(1, LOCAL, [SUBJECT]), correction(2, LOCAL, [IRIS])])),
        ready("needsAdaptive", 2, corrections_=2, hundredths=-30, supported=2, operations=("exposure", "basicTone")))
    made["tv-06-manual-local-only.xmp"] = (
        preset("TV 06 Manual Local Only", 0xA006, extra=corrections([correction(1, LOCAL, [RADIAL])])),
        ready("partial", 0, corrections_=1))
    made["tv-07-process-11.xmp"] = (
        preset("TV 07 Process 11", 0xA007, [("Exposure2012", "+1.00")], process="11.0", version="11.0"),
        ready("fully", 1, warnings=["processVersionOlder"], hundredths=100, supported=1, operations=("exposure",)))
    made["tv-08-process-absent.xmp"] = (
        preset("TV 08 Process Absent", 0xA008, [("Exposure2012", "-1.00")], process=None),
        ready("fully", 1, warnings=["processVersionAbsent"], hundredths=-100, supported=1, operations=("exposure",)))
    made["tv-09-process-newer.xmp"] = (
        preset("TV 09 Process Newer", 0xA009, [("Exposure2012", "+0.20")], process="16.0", version="16.0"),
        ready("fully", 1, warnings=["processVersionNewer"], hundredths=20, supported=1, operations=("exposure",)))
    made["tv-10-process-2010.xmp"] = (
        preset("TV 10 Process 2010", 0xA00A, [("Exposure2012", "+0.50")], process="5.7", version="6.0"),
        {"reader": "ok", "documentClass": "developPreset", "status": "unsupported", "outcome": "unsupported"})
    made["tv-11-look.xmp"] = (
        preset("TV 11 Look", 0xA00B, [("Exposure2012", "+0.50")], preset_type="Look"),
        {"reader": "ok", "documentClass": "lookProfile", "status": "listedOnly", "outcome": "unsupported"})
    made["tv-12-no-preset-type.xmp"] = (
        preset("TV 12 No Preset Type", 0xA00C, [("Exposure2012", "+0.50")], preset_type=None),
        {"reader": "ok", "documentClass": "unknownSettingsFile", "status": "listedOnly", "outcome": "unsupported"})
    made["tv-13-rgb-tables.xmp"] = (
        preset("TV 13 RGB Tables", 0xA00D, [("Exposure2012", "+0.50")], rgb_tables="True"),
        {"reader": "ok", "documentClass": "developPreset", "status": "unsupported", "outcome": "unsupported"})
    made["tv-14-adobe-standard.xmp"] = (
        preset("TV 14 Adobe Standard", 0xA00E, [("Exposure2012", "+0.10"), ("CameraProfile", "Adobe Standard")]),
        ready("fullyWithSubstitutions", 1, hundredths=10, supported=1, substituted=1, operations=("exposure",)))
    made["tv-15-element-form.xmp"] = (element_form(), ready("fully", 1, hundredths=50, supported=1, operations=("exposure",)))
    made["tv-16-exposure-only-revised.xmp"] = (
        preset("TV 01 Exposure Only Revised", 0xA001, [("Exposure2012", "+0.75")]), ready("fully", 1, hundredths=75, supported=1, operations=("exposure",)))
    made["tv-17-unknown-field.xmp"] = (
        preset("TV 17 Unknown Field", 0xA011, [("Exposure2012", "+0.50"), ("TruongRoomMadeUpField", "1")]),
        ready("partial", 1, hundredths=50, supported=1, unknown=1, operations=("exposure",)))
    made["tv-18-same-name-other-uuid.xmp"] = (
        preset("TV 01 Exposure Only", 0xA012, [("Exposure2012", "+0.40")]), ready("fully", 1, hundredths=40, supported=1, operations=("exposure",)))
    made["tv-19-camera-restriction.xmp"] = (
        preset("TV 19 Camera Restriction", 0xA013, [("Exposure2012", "+0.50")], restriction="Canon EOS R7"),
        ready("fully", 1, hundredths=50, supported=1, operations=("exposure",)))
    made["tv-20-legacy-and-calibration.xmp"] = (
        preset("TV 20 Legacy And Calibration", 0xA014, [
            ("Exposure2012", "-0.50"), ("Brightness", "50"), ("Contrast", "25"), ("Shadows", "7"), ("RedHue", "+10"),
            ("WhiteBalance", "As Shot"), ("Temperature", "5200"), ("Tint", "+4"), ("CameraProfile", "Camera Faithful")]),
        # Brightness 50 and Contrast 25 are inert (legacy defaults); Shadows 7 and RedHue +10 are unsupported;
        # WhiteBalance As Shot is supported (it removes the white balance operation, INT-3); Temperature and
        # Tint are a readout under As Shot (inert); Camera Faithful has no matched look in this build (unsupported).
        ready("partial", 2, hundredths=-50, supported=2, unsupported=3, operations=("exposure", "whiteBalance")))
    # INT-3: a preset every setting of which this build applies (Custom WB, tone, presence, curves with splits, HSL and
    # B&W mix, grading with a 360 hue, sharpening, noise reduction at the fixed 50s, vignette style 1, grain); AutoTone False is
    # inert; PerspectiveVertical 0 is applied (an explicit 0 sets the Transform; ADR-115 area review EF 5); ADR-130: Dehaze 0 is
    # applied likewise (its row has no inert rule).
    made["tv-21-int3-every-mapping.xmp"] = (
        preset("TV 21 Every Beta 1 Mapping", 0xA015, FULL, FULL_CURVES),
        ready("fully", 60, hundredths=-15, supported=60,
              operations=("whiteBalance", "exposure", "basicTone", "detailBand", "dehaze", "presence", "toneCurve", "colorMixer",
                          "colorGrade", "sharpen", "noiseReduction", "postCropVignette", "grain", "perspective")))
    # INT-3: values with no counterpart: Daylight (unsupported; Temperature/Tint a readout), AutoTone True (deferred), one split
    # alone, vignette style 3, Color Detail 70; Smoothness 50 and the amount apply; ADR-130: Dehaze 15 applies (approximate).
    made["tv-22-int3-no-counterpart.xmp"] = (
        preset("TV 22 No Counterpart Values", 0xA016, NO_COUNTERPART),
        ready("partial", 4, hundredths=40, supported=4, deferred=1, unsupported=4,
              operations=("exposure", "postCropVignette", "noiseReduction", "dehaze")))
    # INT-3: manual Transform (units and signs unverified; Scale 100 applied, exact) and a crop (H1, unverified).
    made["tv-23-int3-transform-crop.xmp"] = (
        preset("TV 23 Transform And Crop", 0xA017, GEOMETRY),
        ready("fully", 11, supported=11, operations=("perspective", "crop")))
    # INT-3: Upright is not in this build: PerspectiveUpright and every manual Transform field are unsupported.
    made["tv-24-int3-upright.xmp"] = (
        preset("TV 24 Upright", 0xA018, UPRIGHT),
        ready("partial", 1, hundredths=10, supported=1, unsupported=3, operations=("exposure",)))
    # INT-3: Camera Monochrome is substituted by the Black & White treatment.
    made["tv-25-int3-camera-monochrome.xmp"] = (
        preset("TV 25 Camera Monochrome", 0xA019, [("Exposure2012", "+0.05"), ("CameraProfile", "Camera Monochrome")]),
        ready("fullyWithSubstitutions", 2, hundredths=5, supported=1, substituted=1, operations=("exposure", "colorMixer")))
    # ADR-130 follow-up: a preset that stays partial for a lasting reason: Lens Blur is excluded by the user's decision (ADR-033),
    # so it is unsupported in every build; Exposure and Contrast apply. The real-use scenario's partial preset (tv-02 is full now).
    made["tv-26-lens-blur-excluded.xmp"] = (
        preset("TV 26 Lens Blur Excluded", 0xA01A, [("Exposure2012", "+0.25"), ("Contrast2012", "+10")], LENS_BLUR),
        ready("partial", 2, hundredths=25, supported=2, unsupported=1, operations=("exposure", "basicTone")))
    return made


def hostile():
    valid = preset("TV Hostile Base", 0xB000, [("Exposure2012", "+0.50")])
    text = valid.decode("utf-8")
    declaration = '<!DOCTYPE x:xmpmeta [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;">]>\n'
    deep = "<a>" * 97 + "</a>" * 97
    made = {
        "h-01-doctype.xmp": ((declaration + text).encode(), "reject:unsupported"),
        "h-02-entity-reference.xmp": ((declaration + text.replace(COPYRIGHT, "&b;&b;&b;")).encode(), "reject:unsupported"),
        "h-03-external-entity.xmp": (('<!DOCTYPE r [<!ENTITY e SYSTEM "file:///etc/hosts">]>\n' + text).encode(), "reject:unsupported"),
        "h-04-utf16le.xmp": (b"\xff\xfe" + text.encode("utf-16-le"), "reject:unsupported"),
        "h-05-utf16-declared.xmp": (('<?xml version="1.0" encoding="UTF-16"?>\n' + text).encode(), "reject:unsupported"),
        "h-06-truncated.xmp": (valid[: len(valid) // 2], "reject:malformed"),
        "h-07-not-xml.xmp": (b"TruongRoom test vector: not XML\n", "reject:malformed"),
        "h-08-depth-97.xmp": (deep.encode(), "reject:limitExceeded"),
        "h-09-conflicting-duplicate.xmp": (
            preset("TV Conflict", 0xB009, [("Exposure2012", "+0.50")], "   <crs:Exposure2012>+0.75</crs:Exposure2012>\n"), "invalid"),
        "h-10-out-of-range.xmp": (preset("TV Out Of Range", 0xB00A, [("Exposure2012", "+9.00")]), "invalid"),
        "h-11-treatment-conflict.xmp": (
            preset("TV Treatment Conflict", 0xB00B, [("Treatment", "Color"), ("ConvertToGrayscale", "True")]), "invalid"),
        "h-12-curve-decreasing.xmp": (
            preset("TV Curve Decreasing", 0xB00C, extra=seq("crs", "ToneCurvePV2012", ["0, 0", "128, 120", "100, 90", "255, 255"])), "invalid"),
        "h-13-curve-bag.xmp": (
            preset("TV Curve Bag", 0xB00D, extra=seq("crs", "ToneCurvePV2012", ["0, 0", "255, 255"]).replace("rdf:Seq", "rdf:Bag")), "invalid"),
        "h-14-nul-byte.xmp": (valid.replace(b"+0.50", b"+0\x0050"), "reject:malformed"),
        "h-15-invalid-utf8.xmp": (valid.replace(b"TV Hostile Base", b"TV \xff\xfe Base"), "reject:malformed"),
        "h-16-empty.xmp": (b"", "reject:malformed"),
        "h-17-not-xmp-root.xmp": (b'<?xml version="1.0" encoding="UTF-8"?>\n<html><body>not an XMP packet</body></html>\n', "reject:unsupported"),
        "h-18-identical-duplicate.xmp": (
            preset("TV Identical Duplicate", 0xB012, [("Exposure2012", "+0.50")], "   <crs:Exposure2012>0.50</crs:Exposure2012>\n"), "ready"),
        "h-19-not-a-boolean.xmp": (preset("TV Not A Boolean", 0xB013, [("ConvertToGrayscale", "yes")]), "invalid"),
        "h-20-comment-with-doctype-text.xmp": (
            valid.replace(b"<x:xmpmeta", b"<!-- <!DOCTYPE inside a comment is only text -->\n<x:xmpmeta"), "ready"),
        # Found by FuzzXMPReader: a processing instruction without data (refused in the preflight).
        "h-21-instruction-without-data.xmp": (valid.replace(b"<x:xmpmeta", b"<?tr-vector?>\n<x:xmpmeta"), "reject:unsupported"),
    }
    return made


# ---- ZIP vectors -----------------------------------------------------------------------------------------------


def info(name, mode=0o100644, compress=zipfile.ZIP_DEFLATED):
    entry = zipfile.ZipInfo(name, STAMP)
    entry.create_system = 3
    entry.external_attr = mode << 16
    entry.compress_type = compress
    return entry


def build(path, entries):
    """entries: [(name, bytes, mode, compress)]. Duplicate names are written on purpose."""
    import warnings
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        with zipfile.ZipFile(path, "w") as archive:
            for name, data, mode, compress in entries:
                archive.writestr(info(name, mode, compress), data, compress_type=compress)


def patch(path, name, crc=None, size=None):
    """Rewrites the CRC-32 and/or the declared uncompressed size of one entry in both of its headers."""
    with open(path, "rb") as handle:
        data = bytearray(handle.read())
    encoded = name.encode("utf-8")
    local = data.find(b"PK\x03\x04")
    while local >= 0 and data[local + 30: local + 30 + len(encoded)] != encoded:
        local = data.find(b"PK\x03\x04", local + 4)
    central = data.find(b"PK\x01\x02")
    while central >= 0 and data[central + 46: central + 46 + len(encoded)] != encoded:
        central = data.find(b"PK\x01\x02", central + 4)
    assert local >= 0 and central >= 0, name
    if crc is not None:
        data[local + 14: local + 18] = struct.pack("<I", crc)
        data[central + 16: central + 20] = struct.pack("<I", crc)
    if size is not None:
        data[local + 22: local + 26] = struct.pack("<I", size)
        data[central + 24: central + 28] = struct.pack("<I", size)
    with open(path, "wb") as handle:
        handle.write(data)


def packs(folder, vectors, hostile_vectors):
    file_ = 0o100644
    one = vectors["tv-01-exposure-only.xmp"][0]
    two = vectors["tv-02-global-color.xmp"][0]
    five = vectors["tv-05-adaptive-with-global.xmp"][0]
    deflated = zipfile.ZIP_DEFLATED
    expected = {}

    def make(name, entries, verdict, **facts):
        build(os.path.join(folder, name), entries)
        expected[name] = dict({"verdict": verdict}, **facts)

    make("zip-01-valid-nested.zip", [("Test Vectors/", b"", 0o040755, zipfile.ZIP_STORED),
                                      ("Test Vectors/tv-01-exposure-only.xmp", one, file_, deflated),
                                      ("Test Vectors/More/tv-02-global-color.xmp", two, file_, deflated),
                                      ("Test Vectors/More/Deep/tv-05-adaptive-with-global.xmp", five, file_, zipfile.ZIP_STORED)],
         "accept", members=3, skipped=0, registrable=3)
    make("zip-02-traversal.zip", [("../tv-escape.xmp", one, file_, deflated)], "reject:pathSegment")
    make("zip-03-absolute-path.zip", [("/tmp/tv-absolute.xmp", one, file_, deflated)], "reject:absolutePath")
    make("zip-04-backslash.zip", [("folder\\tv-backslash.xmp", one, file_, deflated)], "reject:backslash")
    make("zip-05-drive-path.zip", [("C:/tv-drive.xmp", one, file_, deflated)], "reject:drivePath")
    make("zip-06-empty-segment.zip", [("folder//tv-empty-segment.xmp", one, file_, deflated)], "reject:pathSegment")
    make("zip-07-exact-duplicate.zip", [("tv-duplicate.xmp", one, file_, deflated), ("tv-duplicate.xmp", two, file_, deflated)],
         "reject:duplicatePath")
    make("zip-08-case-collision.zip", [("TV-Case.xmp", one, file_, deflated), ("tv-case.xmp", two, file_, deflated)],
         "reject:duplicatePath")
    composed = unicodedata.normalize("NFC", "tv-caf\u00e9.xmp")
    decomposed = unicodedata.normalize("NFD", "tv-caf\u00e9.xmp")
    make("zip-09-nfc-collision.zip", [(composed, one, file_, deflated), (decomposed, two, file_, deflated)], "reject:duplicatePath")
    make("zip-10-symlink.zip", [("tv-link.xmp", b"/etc/hosts", 0o120777, zipfile.ZIP_STORED)], "reject:symlink")
    make("zip-11-oversized-member.zip", [("tv-oversized.xmp", b"\x20" * ((8 << 20) + 1), file_, deflated)], "reject:memberTooLarge")
    make("zip-12-excessive-count.zip", [(f"tv-{index:04d}.xmp", b"x", file_, zipfile.ZIP_STORED) for index in range(1001)],
         "reject:tooManyEntries")
    make("zip-13-wrong-extension-only.zip", [("readme.txt", b"TruongRoom test vector\n", file_, deflated)], "reject:noXMPMember")
    make("zip-14-tampered-crc.zip", [("tv-crc.xmp", one, file_, zipfile.ZIP_STORED)], "reject:checksumMismatch")
    patch(os.path.join(folder, "zip-14-tampered-crc.zip"), "tv-crc.xmp", crc=(zlib.crc32(one) ^ 0x00FF00FF) & 0xFFFFFFFF)
    make("zip-15-lying-declared-size.zip", [("tv-lying.xmp", two, file_, deflated)], "reject:sizeExceedsDeclared")
    patch(os.path.join(folder, "zip-15-lying-declared-size.zip"), "tv-lying.xmp", size=len(two) // 2)
    make("zip-16-truncated.zip", [("tv-truncated.xmp", one, file_, deflated)], "reject:unreadableArchive")
    path = os.path.join(folder, "zip-16-truncated.zip")
    with open(path, "rb") as handle:
        whole = handle.read()
    with open(path, "wb") as handle:
        handle.write(whole[: len(whole) - 30])
    make("zip-17-declared-size-bomb.zip", [("tv-bomb.xmp", b"\x20" * (16 << 20), file_, deflated)], "reject:sizeExceedsDeclared")
    patch(os.path.join(folder, "zip-17-declared-size-bomb.zip"), "tv-bomb.xmp", size=1024)
    # ADR-054.1: other files are listed, the develop presets register.
    make("pack-with-other-files.zip", [
        ("Pack/tv-01-exposure-only.xmp", one, file_, deflated), ("Pack/tv-11-look.xmp", vectors["tv-11-look.xmp"][0], file_, deflated),
        ("Pack/readme.txt", b"TruongRoom test vector pack\n", file_, deflated), ("Pack/.DS_Store", b"\x00\x00\x00\x01Bud1", file_, deflated),
        ("__MACOSX/Pack/._tv-01-exposure-only.xmp", b"\x00\x05\x16\x07\x00\x02\x00\x00Mac OS X", file_, deflated),
        ("Pack/tv-05-adaptive-with-global.xmp", five, file_, deflated)],
         "accept", members=3, skipped=3, registrable=2)
    # All-or-nothing: one damaged member rejects the pack.
    make("pack-one-invalid-member.zip", [
        ("Pack/tv-01-exposure-only.xmp", one, file_, deflated), ("Pack/tv-02-global-color.xmp", two, file_, deflated),
        ("Pack/h-09-conflicting-duplicate.xmp", hostile_vectors["h-09-conflicting-duplicate.xmp"][0], file_, deflated)],
         "accept", members=3, skipped=0, registrable=0, unitRejected=True)
    make("pack-one-doctype-member.zip", [
        ("Pack/tv-01-exposure-only.xmp", one, file_, deflated), ("Pack/h-01-doctype.xmp", hostile_vectors["h-01-doctype.xmp"][0], file_, deflated)],
         "accept", members=2, skipped=0, registrable=0, unitRejected=True)
    return expected


# ---- preset-library manifest seeds ---------------------------------------------------------------------------


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def library_seeds():
    capability = "c" * 64
    classification = {"applicable": 1, "capabilityHash": capability, "classifiedSequence": 1, "corrections": 0,
                      "counts": {"deferred": 0, "inert": 0, "invalid": 0, "metadata": 16, "substituted": 0, "supported": 1,
                                 "unknown": 0, "unsupported": 0},
                      "defaultAssumed": 0, "outcome": "fully", "unverifiedMapping": 0, "warnings": []}
    version = {"byteLength": 1234, "classifications": [classification], "createdSequence": 1, "ordinal": 1, "origin": "xmpFile",
               "sourceSHA256": "a" * 64, "tableVersion": "crs-fields/1", "typedHash": "b" * 64,
               "versionID": "10000000-0000-4000-8000-000000000001"}
    one = {"createdSequence": 1, "currentVersion": version["versionID"], "deletedSequence": None, "externalUUID": uuid_hex(0xA001),
           "favorite": False, "group": GROUP, "name": "TV 01 Exposure Only", "presetID": "20000000-0000-4000-8000-000000000001",
           "versions": [version]}
    second = dict(version, ordinal=2, versionID="10000000-0000-4000-8000-000000000002", sourceSHA256="d" * 64, createdSequence=2,
                  classifications=[dict(classification, classifiedSequence=2, outcome="partial",
                                        warnings=["processVersionAbsent", "processVersionOlder"])])
    two = dict(one, versions=[version, second], currentVersion=second["versionID"], favorite=True, name="TV caf\u00e9 \u2014 revised")
    tombstone = dict(one, presetID="20000000-0000-4000-8000-000000000002", deletedSequence=3, externalUUID=None, group="",
                     versions=[dict(version, versionID="10000000-0000-4000-8000-000000000003", sourceSHA256="e" * 64)],
                     currentVersion="10000000-0000-4000-8000-000000000003")

    def library(sequence, items, **more):
        return dict({"format": "app.truongroom.develop-presets", "formatVersion": 1, "presets": items, "sequence": sequence}, **more)

    duplicate_source = dict(tombstone, deletedSequence=None,
                            versions=[dict(tombstone["versions"][0], sourceSHA256="a" * 64)])
    return {
        "01-empty.json": (canonical(library(0, [])), "accept"),
        "02-one-preset.json": (canonical(library(1, [one])), "accept"),
        "03-versions-tombstone-unicode.json": (canonical(library(3, [two, tombstone])), "accept"),
        "04-pretty-unsorted.json": (json.dumps(library(1, [one]), indent=2).encode("utf-8"), "accept"),
        "05-duplicate-source.json": (canonical(library(3, [one, duplicate_source])), "reject:integrity"),
        "06-newer-version.json": (canonical(dict(library(1, [one]), formatVersion=2)), "reject:unsupported"),
        "07-unknown-key.json": (canonical(library(1, [one], extra=True)), "reject:malformed"),
        "08-current-version-missing.json": (canonical(library(1, [dict(one, currentVersion="10000000-0000-4000-8000-0000000000ff")])),
                                            "reject:integrity"),
        "09-sequence-behind.json": (canonical(library(0, [one])), "reject:integrity"),
        "10-duplicate-key.json": (canonical(library(0, [])).replace(b'"sequence":0', b'"sequence":0,"sequence":0'), "reject:malformed"),
    }


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.write(data)


def main():
    vectors = presets()
    hostile_vectors = hostile()
    manifest = {"schema": 1, "capabilitySet": [{"operation": name, "version": version} for name, version in CAPABILITIES], "tableVersion": "crs-fields/4",
                "note": "Synthetic, project-made test vectors with no creative intent (ADR-018). Expectations are stated by hand.",
                "presets": {}, "hostile": {}, "packs": {}}
    for name, (data, expectation) in sorted(vectors.items()):
        write(os.path.join(HERE, "presets", name), data)
        manifest["presets"][name] = dict(expectation, sha256=hashlib.sha256(data).hexdigest(), byteLength=len(data))
    for name, (data, verdict) in sorted(hostile_vectors.items()):
        write(os.path.join(HERE, "hostile", name), data)
        manifest["hostile"][name] = {"verdict": verdict, "sha256": hashlib.sha256(data).hexdigest(), "byteLength": len(data)}
    os.makedirs(os.path.join(HERE, "packs"), exist_ok=True)
    for name, facts in sorted(packs(os.path.join(HERE, "packs"), vectors, hostile_vectors).items()):
        with open(os.path.join(HERE, "packs", name), "rb") as handle:
            data = handle.read()
        manifest["packs"][name] = dict(facts, sha256=hashlib.sha256(data).hexdigest(), byteLength=len(data))
    write(os.path.join(HERE, "MANIFEST.json"), (json.dumps(manifest, indent=1, sort_keys=True) + "\n").encode("utf-8"))

    # Fuzz seeds: a few valid and hostile packets (small), and the manifest seeds.
    seeds = {}
    for name in ("tv-01-exposure-only.xmp", "tv-02-global-color.xmp", "tv-05-adaptive-with-global.xmp", "tv-15-element-form.xmp",
                 "tv-20-legacy-and-calibration.xmp"):
        seeds[name] = (vectors[name][0], "accept")
    for name in ("h-01-doctype.xmp", "h-06-truncated.xmp", "h-09-conflicting-duplicate.xmp", "h-12-curve-decreasing.xmp",
                 "h-17-not-xmp-root.xmp", "h-18-identical-duplicate.xmp", "h-21-instruction-without-data.xmp"):
        data, verdict = hostile_vectors[name]
        seeds[name] = (data, verdict if verdict.startswith("reject") else "accept")
    for name, (data, _) in seeds.items():
        write(os.path.join(SEEDS, "xmp", name), data)
    write(os.path.join(SEEDS, "xmp", "expect.json"),
          (json.dumps({name: verdict for name, (_, verdict) in sorted(seeds.items())}, indent=2) + "\n").encode("utf-8"))
    library = library_seeds()
    for name, (data, _) in library.items():
        write(os.path.join(SEEDS, "preset-library", name), data)
    write(os.path.join(SEEDS, "preset-library", "expect.json"),
          (json.dumps({name: verdict for name, (_, verdict) in sorted(library.items())}, indent=2) + "\n").encode("utf-8"))
    print(json.dumps({"presets": len(vectors), "hostile": len(hostile_vectors), "packs": len(manifest["packs"]),
                      "xmpSeeds": len(seeds), "librarySeeds": len(library)}))


if __name__ == "__main__":
    main()
