#!/usr/bin/env python3
"""INT-3 independent preset oracle: what a Lightroom-format develop preset sets in this build, and what a
preset's native settings do to a recipe. Standard library only; it shares no code with the app.

It is written from the public field table (Tests/Fixtures/xmp/crs-field-table.public.csv: rows, classes,
inert rules, native operation and parameter columns), the operator sheets' XMP mapping notes (S08–S09
sheet 8, S10–S15 sheet 8, the S16/S16b briefs) and the S22 brief section 5 value rules, never from the
Swift sources. Used by verify_presets.py (V-P3 apply oracle, self-test against the hand-stated
MANIFEST.json), verify_preset_export.py (V-P7) and, read-only and counts-only, by the local private
fixture estimate (TestWork; nothing derived from a private file is committed).

  preset_field_oracle.py --classify <file.xmp> [...] [--capabilities op:ver,...]   counts per file (JSON)
  preset_field_oracle.py --self-test                                              unit checks of the rules

The rules (structural; "settings mapped", never "looks like Lightroom"):
- a field is supported when its row is a Beta 1 row with a native operation this build renders and its
  value converts; deferred when the operation is not rendered (or per-photo Auto); unsupported when the
  value has no counterpart; unknown without a row; inert or metadata per the table;
- White balance: As Shot → no operation; Custom + Temperature + Tint → custom (both needed); Temperature
  and Tint without WhiteBalance → custom (unverified); under another mode they are a readout (inert);
  Auto deferred; the illuminants unsupported;
- Dehaze (ADR-130: dehaze v1, approximate — not matching Lightroom) is an ordinary integer row; AutoTone False inert,
  True deferred;
- Defringe (ADR-096: carried, not rendered, until R1; not in BETA1): with the operation not among the capabilities, a number of
  a colour whose DefringeXAmount is 0 or not stated is inert, and every number of a colour with another amount is deferred;
- curves replace the channel (2…64 knots, x 0 → 255 strictly increasing); ToneCurveName2012 is a label;
  the three parametric splits together, strictly increasing within 1…99;
- grading: a hue of 360 is 0; vignette style 1 only; Luminance Detail / Color Detail / Color Smoothness
  only at 50; SharpenRadius to tenths (rounded); Exposure2012 to hundredths (rounded);
- Transform: whole units for Vertical/Horizontal/Aspect/Scale, tenths for Rotate/X/Y, clamped to the
  sliders; a non-zero PerspectiveUpright makes every Transform field unsupported; an explicit 0 (Scale 100)
  is applied, not inert (the rows have no inert rule, ADR-115 area review EF finding 5), and carries no
  unverified label (0 maps to 0 whatever the signs and units);
- crop (unverified): the preset setting holds the edges and angle as given, clamped and ordered; HasCrop False clears
  it. Applied to a photo whose size the app knows, a turned crop is Lightroom's corners (H4, ADR-099.2a, measured in
  E-LRP batch 1), which this oracle does not replay (reported unreplayed); at 0 degrees H4 is the edges as given.
  A sidecar or catalog import also knows the photo's orientation and takes the corners and the Transform from the
  unrotated sensor frame (H5, crs-map/7, E-LRP batch 2); preset applications (what this oracle replays) do not;
- CameraProfile: Adobe Standard substituted; Camera Monochrome substituted by the B&W treatment;
  Camera Faithful unsupported (no matched look); others unsupported.
"""

import argparse
import csv
import json
import os
import re
import sys
from decimal import ROUND_HALF_UP, Decimal, InvalidOperation
from xml.etree import ElementTree

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import catalog_history_checks as _history  # noqa: E402  (the verifier's ProcessBump2 mirror, ADR-144)
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
DEFAULT_TABLE = os.path.join(REPO_ROOT, "Tests", "Fixtures", "xmp", "crs-field-table.public.csv")
CRS = "http://ns.adobe.com/camera-raw-settings/1.0/"
RDF = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
XML_LANG = "{http://www.w3.org/XML/1998/namespace}lang"

BANDS = ("red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta")
TONE = ("contrast", "highlights", "shadows", "whites", "blacks")
# Every operation the Beta 1 graph renders (INT-3), at version 1 except `perspective`, whose new values are version 2
# (ADR-099.3: OP-PERSPECTIVE-2, Lightroom's measured Rotate/Aspect/offsets).
BETA1 = {name: "1" for name in ("whiteBalance", "noiseReduction", "exposure", "detailBand", "basicTone", "presence", "toneCurve",
                                "colorMixer", "colorGrade", "sharpen", "perspective", "crop", "postCropVignette", "grain",
                                # Batch B1-H: S17b's lens operations and S17c's Remove Chromatic Aberration.
                                "lensProfile", "lensManual", "caAuto",
                                # Batch B1-J: S18a's camera look (no XMP row maps to it before S18c).
                                "cameraLook",
                                # ADR-130: Dehaze ships approximate (card 5's H-c/N-b), version 1.
                                "dehaze")}
BETA1["perspective"] = "2"
BETA1["grain"] = "4"  # ADR-103: grain v4 (OP-GRAIN-4)
BETA1["caAuto"] = "2"  # ADR-131 item 3: FT-177 AutoLateralCA maps to caAuto v2 (OP-CA-AUTO-1 v2) at field map crs-map/11
# ADR-140 P5 (field map crs-map/13): the post-crop vignette rows FT-141…146 map to postCropVignette v2 (VG-1) and the tone
# curve rows FT-071…082 to toneCurve v2 (V5-PC).
BETA1["postCropVignette"] = "2"
BETA1["toneCurve"] = "2"
# ADR-144 (PLAN §4 "Field map crs-map/14"; P5v): with ProcessBump2 on, the basicTone rows FT-038…042 map to basicTone v2
# (10-WB Whites/Blacks; all five rows, one operation), FT-047/048 to presence v2 (vibrance v2) and FT-148…150 to grain v5
# (G12). With it off they stay at basicTone 1, presence 1 and grain 4. The mirror is catalog_history_checks'
# (PROCESS_BUMP2_SHIPPED, TR_VERIFIER_PROCESS_BUMP2); BETA1 is updated in place when it changes.
PROCESS_BUMP2_ROW_VERSIONS = {True: {"basicTone": "2", "presence": "2", "grain": "5"},
                              False: {"basicTone": "1", "presence": "1", "grain": "4"}}


def _process_bump2_changed(enabled):
    BETA1.update(PROCESS_BUMP2_ROW_VERSIONS[bool(enabled)])


_history.PROCESS_BUMP2_LISTENERS.append(_process_bump2_changed)
_process_bump2_changed(_history.PROCESS_BUMP2_ENABLED)
# ADR-096: S17d's Defringe (FT-186…191) is carried by the build but not rendered until R1 (E-DF outcome C): it is not in
# BETA1 while DEFRINGE_DEFERRED. R1 moves it back into BETA1 (capabilities including "defringe" apply it as before).
DEFRINGE_DEFERRED = True
DEFRINGE_AMOUNT = {"Purple": "DefringePurpleAmount", "Green": "DefringeGreenAmount"}
if not DEFRINGE_DEFERRED:
    BETA1["defringe"] = "1"
# S17b: `LensProfileSetup` is reported and sets nothing (a preset never assigns a profile).
LENS_SETUPS = {"LensDefaults", "Auto", "Custom"}
ILLUMINANTS = {"Daylight", "Cloudy", "Shade", "Tungsten", "Fluorescent", "Flash"}
UNAVAILABLE_NOISE = {"luminanceDetail", "colorDetail", "colorSmoothness"}
PERSPECTIVE_UNITS = {"vertical": (1, -100, 100), "horizontal": (1, -100, 100), "aspect": (1, -100, 100), "scale": (1, 50, 150),
                     "rotate": (10, -100, 100), "x": (10, -1000, 1000), "y": (10, -1000, 1000)}
SPLIT_NAMES = ("ParametricShadowSplit", "ParametricMidtoneSplit", "ParametricHighlightSplit")
CROP_NAMES = ("HasCrop", "CropTop", "CropLeft", "CropBottom", "CropRight", "CropAngle")


# ---- the public table ------------------------------------------------------------------------------------

class Table:
    def __init__(self, path=DEFAULT_TABLE):
        self.rows = {}
        self.wildcards = []
        with open(path, encoding="utf-8", newline="") as handle:
            for row in csv.DictReader(handle):
                if row["namespace_uri"] != CRS or row["scope"] not in ("global", "metadata"):
                    continue
                if row["path"].endswith("*"):
                    self.wildcards.append(row)
                elif "/" not in row["path"]:
                    self.rows[row["path"]] = row

    def row(self, name):
        if name in self.rows:
            return self.rows[name]
        for row in self.wildcards:
            prefix = row["path"][:-1]
            if name.startswith(prefix) and len(name) > len(prefix):
                return row
        return None


# ---- an independent XMP read ----------------------------------------------------------------------------

def read_preset(data):
    """{'fields': [(name, value)], 'corrections': [adaptive?]} of the Camera Raw properties of a packet's
    rdf:Description elements. A value is a str (scalar), ('seq', [items]), ('alt', [texts]), ('bag', None) or ('struct', True):
    a struct is read only when it has members, so it is never empty (a zeroOrEmpty row's struct is not inert: crs:LensBlur
    with members is the excluded feature, as CRSField.isInertValue reads it; it was read as empty before, tv-26)."""
    lowered = re.sub(rb"<!--.*?-->", b"", data, flags=re.DOTALL).lower()
    if b"<!doctype" in lowered or b"<!entity" in lowered:
        raise ValueError("a document type declaration")
    if data.startswith(b"\xef\xbb\xbf"):
        data = data[3:]
    root = ElementTree.fromstring(data)
    rdf_root = root if root.tag == "{%s}RDF" % RDF else root.find(".//{%s}RDF" % RDF)
    if rdf_root is None:
        raise ValueError("no rdf:RDF")
    prefix = "{%s}" % CRS
    fields, corrections = [], []
    for description in rdf_root.findall("{%s}Description" % RDF):
        for name, value in description.attrib.items():
            if name.startswith(prefix):
                fields.append((name[len(prefix):], value))
        for child in description:
            if not child.tag.startswith(prefix):
                continue
            local = child.tag[len(prefix):]
            if local == "MaskGroupBasedCorrections":
                for item in child.iter("{%s}li" % RDF):
                    holder = item.find("{%s}Description" % RDF)
                    holder = holder if holder is not None else item
                    if (prefix + "CorrectionAmount") in holder.attrib or holder.find(prefix + "CorrectionMasks") is not None:
                        masks = holder.find(prefix + "CorrectionMasks")
                        adaptive = False
                        if masks is not None:
                            adaptive = any((prefix + "MaskSubType") in mask.attrib for mask in masks.iter("{%s}li" % RDF))
                        corrections.append(adaptive)
                continue
            seq = child.find("{%s}Seq" % RDF)
            alt = child.find("{%s}Alt" % RDF)
            bag = child.find("{%s}Bag" % RDF)
            if seq is not None:
                fields.append((local, ("seq", [item.text or "" for item in seq.findall("{%s}li" % RDF)])))
            elif alt is not None:
                fields.append((local, ("alt", [item.text or "" for item in alt.findall("{%s}li" % RDF)])))
            elif bag is not None:
                fields.append((local, ("bag", None)))
            elif len(child) or any(key.startswith("{%s}" % CRS) for key in child.attrib):
                fields.append((local, ("struct", True)))
            else:
                fields.append((local, child.text or ""))
    # Identical duplicates collapse (a conflicting one makes the file invalid; such files never register).
    seen, unique = {}, []
    for name, value in fields:
        if name in seen:
            if seen[name] != value and not _same_number(seen[name], value):
                raise ValueError("conflicting values of " + name)
            continue
        seen[name] = value
        unique.append((name, value))
    return {"fields": unique, "corrections": corrections}


def _same_number(a, b):
    try:
        return isinstance(a, str) and isinstance(b, str) and Decimal(a) == Decimal(b)
    except InvalidOperation:
        return False


# ---- lexical helpers -------------------------------------------------------------------------------------

def integer(text):
    if not isinstance(text, str) or not re.fullmatch(r"[+-]?[0-9]{1,18}", text):
        return None
    return int(text)


def decimal(text):
    if not isinstance(text, str) or not re.fullmatch(r"[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)", text):
        return None
    return Decimal(text)


def boolean(text):
    return {"True": True, "true": True, "False": False, "false": False}.get(text) if isinstance(text, str) else None


def half_up(value):
    """Round half away from zero (Swift's .toNearestOrAwayFromZero)."""
    return int(Decimal(value).quantize(Decimal(1), rounding=ROUND_HALF_UP))


def knots_of(value):
    if not (isinstance(value, tuple) and value[0] == "seq"):
        return None
    knots = []
    for item in value[1]:
        match = re.fullmatch(r"\s*([0-9]+)\s*,\s*([0-9]+)\s*", item)
        if not match:
            return None
        knots.append([int(match.group(1)), int(match.group(2))])
    if not 2 <= len(knots) <= 64 or knots[0][0] != 0 or knots[-1][0] != 255 or any(k[1] > 255 for k in knots):
        return None
    if any(b[0] <= a[0] for a, b in zip(knots, knots[1:])):
        return None
    return knots


# ---- the native path of each mapped row ------------------------------------------------------------------

def native_target(row):
    """(path, kind) the row sets, from the table's native columns; None for a row without a native mapping."""
    operation, parameter = row["native_operation"], row["native_parameter"]
    if not operation:
        return None
    match = re.fullmatch(r"(hue|saturation|luminance|gray)\[([0-7])\]", parameter)
    if operation == "colorMixer" and match:
        return ("colorMixer.%s.%s" % (match.group(1), BANDS[int(match.group(2))]), "int")
    match = re.fullmatch(r"parametric\.splits\[([0-2])\]", parameter)
    if match:
        return ("toneCurve.parametric.splits", "split")
    if operation == "toneCurve" and parameter in ("master", "red", "green", "blue"):
        return ("toneCurve." + parameter, "curve")
    if operation == "toneCurve" and parameter == "label":
        return (None, "label")
    if operation == "whiteBalance":
        return ("whiteBalance.setting", "wb")
    if operation == "exposure":
        return ("exposure.ev", "exposure")
    if operation == "colorMixer" and parameter == "mode":
        return ("colorMixer.mode", "mode")
    if operation == "sharpen" and parameter == "radiusTenths":
        return ("sharpen.radiusTenths", "radius")
    if operation == "postCropVignette" and parameter == "style":
        return ("postCropVignette.style", "style")
    if operation == "noiseReduction" and parameter in UNAVAILABLE_NOISE:
        return ("noiseReduction." + parameter, "fixed50")
    if operation == "crop":
        return ("crop.constrain", "constrain") if parameter == "constrain" else ("crop.geometry", "crop")
    if operation == "perspective":
        return ("perspective." + parameter, "perspective")
    if operation == "lensProfile" and parameter == "selection.mode":
        return (None, "lensSetup")
    if operation == "colorGrade":
        return ("colorGrade." + parameter, "grade")
    return ("%s.%s" % (operation, parameter), "int")


# ---- classification ---------------------------------------------------------------------------------------

def classify(preset, capabilities=None, table=None, destination=None):
    """Counts, outcome, applicable rows and native settings of a read preset (``read_preset``) under the
    capabilities (operation -> version text). `destination` may give {"rendered": bool, "decoder": str}."""
    capabilities = BETA1 if capabilities is None else capabilities
    table = table or Table()
    fields = dict(preset["fields"])
    names = [name for name, _ in preset["fields"]]
    outcomes, settings, applied, unverified = {}, {}, [], []
    counts = dict.fromkeys(("metadata", "inert", "supported", "substituted", "deferred", "unsupported", "unknown"), 0)

    def put(name, outcome, path_values=None, row=None, mark_unverified=False):
        outcomes[name] = outcome
        counts[outcome] += 1
        if path_values is not None and row is not None:
            settings.update(path_values)
            applied.append(row["row_id"])
        if mark_unverified:
            unverified.append(name)

    wb_mode = fields.get("WhiteBalance")
    upright = decimal(fields.get("PerspectiveUpright")) if "PerspectiveUpright" in fields else None
    for name in names:
        value = fields[name]
        row = table.row(name)
        if row is None:
            put(name, "unknown")
            continue
        is_unverified = row["unverified_mapping"] == "yes"
        if name in ("Temperature", "Tint"):
            if wb_mode is not None and wb_mode != "Custom":
                put(name, "inert")
                continue
            if wb_mode is None:
                is_unverified = True
        if name == "WhiteBalance":
            if value == "Auto":
                put(name, "deferred")
                continue
            if value in ILLUMINANTS:
                put(name, "unsupported")
                continue
        if name == "AutoTone":
            put(name, "inert" if boolean(value) is False else "deferred")
            continue
        if name == "CameraProfile":
            if value == "":
                put(name, "inert")
            elif value == "Adobe Standard":
                put(name, "substituted")
            elif value == "Camera Monochrome" and "colorMixer" in capabilities:
                put(name, "substituted", {"colorMixer.mode": "grayscale"}, row)
            else:
                put(name, "unsupported")
            continue
        # Inert rules.
        rule = row["inert_rule"]
        number = decimal(value) if isinstance(value, str) else None
        if rule == "always":
            put(name, "inert")
            continue
        if rule == "zeroOrEmpty" and (value == "" or number == 0 or (isinstance(value, tuple) and not value[1])):
            put(name, "inert")
            continue
        if rule.startswith("number:") and number is not None and number == Decimal(rule.split(":", 1)[1]):
            put(name, "inert")
            continue
        support = row["support_class"]
        if support == "metadata":
            put(name, "metadata")
            continue
        if support in ("inert-bookkeeping", "r1-unassigned", "r2", "excluded", "unsupported"):
            put(name, "unsupported")
            continue
        if support == "beta2-local":
            put(name, "deferred")
            continue
        if support == "beta3-adaptive":
            put(name, "deferred")
            continue
        target = native_target(row)
        if target is None:
            put(name, "unsupported")
            continue
        if row["enum_values"] and value not in row["enum_values"].split("|"):
            put(name, "unsupported")
            continue
        if row["native_operation"] == "defringe" and DEFRINGE_DEFERRED and capabilities.get("defringe") != row["native_version"]:
            # ADR-096: a colour whose amount is 0 (or not stated) changes nothing: inert; otherwise not applied (deferred to R1).
            color = "Purple" if name.startswith("DefringePurple") else "Green"
            amount = decimal(fields.get(DEFRINGE_AMOUNT[color])) if DEFRINGE_AMOUNT[color] in fields else Decimal(0)
            if amount == 0:
                put(name, "inert")
            else:
                put(name, "deferred", mark_unverified=is_unverified)
            continue
        if capabilities.get(row["native_operation"]) != row["native_version"]:
            put(name, "deferred", mark_unverified=is_unverified)
            continue
        converted = convert(name, value, row, target, fields, upright)
        if converted is None:
            put(name, "deferred")  # no converter (none exists in this build for a rendered operation)
            continue
        if isinstance(converted, str):
            put(name, "unsupported", mark_unverified=is_unverified)
            continue
        if destination and blocked(converted, destination, name):
            put(name, "unsupported", mark_unverified=is_unverified)
            continue
        if row["native_operation"] == "perspective" and converted == {native_target(row)[0]: 100 if name == "PerspectiveScale" else 0}:
            is_unverified = False  # a neutral Transform value maps exactly (ADR-115 area review EF finding 5)
        put(name, "supported", converted, row, mark_unverified=is_unverified)
    corrections = preset["corrections"]
    settings_count = sum(counts[k] for k in ("supported", "substituted", "deferred", "unsupported", "unknown"))
    if settings_count == 0 and not corrections:
        outcome = "unsupported"
    elif any(corrections):
        outcome = "needsAdaptive"
    elif counts["deferred"] + counts["unsupported"] + counts["unknown"] > 0 or corrections:
        outcome = "partial"
    else:
        outcome = "fullyWithSubstitutions" if counts["substituted"] else "fully"
    return {"outcome": outcome, "counts": counts, "applicable": len(applied), "applied": sorted(applied), "settings": settings,
            "corrections": len(corrections), "fields": outcomes, "unverified": sorted(unverified)}


def blocked(settings, destination, name):
    if destination.get("rendered") and (name in ("Temperature", "Tint")
                                        or any(p.startswith(("whiteBalance.", "noiseReduction.")) and not default(p, v)
                                               for p, v in settings.items())):
        return True
    decoder = destination.get("decoder")
    if decoder is not None and decoder != "8" and settings.get("noiseReduction.luminance", 0) != 0:
        return True
    return False


DEFAULTS = {"whiteBalance.setting": {"mode": "asShot"}, "noiseReduction.luminanceDetail": 50, "noiseReduction.colorDetail": 50,
            "noiseReduction.colorSmoothness": 50, "noiseReduction.color": 25}


def default(path, value):
    return DEFAULTS.get(path, 0) == value


def convert(name, value, row, target, fields, upright):
    """{path: value} the field sets ({} for a part of one setting, a label), a str reason when the value has no
    counterpart, None when there is no converter."""
    path, kind = target
    low = int(row["minimum"]) if re.fullmatch(r"-?[0-9]+", row["minimum"] or "") else None
    high = int(row["maximum"]) if re.fullmatch(r"-?[0-9]+", row["maximum"] or "") else None
    if kind == "int":
        number = integer(value)
        if number is None or (low is not None and not low <= number <= high):
            return "range"
        return {path: number}
    if kind == "grade":
        number = integer(value)
        if number is None:
            return "range"
        if path.endswith(".hue"):
            number = 0 if number == 360 else number
            return {path: number} if 0 <= number <= 359 else "range"
        limits = (-100, 100) if path.endswith((".lum", "balance")) else (0, 100)
        return {path: number} if limits[0] <= number <= limits[1] else "range"
    if kind == "exposure":
        number = decimal(value)
        if number is None or not -5 <= number <= 5:
            return "range"
        return {path: half_up(number * 100)}
    if kind == "radius":
        number = decimal(value)
        if number is None:
            return "range"
        tenths = half_up(number * 10)
        return {path: tenths} if 5 <= tenths <= 30 else "range"
    if kind == "fixed50":
        return {path: 50} if integer(value) == 50 else "unavailable"
    if kind == "style":
        return {path: "highlightPriority"} if integer(value) == 1 else "style"
    if kind == "label":
        return {}
    if kind == "lensSetup":
        return {} if value in LENS_SETUPS else "lensSetup"
    if kind == "curve":
        knots = knots_of(value)
        return {path: knots} if knots is not None else "curve"
    if kind == "mode":
        if name == "ConvertToGrayscale":
            flag = boolean(value)
        else:
            flag = {"Black & White": True, "Color": False}.get(value)
        if flag is None:
            return "mode"
        return {path: "grayscale" if flag else "color"}
    if kind == "split":
        splits = [integer(fields.get(n)) for n in SPLIT_NAMES]
        if any(s is None for s in splits):
            return "splits"
        if not (1 <= splits[0] < splits[1] < splits[2] <= 99):
            return "splits"
        return {path: splits} if name == SPLIT_NAMES[0] else {}
    if kind == "wb":
        temperature, tint = integer(fields.get("Temperature")), integer(fields.get("Tint"))
        custom = None
        if temperature is not None and tint is not None and 2000 <= temperature <= 50000 and -150 <= tint <= 150:
            custom = {"mode": "custom", "temperature": temperature, "tint": tint}
        if name == "WhiteBalance":
            if value == "As Shot":
                return {path: {"mode": "asShot"}}
            if value == "Custom":
                return {path: custom} if custom else "custom needs both"
            return "white balance"
        if custom is None:
            return "custom needs both"
        if "WhiteBalance" not in fields and name == "Temperature":
            return {path: custom}
        return {}
    if kind == "perspective":
        if upright is not None and upright != 0:
            return "upright"
        number = decimal(value)
        if number is None:
            return "number"
        field = path.split(".", 1)[1]
        units, low_units, high_units = PERSPECTIVE_UNITS[field]
        stored = half_up(number * units)
        return {path: min(max(stored, low_units), high_units)}
    if kind == "constrain":
        flag = {"1": True, "True": True, "true": True, "0": False, "False": False, "false": False}.get(value)
        return {path: "on" if flag else "off"} if flag is not None else "constrain"
    if kind == "crop":
        carrier = next((n for n in CROP_NAMES if n in fields), None)
        if name != carrier:
            return {}
        crop = preset_crop(fields)
        return {path: crop} if crop is not None else {}
    return None


def preset_crop(fields):
    """The crop setting of a preset (H1, no orientation) as {left, top, right, bottom (millionths), angleHundredths}, or
    None when the fields describe no crop."""
    if boolean(fields.get("HasCrop")) is False:
        return {"left": 0, "top": 0, "right": 1_000_000, "bottom": 1_000_000, "angleHundredths": 0}
    present = [n for n in CROP_NAMES[1:] if n in fields]
    if boolean(fields.get("HasCrop")) is not True and not present:
        return None

    def edge(name, fallback):
        number = decimal(fields.get(name)) if name in fields else None
        return Decimal(fallback) if number is None else number

    left, top, right, bottom = edge("CropLeft", 0), edge("CropTop", 0), edge("CropRight", 1), edge("CropBottom", 1)
    angle = edge("CropAngle", 0)
    hundredths = max(min(half_up(angle * 100), 4500), -4500)
    left, right = min(left, right), max(left, right)
    top, bottom = min(top, bottom), max(top, bottom)

    def units(value):
        return half_up(min(max(value, Decimal(0)), Decimal(1)) * 1_000_000)

    out = {"left": min(max(units(left), 0), 999_999), "top": min(max(units(top), 0), 999_999),
           "right": min(max(units(right), 1), 1_000_000), "bottom": min(max(units(bottom), 1), 1_000_000), "angleHundredths": hundredths}
    if out["right"] <= out["left"]:
        out["right"] = out["left"] + 1
    if out["bottom"] <= out["top"]:
        out["bottom"] = out["top"] + 1
    return out


# ---- native settings applied to a parsed recipe (catalog_history_checks.parse_recipe form) ----------------

# E-LRP batch 2 (crs-map/7): where each EXIF orientation shows the stored image's axes, as the matrix taking a centred,
# y-down stored point to the displayed one (from the EXIF table: row 0 / column 0 shown at ...).
EXIF_DISPLAY = {1: ((1, 0), (0, 1)), 2: ((-1, 0), (0, 1)), 3: ((-1, 0), (0, -1)), 4: ((1, 0), (0, -1)),
                5: ((0, 1), (1, 0)), 6: ((0, -1), (1, 0)), 7: ((0, -1), (-1, 0)), 8: ((0, 1), (-1, 0))}


def _times(m, v):
    return (m[0][0] * v[0] + m[0][1] * v[1], m[1][0] * v[0] + m[1][1] * v[1])


def perspective_frame(perspective, orientation, to_display=True):
    """Lightroom's sensor-frame Transform values as displayed-frame values (or back), from what each slider does to the
    photo's sides: Horizontal > 0 enlarges the right (+x) side and Vertical > 0 the bottom (+y) side, so (H, V) is a
    vector of the enlarged side that turns with the photo; Aspect > 0 narrows x, so it changes sign when x and y
    exchange; Rotate changes sign with a mirror; the offset (X right, Y up) is a displacement vector."""
    m = EXIF_DISPLAY[orientation]
    if not to_display:
        m = ((m[0][0], m[1][0]), (m[0][1], m[1][1]))  # a signed permutation's inverse is its transpose
    det = m[0][0] * m[1][1] - m[0][1] * m[1][0]
    side = _times(m, (perspective["horizontal"], perspective["vertical"]))
    offset = _times(m, (perspective["xTenths"], -perspective["yTenths"]))
    return dict(perspective, horizontal=side[0], vertical=side[1], rotateTenths=det * perspective["rotateTenths"],
                aspect=perspective["aspect"] if m[0][0] != 0 else -perspective["aspect"], xTenths=offset[0], yTenths=-offset[1])


def apply_settings(parsed, settings, grain_seed=None, frame=None, grain_version=None):
    """The parse_recipe dict a recipe has after `settings` (native path -> value) were applied in table order.
    Returns (expected, unreplayed) where unreplayed names the settings this oracle cannot replay exactly (a crop on
    a photo with quarter turns or a flip, and a turned crop: ADR-099.2a converts it with the photo's size, H4).
    `frame` is the intent's {"w", "h", "orientation"} (crs-map/7): with an orientation other than 1 the Transform
    settings are Lightroom's sensor-frame numbers (set in that frame, then turned into the displayed one) and a crop
    is reported unreplayed (H5 converts its corners with the photo's size)."""
    out = json.loads(json.dumps(parsed))
    unreplayed = []
    orientation = (frame or {}).get("orientation", 1)
    sensor_transform = orientation != 1 and any(path.startswith("perspective.") for path in settings)
    sharpen = out["sharpen"] or {"amount": 0, "radiusTenths": 10, "detail": 25, "masking": 0}
    noise = out["noiseReduction"] or {"luminance": 0, "luminanceDetail": 50, "luminanceContrast": 0, "color": 25, "colorDetail": 50,
                                      "colorSmoothness": 50}
    band = out["detailBand"] or {"clarity": 0, "texture": 0}
    perspective = out["perspective"] or {"vertical": 0, "horizontal": 0, "rotateTenths": 0, "aspect": 0, "scale": 100, "xTenths": 0,
                                         "yTenths": 0}
    perspective_set = any(path.startswith("perspective.") for path in settings)
    # ADR-115 area review EF finding 11: a preset's Transform numbers are version 2 (BETA1) and are never set into a Transform
    # of another version; on such a photo they are set on identity. (A parse_recipe dict carries `perspectiveVersion`.)
    if perspective_set and out["perspective"] is not None and out.get("perspectiveVersion", int(BETA1["perspective"])) != int(BETA1["perspective"]):
        perspective = {"vertical": 0, "horizontal": 0, "rotateTenths": 0, "aspect": 0, "scale": 100, "xTenths": 0, "yTenths": 0}
    if sensor_transform:
        perspective = perspective_frame(perspective, orientation, to_display=False)
    grain_fields = {}
    defringe_fields = {}
    for path, value in settings.items():
        operation, _, key = path.partition(".")
        if path == "exposure.ev":
            out["hundredths"] = value
        elif path == "whiteBalance.setting":
            out["whiteBalance"] = None if value.get("mode") == "asShot" else dict(value)
        elif operation == "basicTone":
            out["tone"][key] = value
        elif operation == "detailBand":
            band[key] = value
        elif operation == "presence":
            out["presence"][key] = value
        elif path == "colorMixer.mode":
            out["mixer"]["mode"] = value
        elif operation == "colorMixer":
            field, name = key.split(".")
            out["mixer"][field][BANDS.index(name)] = value
        elif path == "toneCurve.parametric.splits":
            out["curve"]["splits"] = list(value)
        elif key.startswith("parametric."):
            out["curve"]["parametric"][("shadows", "darks", "lights", "highlights").index(key.split(".")[1])] = value
        elif operation == "toneCurve":
            out["curve"][key] = [list(k) for k in value]
        elif operation == "colorGrade":
            if key in ("balance", "blending"):
                out["grade"][key] = value
            else:
                grade_range, component = key.split(".")
                out["grade"][grade_range][component] = value
        elif operation == "sharpen":
            sharpen[key] = value
        elif operation == "noiseReduction":
            noise[key] = value
        elif path == "postCropVignette.style":
            out["vignette"]["style"] = value
        elif operation == "postCropVignette":
            out["vignette"][key] = value
        elif operation == "grain":
            grain_fields[key] = value
        elif operation == "defringe":
            defringe_fields[key] = value
        elif path == "dehaze.amount":
            # ADR-130: dehaze v1's amount; 0 is no operation (the recipe parser reads None).
            out["dehaze"] = value if value != 0 else None
        elif operation == "perspective":
            perspective[{"rotate": "rotateTenths", "x": "xTenths", "y": "yTenths"}.get(key, key)] = value
        elif path == "crop.geometry":
            base = out["crop"] or {"left": 0, "top": 0, "right": 1_000_000, "bottom": 1_000_000, "angleHundredths": 0, "aspect": "original",
                                   "quarterTurns": 0, "flipH": False, "constrain": False}
            if base["quarterTurns"] or base["flipH"] or value["angleHundredths"] != 0 or orientation != 1:
                unreplayed.append(path)
                continue
            if value["left"] == 0 and value["top"] == 0 and value["right"] == 1_000_000 and value["bottom"] == 1_000_000 \
                    and value["angleHundredths"] == 0:
                out["crop"] = dict(base, left=0, top=0, right=1_000_000, bottom=1_000_000, angleHundredths=0, aspect="original")
            else:
                out["crop"] = dict(base, aspect="free", **value)
        elif path == "crop.constrain":
            base = out["crop"] or {"left": 0, "top": 0, "right": 1_000_000, "bottom": 1_000_000, "angleHundredths": 0, "aspect": "original",
                                   "quarterTurns": 0, "flipH": False, "constrain": False}
            out["crop"] = dict(base, constrain=value == "on")
    if sensor_transform:
        perspective = perspective_frame(perspective, orientation, to_display=True)
    if grain_fields:
        grain = out["grain"]
        merged = dict(grain, **grain_fields)
        all_default = merged["amount"] == 0 and merged["size"] == 25 and merged["roughness"] == 50
        if grain["seed"] is not None:
            out["grain"] = merged
        elif not all_default and grain_seed is not None:
            # A new operation: grain version 4 (ADR-103; ADR-144 with ProcessBump2 on: 5; `grain_version` 1 replays a recipe
            # written before ADR-103, whose seed the caller checks against that version's rule); an existing one keeps its
            # seed and version (above).
            out["grain"] = dict(merged, seed=grain_seed, version=grain_version if grain_version is not None else _history.GRAIN_CURRENT_VERSION)
    if defringe_fields and "defringe" in out:
        # Batch B1-J (S17d; S17 brief section 10, written from the brief): each colour's window is set as a whole.
        # Both endpoints given: taken together when the low one is not above the high one, else the window stays;
        # one endpoint given: clamped to the photo's other endpoint, as a drag of that row would be. Every field at
        # its default is no operation.
        current = dict(out["defringe"] or {"purpleAmount": 0, "purpleHueLo": 30, "purpleHueHi": 70,
                                           "greenAmount": 0, "greenHueLo": 40, "greenHueHi": 60})
        for color in ("purple", "green"):
            low, high = current[color + "HueLo"], current[color + "HueHi"]
            new_low, new_high = defringe_fields.get(color + "HueLo"), defringe_fields.get(color + "HueHi")
            if new_low is not None and new_high is not None:
                if new_low <= new_high:
                    low, high = new_low, new_high
            elif new_low is not None:
                low = min(new_low, high)
            elif new_high is not None:
                high = max(new_high, low)
            current[color + "HueLo"], current[color + "HueHi"] = low, high
            if defringe_fields.get(color + "Amount") is not None:
                current[color + "Amount"] = defringe_fields[color + "Amount"]
        out["defringe"] = None if current == {"purpleAmount": 0, "purpleHueLo": 30, "purpleHueHi": 70,
                                              "greenAmount": 0, "greenHueLo": 40, "greenHueHi": 60} else current
    elif defringe_fields:
        unreplayed.extend("defringe." + key for key in sorted(defringe_fields))
    out["sharpen"] = None if sharpen == {"amount": 0, "radiusTenths": 10, "detail": 25, "masking": 0} else sharpen
    out["noiseReduction"] = None if noise == {"luminance": 0, "luminanceDetail": 50, "luminanceContrast": 0, "color": 25,
                                              "colorDetail": 50, "colorSmoothness": 50} else noise
    out["detailBand"] = None if band == {"clarity": 0, "texture": 0} else band
    if "detailBandVersion" in out:
        # ADR-095.3/ADR-134: the operation records version 1 when a preset creates it (new values record v1), an existing
        # operation keeps its recorded version, and no operation has no version (lease 12 S22a V-P3: "detailBandVersion:
        # expected null, recipe 1" when a preset added Clarity/Texture to a photo without them).
        if out["detailBand"] is None:
            out["detailBandVersion"] = None
        elif out["detailBandVersion"] is None:
            out["detailBandVersion"] = 1
    out["perspective"] = None if perspective == {"vertical": 0, "horizontal": 0, "rotateTenths": 0, "aspect": 0, "scale": 100,
                                                 "xTenths": 0, "yTenths": 0} else perspective
    if "perspectiveVersion" in out:
        # The operation is in the recipe iff a field differs from its default (S16 brief, recipe identity; PerspectiveValues
        # isIdentity: "the operation is not written"), so a Transform returned to identity has no version (lease 12 S22a RU-7:
        # Vertical 0 onto Vertical 20 left the base's version 2 expected on an absent operation). A Transform a preset set is
        # at version 2: the base's when it was version 2, otherwise new values (EF finding 11 above, ADR-099.3).
        if out["perspective"] is None:
            out["perspectiveVersion"] = None
        elif perspective_set:
            out["perspectiveVersion"] = int(BETA1["perspective"])
    if out["crop"] == {"left": 0, "top": 0, "right": 1_000_000, "bottom": 1_000_000, "angleHundredths": 0, "aspect": "original",
                       "quarterTurns": 0, "flipH": False, "constrain": False}:
        out["crop"] = None
    return out, unreplayed


# ---- the command intent's delta and the native document ---------------------------------------------------

def delta_settings(delta):
    """(settings, grain seed) of an intent's `delta` object ({"exposure": {"hundredths": n}, "basicTone": {"contrast": 10},
    "whiteBalance": {"setting": {...}}, "crop": {"geometry": {crop params}}, "grain": {"amount": 10, "seed": n}, ...})."""
    settings, seed = {}, None
    if not isinstance(delta, dict):
        raise ValueError("the delta is not an object")
    for operation, members in delta.items():
        if not isinstance(members, dict):
            raise ValueError("a delta member is not an object")
        for key, value in members.items():
            if operation == "exposure" and key == "hundredths":
                settings["exposure.ev"] = value
            elif operation == "grain" and key == "seed":
                seed = value
            elif operation == "crop" and key == "geometry":
                settings["crop.geometry"] = {
                    "left": half_up(Decimal(str(value["left"])) * 1_000_000), "top": half_up(Decimal(str(value["top"])) * 1_000_000),
                    "right": half_up(Decimal(str(value["right"])) * 1_000_000),
                    "bottom": half_up(Decimal(str(value["bottom"])) * 1_000_000),
                    "angleHundredths": half_up(Decimal(str(value["angle"])) * 100)}
            else:
                settings[operation + "." + key] = value
    return settings, seed


def native_document_settings(raw):
    """{path: value} of a native preset document's settings ({path: text or [items]} from an XML read), in the native
    lexical forms (S22c; INT-3). Raises ValueError for a form this oracle does not accept."""
    out = {}
    for path, value in raw.items():
        if path == "exposure.ev":
            match = re.fullmatch(r"([+-])?(0|[1-9][0-9]{0,2})\.([0-9]{2})", value or "")
            if not match:
                raise ValueError("exposure.ev is not canonical")
            magnitude = int(match.group(2)) * 100 + int(match.group(3))
            out[path] = -magnitude if match.group(1) == "-" else magnitude
        elif path == "whiteBalance.setting":
            if value == ["asShot"]:
                out[path] = {"mode": "asShot"}
            elif isinstance(value, list) and len(value) == 3:
                out[path] = {"mode": value[0], "temperature": canonical_integer(value[1]), "tint": canonical_integer(value[2])}
            else:
                raise ValueError("white balance form")
        elif path in ("toneCurve.master", "toneCurve.red", "toneCurve.green", "toneCurve.blue"):
            knots = knots_of(("seq", value)) if isinstance(value, list) else None
            if knots is None:
                raise ValueError("curve form")
            out[path] = knots
        elif path == "toneCurve.parametric.splits":
            out[path] = [canonical_integer(item) for item in value]
        elif path in ("colorMixer.mode", "postCropVignette.style"):
            out[path] = value
        else:
            out[path] = canonical_integer(value)
    return out


def canonical_integer(text):
    if not isinstance(text, str) or not re.fullmatch(r"0|[+-][1-9][0-9]{0,8}", text) or text.startswith("-0"):
        raise ValueError("not a canonical integer: %r" % (text,))
    return int(text)


# ---- self-test ---------------------------------------------------------------------------------------------

def packet(attributes, sequences=None):
    attrs = "".join('\n    crs:%s="%s"' % (k, v.replace("&", "&amp;")) for k, v in attributes)
    seqs = "".join("<crs:%s><rdf:Seq>%s</rdf:Seq></crs:%s>" % (k, "".join("<rdf:li>%s</rdf:li>" % i for i in items), k)
                   for k, items in (sequences or {}).items())
    return ('<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="%s"><rdf:Description rdf:about="" xmlns:crs="%s"%s>%s'
            "</rdf:Description></rdf:RDF></x:xmpmeta>" % (RDF, CRS, attrs, seqs)).encode()


def self_test():
    table = Table()
    problems = []

    def expect(label, actual, wanted):
        if actual != wanted:
            problems.append({"case": label, "actual": actual, "expected": wanted})

    base = [("PresetType", "Normal"), ("ProcessVersion", "15.4")]
    result = classify(read_preset(packet(base + [("WhiteBalance", "Custom"), ("Temperature", "5600"), ("Tint", "+8")])), table=table)
    expect("custom WB", result["settings"], {"whiteBalance.setting": {"mode": "custom", "temperature": 5600, "tint": 8}})
    expect("custom WB rows", result["applied"], ["FT-029", "FT-030", "FT-031"])
    result = classify(read_preset(packet(base + [("WhiteBalance", "Daylight"), ("Temperature", "5600"), ("Tint", "+8")])), table=table)
    expect("illuminant", (result["fields"]["WhiteBalance"], result["fields"]["Temperature"], result["outcome"]),
           ("unsupported", "inert", "partial"))
    result = classify(read_preset(packet(base + [("Dehaze", "0"), ("Exposure2012", "+0.333")])), table=table)
    # ADR-130: an explicit Dehaze 0 is applied like any other value (its row has no inert rule).
    expect("dehaze 0 applied, exposure rounded", (result["fields"]["Dehaze"], result["settings"], result["outcome"]),
           ("supported", {"dehaze.amount": 0, "exposure.ev": 33}, "fully"))
    result = classify(read_preset(packet(base + [("ParametricShadowSplit", "20")])), table=table)
    expect("one split alone", result["fields"]["ParametricShadowSplit"], "unsupported")
    splits = [("ParametricShadowSplit", "20"), ("ParametricMidtoneSplit", "50"), ("ParametricHighlightSplit", "80")]
    result = classify(read_preset(packet(base + splits)), table=table)
    expect("three splits", (result["settings"], result["applicable"]), ({"toneCurve.parametric.splits": [20, 50, 80]}, 3))
    result = classify(read_preset(packet(base + [("PostCropVignetteStyle", "3"), ("SharpenRadius", "+1.25")])), table=table)
    expect("style 3, radius rounded", (result["fields"]["PostCropVignetteStyle"], result["settings"]),
           ("unsupported", {"sharpen.radiusTenths": 13}))
    result = classify(read_preset(packet(base + [("PerspectiveVertical", "12"), ("PerspectiveRotate", "1.25"), ("PerspectiveScale", "100")])),
                      table=table)
    expect("transform", (result["settings"], result["fields"]["PerspectiveScale"]),
           ({"perspective.vertical": 12, "perspective.rotate": 13, "perspective.scale": 100}, "supported"))
    # ADR-115 area review EF finding 5: explicit Transform zeros (Scale 100) are applied, labelled exact.
    result = classify(read_preset(packet(base + [("PerspectiveVertical", "12"), ("PerspectiveHorizontal", "0"), ("PerspectiveScale", "100")])),
                      table=table)
    expect("transform zeros applied", (result["settings"], result["fields"]["PerspectiveHorizontal"], result["unverified"]),
           ({"perspective.vertical": 12, "perspective.horizontal": 0, "perspective.scale": 100}, "supported", ["PerspectiveVertical"]))
    zeros = [(name, "100" if name == "PerspectiveScale" else "0") for name in
             ("PerspectiveVertical", "PerspectiveHorizontal", "PerspectiveRotate", "PerspectiveScale", "PerspectiveAspect", "PerspectiveX",
              "PerspectiveY")]
    result = classify(read_preset(packet(base + zeros)), table=table)
    expect("reset-Transform preset", (result["outcome"], result["applicable"]), ("fully", 7))
    result = classify(read_preset(packet(base + [("PerspectiveUpright", "2"), ("PerspectiveVertical", "12")])), table=table)
    expect("upright", (result["fields"]["PerspectiveUpright"], result["fields"]["PerspectiveVertical"]), ("unsupported", "unsupported"))
    result = classify(read_preset(packet(base + [("SplitToningShadowHue", "360"), ("HueAdjustmentAqua", "-7")])), table=table)
    expect("hue 360 is 0; a band", result["settings"], {"colorGrade.shadows.hue": 0, "colorMixer.hue.aqua": -7})
    result = classify(read_preset(packet(base + [("HasCrop", "True"), ("CropLeft", "0.1"), ("CropRight", "0.9"), ("CropAngle", "2.5")])),
                      table=table)
    expect("crop", result["settings"], {"crop.geometry": {"left": 100000, "top": 0, "right": 900000, "bottom": 1000000,
                                                          "angleHundredths": 250}})
    expect("crop rows", result["applied"], ["FT-152", "FT-154", "FT-156", "FT-157"])
    result = classify(read_preset(packet(base + [("Exposure2012", "+0.50")])), capabilities={}, table=table)
    expect("no capability", (result["fields"]["Exposure2012"], result["applicable"]), ("deferred", 0))
    # ADR-131 item 3 (crs-map/11): FT-177 AutoLateralCA maps to caAuto version 2, the version this build's capability set
    # lists, so the switch is converted; a capability set of an earlier build (caAuto 1) defers it, as for grain v4 (ADR-103).
    row = table.row("AutoLateralCA") or {}
    expect("FT-177 row version = capability", (row.get("row_id"), row.get("native_operation"), row.get("native_version"), BETA1["caAuto"]),
           ("FT-177", "caAuto", "2", "2"))
    result = classify(read_preset(packet(base + [("AutoLateralCA", "1")])), table=table)
    expect("AutoLateralCA on (caAuto v2)", (result["fields"]["AutoLateralCA"], result["settings"], result["applied"], result["outcome"]),
           ("supported", {"caAuto.enabled": 1}, ["FT-177"], "fully"))
    result = classify(read_preset(packet(base + [("AutoLateralCA", "1")])), capabilities=dict(BETA1, caAuto="1"), table=table)
    expect("AutoLateralCA with caAuto 1 only", (result["fields"]["AutoLateralCA"], result["applicable"]), ("deferred", 0))
    # ADR-096: Defringe carried, not rendered (until R1): a colour with an amount is deferred, one at 0 or unstated is inert.
    fringe = [("DefringePurpleAmount", "5"), ("DefringePurpleHueLo", "30"), ("DefringePurpleHueHi", "70"), ("DefringeGreenAmount", "0"),
              ("DefringeGreenHueLo", "40"), ("DefringeGreenHueHi", "60"), ("Exposure2012", "+0.25")]
    result = classify(read_preset(packet(base + fringe)), table=table)
    if DEFRINGE_DEFERRED:
        expect("defringe deferred", ([result["fields"][n] for n, _ in fringe[:6]], result["settings"], result["outcome"]),
               (["deferred"] * 3 + ["inert"] * 3, {"exposure.ev": 25}, "partial"))
        result = classify(read_preset(packet(base + [("DefringeGreenHueLo", "20"), ("Exposure2012", "+0.25")])), table=table)
        expect("defringe hue without an amount", (result["fields"]["DefringeGreenHueLo"], result["outcome"]), ("inert", "fully"))
    result = classify(read_preset(packet(base + fringe)), capabilities=dict(BETA1, defringe="1"), table=table)
    expect("defringe rendered (R1)", (result["settings"].get("defringe.purpleAmount"), result["settings"].get("defringe.greenHueHi"),
                                      result["outcome"]), (5, 60, "fully"))
    parsed = {"hundredths": 0, "tone": dict.fromkeys(TONE, 0), "whiteBalance": None, "sharpen": None, "noiseReduction": None,
              "detailBand": None, "presence": {"saturation": 0, "vibrance": 0},
              "mixer": {"mode": "color", "hue": [0] * 8, "saturation": [0] * 8, "luminance": [0] * 8, "gray": [0] * 8},
              "curve": {"master": [[0, 0], [255, 255]], "red": [[0, 0], [255, 255]], "green": [[0, 0], [255, 255]],
                        "blue": [[0, 0], [255, 255]], "parametric": [0, 0, 0, 0], "splits": [25, 50, 75]},
              "grade": {"shadows": {"hue": 0, "sat": 0, "lum": 0}, "midtones": {"hue": 0, "sat": 0, "lum": 0},
                        "highlights": {"hue": 0, "sat": 0, "lum": 0}, "global": {"hue": 0, "sat": 0, "lum": 0}, "balance": 0, "blending": 50},
              "vignette": {"amount": 0, "midpoint": 50, "roundness": 0, "feather": 50, "highlights": 0, "style": "highlightPriority"},
              "grain": {"amount": 0, "size": 25, "roughness": 50, "seed": None}, "crop": None, "perspective": None}
    after, unreplayed = apply_settings(parsed, {"grain.amount": 20, "sharpen.amount": 40, "basicTone.contrast": 10}, grain_seed=7)
    # ADR-033/tv-26: crs:LensBlur with members (an excluded feature) is unsupported, never inert (zeroOrEmpty holds for an
    # empty value only), so a preset with it next to Exposure is partial.
    blur = packet(base + [("Exposure2012", "+0.25")]).replace(
        b"</rdf:Description>", b'<crs:LensBlur><rdf:Description crs:Version="1" crs:Active="true" crs:BlurAmount="50"/></crs:LensBlur>'
                               b"</rdf:Description>")
    result = classify(read_preset(blur), table=table)
    expect("lens blur struct", (result["fields"]["LensBlur"], result["counts"]["unsupported"], result["outcome"]), ("unsupported", 1, "partial"))
    # A new grain operation records the current grain version, stated here per ADR-144 (not read from the mirror): 5 with
    # ProcessBump2 on (shipped), 4 with it off (ADR-103). An explicit `grain_version` (a recipe written earlier) is kept.
    expect("apply", (after["grain"], after["sharpen"]["amount"], after["tone"]["contrast"], unreplayed),
           ({"amount": 20, "size": 25, "roughness": 50, "seed": 7, "version": 5 if _history.PROCESS_BUMP2_ENABLED else 4}, 40, 10, []))
    expect("apply grain version 4 (a recipe written before ADR-144)",
           apply_settings(parsed, {"grain.amount": 20}, grain_seed=7, grain_version=4)[0]["grain"],
           {"amount": 20, "size": 25, "roughness": 50, "seed": 7, "version": 4})
    # crs-map/7: on an orientation-8 photo Lightroom's sensor-frame Vertical +50 / Aspect -50 are our Horizontal +50 / Aspect +50
    # (E-LRP batch 2, K2); a photo's displayed Aspect the preset does not set is kept; a crop is reported unreplayed.
    edited = dict(parsed, perspective={"vertical": 0, "horizontal": 0, "rotateTenths": 0, "aspect": 10, "scale": 100, "xTenths": 0, "yTenths": 0})
    framed, unreplayed = apply_settings(edited, {"perspective.vertical": 50, "crop.constrain": "off"}, frame={"w": 4640, "h": 6960, "orientation": 8})
    expect("frame 8", (framed["perspective"]["horizontal"], framed["perspective"]["vertical"], framed["perspective"]["aspect"], unreplayed),
           (50, 0, 10, []))
    framed, unreplayed = apply_settings(parsed, {"perspective.aspect": -50, "perspective.x": 100}, frame={"w": 4640, "h": 6960, "orientation": 6})
    expect("frame 6", (framed["perspective"]["aspect"], framed["perspective"]["xTenths"], framed["perspective"]["yTenths"]), (50, 0, -100))
    expect("frame 1", apply_settings(parsed, {"perspective.vertical": 50}, frame={"w": 6960, "h": 4640, "orientation": 1})[0]["perspective"]["vertical"], 50)
    # Lease 12 S22a RU-7 (EF finding 5 and 11): the Transform's version follows the operation (parse_recipe's perspectiveVersion).
    turned = dict(parsed, perspective={"vertical": 20, "horizontal": 0, "rotateTenths": 0, "aspect": 0, "scale": 100, "xTenths": 0, "yTenths": 0},
                  perspectiveVersion=2)
    reset = apply_settings(turned, {"perspective.vertical": 0})[0]
    expect("Transform 0 onto version 2", (reset["perspective"], reset["perspectiveVersion"]), (None, None))
    created = apply_settings(dict(parsed, perspectiveVersion=None), {"perspective.vertical": 12})[0]
    expect("new Transform", (created["perspective"]["vertical"], created["perspectiveVersion"]), (12, 2))
    older = apply_settings(dict(turned, perspective=dict(turned["perspective"], aspect=10), perspectiveVersion=1), {"perspective.horizontal": 5})[0]
    expect("preset onto version 1", (older["perspective"], older["perspectiveVersion"]),
           ({"vertical": 0, "horizontal": 5, "rotateTenths": 0, "aspect": 0, "scale": 100, "xTenths": 0, "yTenths": 0}, 2))
    kept = apply_settings(dict(turned, perspectiveVersion=1), {"basicTone.contrast": 10})[0]
    expect("no Transform setting keeps version 1", (kept["perspective"]["vertical"], kept["perspectiveVersion"]), (20, 1))
    expect("delta decode", delta_settings({"exposure": {"hundredths": 37}, "colorMixer": {"hue.red": 5}, "grain": {"seed": 9}}),
           ({"exposure.ev": 37, "colorMixer.hue.red": 5}, 9))
    expect("native forms", native_document_settings({"exposure.ev": "+0.37", "basicTone.contrast": "+10", "whiteBalance.setting": ["asShot"],
                                                     "toneCurve.parametric.splits": ["+20", "+50", "+80"]}),
           {"exposure.ev": 37, "basicTone.contrast": 10, "whiteBalance.setting": {"mode": "asShot"},
            "toneCurve.parametric.splits": [20, 50, 80]})
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--classify", nargs="*")
    parser.add_argument("--capabilities", default=",".join("%s:%s" % item for item in sorted(BETA1.items())))
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        problems = self_test()
        print(json.dumps({"result": "PASS" if not problems else "FAIL", "problems": problems}, indent=2))
        return 0 if not problems else 1
    capabilities = dict(item.split(":", 1) for item in args.capabilities.split(",") if item)
    table = Table()
    out = {}
    for path in args.classify or []:
        with open(path, "rb") as handle:
            result = classify(read_preset(handle.read()), capabilities, table)
        # Counts only: no value or field name of the file is printed.
        out[os.path.basename(path)] = {"outcome": result["outcome"], "applicable": result["applicable"], "corrections": result["corrections"],
                                       "counts": result["counts"], "unverifiedMapping": len(result["unverified"])}
    print(json.dumps(out, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
