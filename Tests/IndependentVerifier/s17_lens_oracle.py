#!/usr/bin/env python3
"""Independent lens oracle for S17a (standard library only).

Reads the pinned Lensfun database with ElementTree (not the app's reader) and recomputes, from the
documented rules, what the app's Lens Corrections panel must show for a photo:

  * camera identity (EXIF make and model equal to exactly one database camera, case-insensitive,
    whitespace-collapsed) with its mount and crop factor;
  * canonical lens words (three character classes; a lone punctuation character or a lone "f" is
    ignored; a trailing ".0" is dropped; case ignored) compared as ORDERED lists for equality, the
    only allowed difference being a leading maker name;
  * the mount gate (native / adapted through <compat> / other mount) and the crop gate
    (image crop / calibration crop >= 0.96);
  * interpolation (cubic Hermite with the 1/f law across focal length; inverse-distance weighting
    with power 3.5 for vignetting) and the coordinate normalization, for the numeric vectors.

  s17_lens_oracle.py selftest --db <dir>     Lensfun's six published regression vectors, the brief's
                                              C-1 normalization vectors and the kit identities
  s17_lens_oracle.py match --db <dir> --make M --model M --lens L [--focal F --aperture A]
                                              prints the expected outcome as JSON

No Lensfun code is used; the regression numbers are Lensfun's published test vectors
(tests/test_modifier_regression.cpp at commit bbd4332a), used as data.
Exit status: 0 PASS, 1 FAIL, 2 usage error.
"""

import argparse
import glob
import json
import math
import os
import sys
import xml.etree.ElementTree as ET

DIAGONAL = math.hypot(36.0, 24.0)
WHITESPACE = b" \t\n\v\f\r"


# ---- canonical words ---------------------------------------------------------------------------

def _is_space(c):
    return c == 32 or 9 <= c <= 13


def _is_digit(c):
    return 48 <= c <= 57


def _is_punct(c):
    return 33 <= c <= 47 or 58 <= c <= 64 or 91 <= c <= 96 or 123 <= c <= 126


def words(name):
    data = name.encode("utf-8")
    if len(data) > 256:
        return []
    out = []
    i = 0
    while i < len(data):
        while i < len(data) and _is_space(data[i]):
            i += 1
        if i >= len(data):
            break
        start = i
        i += 1
        if _is_digit(data[start]):
            while i < len(data) and (_is_digit(data[i]) or data[i] == 46):
                i += 1
            end = i
            if end - start >= 2 and data[end - 2:end] == b".0":
                end -= 2
        elif _is_punct(data[start]):
            while i < len(data) and _is_punct(data[i]):
                i += 1
            end = i
        else:
            while i < len(data) and not _is_space(data[i]) and not _is_digit(data[i]) and not _is_punct(data[i]):
                i += 1
            end = i
        if i - start == 1:
            c = data[start]
            if (_is_punct(c) and c not in (42, 43)) or c in (70, 102):
                continue
        out.append(data[start:end].decode("utf-8", "replace").lower())
    return out


def same_model(exif_name, profile_name, makers):
    e, p = words(exif_name), words(profile_name)
    if not e or not p:
        return False
    if e == p:
        return True
    for maker in makers:
        m = words(maker)
        if not m:
            continue
        p_rest = p[len(m):] if p[:len(m)] == m else p
        e_rest = e[len(m):] if e[:len(m)] == m else e
        if p_rest and p_rest == e_rest:
            return True
    return False


def camera_text(text):
    return " ".join(text.split()).lower()


# ---- database (independent ElementTree reader) ---------------------------------------------------

def _run_end(s, i):
    while i < len(s) and (_is_digit(s[i]) or s[i] == 46):
        i += 1
    return i


def _is_converter(s):
    for word in (b"adapter", b"reducer", b"booster", b"extender", b"converter", b"magnifier"):
        if word in s:
            return True
    for i in range(len(s) - 1):
        if _is_digit(s[i]):
            if s[i + 1] == 0x78:
                return True
            if s[i + 1] == 46:
                k = i + 2
                while k < len(s) and s[k] in b"0.9":
                    k += 1
                    if k < len(s) and s[k] == 0x78:
                        return True
    return False


def _aperture_after_mm(s, i):
    if s[i:i + 2] != b"mm":
        return None
    j = i + 2
    while j < len(s) and s[j] in WHITESPACE:
        j += 1
    if j == i + 2:
        return None
    for prefix in (b"f/", b"f", b"1/", b"1:", b""):
        if s[j:j + len(prefix)] == prefix:
            begin = j + len(prefix)
            end = _run_end(s, begin)
            if end > begin:
                return s[begin:end]
    return None


def _second_run(s, i):
    if i < len(s) and s[i] == 45:
        i += 1
    end = _run_end(s, i)
    return s[i:end] if end > i else None


def guess_from_name(name):
    """(min focal, max focal, min aperture) texts from the documented name forms, or None."""
    s = name.encode("utf-8")
    if len(s) > 160 or b"\n" in s or b"\r" in s or _is_converter(s):
        return None
    for p in range(len(s)):  # "[min focal]-[max focal]mm f/[min aperture]"
        if p > 0 and s[p - 1] == 58:
            break
        if not _is_digit(s[p]):
            continue
        first_end = _run_end(s, p)
        i = first_end
        hyphen = i < len(s) and s[i] == 45
        if hyphen:
            i += 1
        second = None
        if i < len(s) and _is_digit(s[i]):
            second_end = _run_end(s, i)
            second = s[i:second_end]
            i = second_end
        aperture = _aperture_after_mm(s, i)
        if aperture is None and hyphen and second is None:
            aperture = _aperture_after_mm(s, first_end)
        if aperture is not None:
            return s[p:first_end], second, aperture
    start = 0
    while True:  # "1:[min aperture] [min focal]-[max focal]"
        p = s.find(b"1:", start)
        if p < 0:
            break
        start = p + 1
        i = p + 2
        end = _run_end(s, i)
        if end == i:
            continue
        aperture = s[i:end]
        i = end
        if i < len(s) and s[i] == 45:
            i += 1
        i = _run_end(s, i)
        j = i
        while j < len(s) and s[j] in WHITESPACE:
            j += 1
        if j == i:
            continue
        end = _run_end(s, j)
        if end == j:
            continue
        return s[j:end], _second_run(s, end), aperture
    for p in range(len(s)):  # "[min aperture]/[min focal]-[max focal]"
        if not (_is_digit(s[p]) or s[p] == 46):
            continue
        aperture_end = _run_end(s, p)
        i = aperture_end
        if i < len(s) and s[i] == 45:
            i += 1
        i = _run_end(s, i)
        while i < len(s) and s[i] in WHITESPACE:
            i += 1
        if i >= len(s) or s[i] != 47:
            continue
        i += 1
        while i < len(s) and s[i] in WHITESPACE:
            i += 1
        end = _run_end(s, i)
        if end == i:
            continue
        return s[i:end], _second_run(s, end), s[p:aperture_end]
    return None


def _number(text):
    try:
        value = float(text)
    except (TypeError, ValueError):
        return None
    return value if math.isfinite(value) else None


TCA_SLOTS = {"kr": 0, "vr": 0, "kb": 1, "vb": 1, "cr": 2, "cb": 3, "br": 4, "bb": 5}


def load_database(folder):
    db = {"mounts": {}, "mountElements": 0, "cameras": [], "lenses": []}
    for path in sorted(glob.glob(os.path.join(folder, "*.xml"))):
        root = ET.parse(path).getroot()
        for mount in root.findall("mount"):
            db["mountElements"] += 1
            names = [n.text.strip() for n in mount.findall("name")]
            compat = [c.text.strip() for c in mount.findall("compat")]
            for name in names:
                db["mounts"].setdefault(name, []).extend(compat)
        for camera in root.findall("camera"):
            db["cameras"].append({
                "makers": [m.text.strip() for m in camera.findall("maker")],
                "models": [m.text.strip() for m in camera.findall("model")],
                "mount": camera.find("mount").text.strip(),
                "crop": float(camera.find("cropfactor").text),
            })
        for lens in root.findall("lens"):
            entry = {
                "file": os.path.basename(path),
                "makers": [m.text.strip() for m in lens.findall("maker")],
                "models": [m.text.strip() for m in lens.findall("model")],
                "mounts": [m.text.strip() for m in lens.findall("mount")],
                "crop": float(lens.find("cropfactor").text) if lens.find("cropfactor") is not None else 1.0,
                "aspect": 1.5, "center": (0.0, 0.0), "min_focal": 0.0, "max_focal": 0.0, "min_aperture": 0.0,
                "max_aperture": 0.0, "distortion": [], "tca": [], "vignetting": [],
            }
            aspect = lens.find("aspect-ratio")
            if aspect is not None:
                text = aspect.text.strip()
                entry["aspect"] = float(text.split(":")[0]) / float(text.split(":")[1]) if ":" in text else float(text)
            center = lens.find("center")
            if center is not None:
                entry["center"] = (float(center.get("x", 0)), float(center.get("y", 0)))
            for tag, low, high in (("focal", "min_focal", "max_focal"), ("aperture", "min_aperture", "max_aperture")):
                element = lens.find(tag)
                if element is not None:
                    if element.get("value") is not None:
                        entry[low] = entry[high] = float(element.get("value"))
                    if element.get("min") is not None:
                        entry[low] = float(element.get("min"))
                    if element.get("max") is not None:
                        entry[high] = float(element.get("max"))
            for calibration in lens.findall("calibration"):
                for d in calibration.findall("distortion"):
                    model = d.get("model", "none")
                    terms = [0.0] * 5
                    for key, slot in (("a", 0), ("k1", 0), ("b", 1), ("k2", 1), ("c", 2), ("k3", 2)):
                        if d.get(key) is not None:
                            terms[slot] = float(d.get(key))
                    focal = float(d.get("focal", 0))
                    real = float(d.get("real-focal", 0))
                    if real <= 0:
                        real = focal * (1 - terms[0] - terms[1] - terms[2]) if model == "ptlens" else \
                            focal * (1 - terms[0]) if model == "poly3" else focal
                    entry["distortion"].append({"model": model, "focal": focal, "real": real, "terms": terms})
                for t in calibration.findall("tca"):
                    terms = [1.0, 1.0] + [0.0] * 10
                    for key, slot in TCA_SLOTS.items():
                        if t.get(key) is not None:
                            terms[slot] = float(t.get(key))
                    entry["tca"].append({"model": t.get("model", "none"), "focal": float(t.get("focal", 0)), "terms": terms})
                for v in calibration.findall("vignetting"):
                    entry["vignetting"].append({
                        "model": v.get("model", "none"), "focal": float(v.get("focal", 0)), "aperture": float(v.get("aperture", 0)),
                        "distance": float(v.get("distance", 0)), "terms": [float(v.get(k, 0)) for k in ("k1", "k2", "k3")],
                    })
            complete_ranges(entry)
            db["lenses"].append(entry)
    return db


def complete_ranges(lens):
    big = float("inf")
    min_f, max_f, min_a, max_a = big, -big, big, -big
    if lens["min_aperture"] == 0 or lens["min_focal"] == 0:
        guess = guess_from_name(lens["models"][0]) if lens["models"] else None
        if guess:
            values = [_number(part.decode()) if part is not None else None for part in guess]
            if values[0] is not None:
                min_f = values[0]
            if values[1] is not None:
                max_f = values[1]
            if values[2] is not None:
                min_a = values[2]
        for sample in lens["distortion"] + lens["tca"]:
            min_f, max_f = min(min_f, sample["focal"]), max(max_f, sample["focal"])
        for sample in lens["vignetting"]:
            min_f, max_f = min(min_f, sample["focal"]), max(max_f, sample["focal"])
            min_a, max_a = min(min_a, sample["aperture"]), max(max_a, sample["aperture"])
    if min_f != big and lens["min_focal"] == 0:
        lens["min_focal"] = min_f
    if max_f != -big and lens["max_focal"] == 0:
        lens["max_focal"] = max_f
    if min_a != big and lens["min_aperture"] == 0:
        lens["min_aperture"] = min_a
    if max_a != -big and lens["max_aperture"] == 0:
        lens["max_aperture"] = max_a
    if lens["max_focal"] == 0:
        lens["max_focal"] = lens["min_focal"]


# ---- matching ------------------------------------------------------------------------------------

def match(db, make, model, lens_model, same_optics=()):
    """The expected outcome. `same_optics` holds (maker, model, camera mount) manifest aliases."""
    if not (make or "").strip() or not (model or "").strip():
        return {"outcome": "unidentified:noCameraData"}
    cameras = [c for c in db["cameras"]
               if any(camera_text(m) == camera_text(make) for m in c["makers"])
               and any(camera_text(m) == camera_text(model) for m in c["models"])]
    if not cameras:
        return {"outcome": "unidentified:cameraNotInDatabase"}
    if len(cameras) > 1:
        return {"outcome": "unidentified:cameraAmbiguous"}
    camera = cameras[0]
    result = {"cameraMount": camera["mount"], "cameraCrop": camera["crop"]}
    if not (lens_model or "").strip():
        return dict(result, outcome="unidentified:noLensModel")
    compat = set(db["mounts"].get(camera["mount"], []))
    native, others = [], []
    for lens in db["lenses"]:
        alias = next((m for m in lens["models"] if same_model(lens_model.strip(), m, lens["makers"])), None)
        if alias is None:
            continue
        relation = "native" if camera["mount"] in lens["mounts"] else \
            "adaptedViaCompat" if any(m in compat for m in lens["mounts"]) else "otherMount"
        crop_usable = camera["crop"] / lens["crop"] >= 0.96
        candidate = {
            "maker": lens["makers"][0] if lens["makers"] else "", "model": lens["models"][0], "file": lens["file"],
            "mounts": lens["mounts"], "mountRelation": relation, "calibrationCrop": lens["crop"], "cropUsable": crop_usable,
            "components": {"distortion": any(d["model"] != "none" for d in lens["distortion"]),
                           "chromaticAberration": any(t["model"] != "none" for t in lens["tca"]),
                           "vignetting": any(v["model"] != "none" for v in lens["vignetting"])},
            "lens": lens,
        }
        if relation != "native":
            key = (candidate["maker"], candidate["model"], camera["mount"])
            candidate["aliasKind"] = "otherMount-sameOptics" if key in same_optics else "otherMount-unverifiedOptics"
        (native if relation == "native" and crop_usable else others).append(candidate)
    if len(native) == 1:
        return dict(result, outcome="exact", candidates=native)
    if len(native) > 1:
        return dict(result, outcome="ambiguous", candidates=native)
    if others:
        return dict(result, outcome="candidatesNeedConfirmation", candidates=others)
    return dict(result, outcome="noEntry")


# ---- interpolation and evaluation ------------------------------------------------------------------

def hermite(y1, y2, y3, y4, t):
    tangent2 = (y3 - y1) * 0.5 if y1 is not None else y3 - y2
    tangent3 = (y4 - y2) * 0.5 if y4 is not None else y3 - y2
    t2, t3 = t * t, t * t * t
    return (2 * t3 - 3 * t2 + 1) * y2 + (t3 - 2 * t2 + t) * tangent2 + (-2 * t3 + 3 * t2) * y3 + (t3 - t2) * tangent3


def _bracket(samples, focal):
    exact = [s for s in samples if s["focal"] == focal]
    if exact:
        return "exact", exact[0]
    above = sorted((s for s in samples if s["focal"] > focal), key=lambda s: s["focal"])
    below = sorted((s for s in samples if s["focal"] < focal), key=lambda s: -s["focal"])
    if not above:
        return "clamped", below[0]
    if not below:
        return "clamped", above[0]
    return "between", (above[1] if len(above) > 1 else None, above[0], below[0], below[1] if len(below) > 1 else None)


def _usable(samples):
    usable = [s for s in samples if s["model"] != "none"]
    return [s for s in usable if s["model"] == usable[0]["model"]] if usable else []


def interpolate_distortion(lens, focal):
    samples = _usable(lens["distortion"])
    if not samples:
        return None
    kind, value = _bracket(samples, focal)
    if kind != "between":
        return dict(value, outside=(kind == "clamped"))
    outer_above, above, below, outer_below = value
    t = (focal - above["focal"]) / (below["focal"] - above["focal"])
    def at(sample, key):
        return None if sample is None else key(sample)
    real = hermite(at(outer_above, lambda s: s["real"]), above["real"], below["real"], at(outer_below, lambda s: s["real"]), t)
    terms = [hermite(at(outer_above, lambda s: s["terms"][i] * s["focal"]), above["terms"][i] * above["focal"],
                     below["terms"][i] * below["focal"], at(outer_below, lambda s: s["terms"][i] * s["focal"]), t) / focal
             for i in range(5)]
    return {"model": samples[0]["model"], "focal": focal, "real": real, "terms": terms, "outside": False}


def interpolate_tca(lens, focal):
    samples = _usable(lens["tca"])
    if not samples:
        return None
    kind, value = _bracket(samples, focal)
    if kind != "between":
        return dict(value, outside=(kind == "clamped"))
    outer_above, above, below, outer_below = value
    t = (focal - above["focal"]) / (below["focal"] - above["focal"])
    terms = []
    for i in range(12):
        scaled = i >= 2
        def v(sample, i=i, scaled=scaled):
            return None if sample is None else (sample["terms"][i] * sample["focal"] if scaled else sample["terms"][i])
        result = hermite(v(outer_above), v(above), v(below), v(outer_below), t)
        terms.append(result / focal if scaled else result)
    return {"model": samples[0]["model"], "focal": focal, "terms": terms, "outside": False}


def interpolate_vignetting(lens, focal, aperture, distance):
    samples = [s for s in _usable(lens["vignetting"]) if s["aperture"] > 0 and s["distance"] > 0]
    if not samples or aperture <= 0 or distance <= 0:
        return None
    span = lens["max_focal"] - lens["min_focal"]
    total, nearest, weighted = 0.0, float("inf"), [0.0, 0.0, 0.0]
    for s in samples:
        f1, f2 = focal - lens["min_focal"], s["focal"] - lens["min_focal"]
        if span != 0:
            f1, f2 = f1 / span, f2 / span
        d = math.sqrt((f2 - f1) ** 2 + (4 / s["aperture"] - 4 / aperture) ** 2 + (0.1 / s["distance"] - 0.1 / distance) ** 2)
        if d < 0.0001:
            return {"model": s["model"], "terms": list(s["terms"]), "outside": False}
        nearest = min(nearest, d)
        w = 1 / d ** 3.5
        weighted = [weighted[i] + w * s["terms"][i] for i in range(3)]
        total += w
    if nearest > 1 or total <= 0:
        return None
    def outside(values, value):
        return value < min(values) or value > max(values)
    return {"model": samples[0]["model"], "terms": [w / total for w in weighted],
            "outside": outside([s["focal"] for s in samples], focal) or outside([s["aperture"] for s in samples], aperture)
            or outside([s["distance"] for s in samples], distance)}


class Evaluator:
    def __init__(self, lens, real_focal, image_crop, width, height):
        self.lens, self.real = lens, real_focal
        w, h = max(width, 2) - 1, max(height, 2) - 1
        self.norm = DIAGONAL / image_crop / math.hypot(w + 1, h + 1) / real_focal
        size = min(w, h)
        self.cx = (w / 2 + size / 2 * lens["center"][0]) * self.norm
        self.cy = (h / 2 + size / 2 * lens["center"][1]) * self.norm
        self.distortion = self.tca = self.vignetting = None

    def short_scale(self):
        return self.real / (DIAGONAL / self.lens["crop"] / math.sqrt(self.lens["aspect"] ** 2 + 1) / 2)

    def set_distortion(self, sample):
        s, t = self.short_scale(), list(sample["terms"])
        if sample["model"] == "poly3":
            d = 1 - t[0]
            t[0] *= s * s / d ** 3
        elif sample["model"] == "poly5":
            t[0] *= s ** 2
            t[1] *= s ** 4
        elif sample["model"] == "ptlens":
            d = 1 - t[0] - t[1] - t[2]
            t[0] *= s ** 3 / d ** 4
            t[1] *= s ** 2 / d ** 3
            t[2] *= s / d ** 2
        self.distortion = (sample["model"], t)

    def set_tca(self, sample):
        t = list(sample["terms"])
        if sample["model"] == "poly3":
            s = self.short_scale()
            t[2] *= s
            t[3] *= s
            t[4] *= s * s
            t[5] *= s * s
        self.tca = (sample["model"], t)

    def set_vignetting(self, sample):
        s = self.real / (DIAGONAL / self.lens["crop"] / 2)
        self.vignetting = [sample["terms"][0] * s ** 2, sample["terms"][1] * s ** 4, sample["terms"][2] * s ** 6]

    def source(self, x, y):
        px, py = x * self.norm - self.cx, y * self.norm - self.cy
        if self.distortion:
            model, t = self.distortion
            r2 = px * px + py * py
            r = math.sqrt(r2)
            f = 1 + t[0] * r2 if model == "poly3" else 1 + t[0] * r2 + t[1] * r2 * r2 if model == "poly5" else \
                t[0] * r2 * r + t[1] * r2 + t[2] * r + 1
            px, py = px * f, py * f
        red, blue = (px, py), (px, py)
        if self.tca:
            model, t = self.tca
            if model == "linear":
                red, blue = (px * t[0], py * t[0]), (px * t[1], py * t[1])
            elif model == "poly3":
                r2 = px * px + py * py
                r = math.sqrt(r2)
                fr, fb = t[4] * r2 + t[2] * r + t[0], t[5] * r2 + t[3] * r + t[1]
                red, blue = (px * fr, py * fr), (px * fb, py * fb)
        def pixel(p):
            return (p[0] + self.cx) / self.norm, (p[1] + self.cy) / self.norm
        return pixel(red), pixel((px, py)), pixel(blue)

    def gain(self, x, y):
        if not self.vignetting:
            return 1.0
        px, py = x * self.norm - self.cx, y * self.norm - self.cy
        r2 = px * px + py * py
        k = self.vignetting
        return 1 / (1 + k[0] * r2 + k[1] * r2 * r2 + k[2] * r2 ** 3)


# ---- self-test -------------------------------------------------------------------------------------

POINTS = [(0, 0), (751, 497), (810, 937), (1270, 100)]
# Lensfun's published regression vectors (numbers only).
DISTORTION_VECTORS = [
    ("poly3", "smc Pentax-DA 50-200mm f/4-5.6 DA ED", 80.89, 1.534,
     [-14.016061, 751.0, 810.27203, 1275.1655], [-9.3409109, 497.0, 938.96729, 96.035286]),
    ("poly5", "Canon PowerShot G12 & compatibles (Standard)", 10.89, 4.6,
     [28.805828, 751.0, 809.50531, 1260.1396], [19.197506, 497.0, 933.42279, 107.56808]),
    ("ptlens", "Pentax-F 28-80mm f/3.5-4.5", 30.89, 1.534,
     [29.019449, 750.99969, 808.74231, 1255.1388], [19.339846, 497.00046, 927.90521, 111.40639]),
]
OLYMPUS = "Olympus Zuiko Digital ED 14-42mm f/3.5-5.6"
VIGNETTING_VECTOR = [22406, 22406, 24156, 28803]
TCA_VECTORS = [
    (17.89, [[-0.08681729, -0.05789410, 0.00002450, -0.00001032, -0.02400517, -0.01601936],
             [751.00061035, 496.99899292, 751.0, 497.0, 751.0, 497.0],
             [810.01995850, 937.14440918, 810.0, 937.0, 810.00042725, 937.00305176],
             [1270.12915039, 99.90086365, 1270.0, 100.00000763, 1270.00854492, 99.99343872]]),
    (26.89, [[-0.05537901, -0.03692452, 0.00002450, -0.00001032, 0.01445518, 0.00962087],
             [751.00061035, 496.99902344, 751.0, 497.0, 750.99981689, 497.00030518],
             [810.01898193, 937.13732910, 810.0, 937.0, 809.99389648, 936.95599365],
             [1270.11572266, 99.91123199, 1270.0, 100.00000763, 1269.96374512, 100.02780914]]),
]
# The kit's EXIF identities (document 11; the lens names are already recorded there) and the
# outcome the S17 brief lists for each.
KIT = [
    ("Canon", "Canon EOS R7", "RF100-400mm F5.6-8 IS USM", "exact"),
    ("Canon", "Canon EOS R7", "17-40mm F1.8 DC | Art 025", "exact"),
    ("Canon", "Canon EOS R7", "12mm F1.4 DC | Contemporary 025", "noEntry"),
    ("Canon", "Canon EOS R10", "56mm F1.4 DC DN | Contemporary 018", "candidatesNeedConfirmation"),
    ("Canon", "Canon EOS R7", "YN33mm F/1.4R DA DSM", "noEntry"),
    ("Canon", "Canon EOS R7", "", "unidentified:noLensModel"),
]


def find_lens(db, model):
    hits = [lens for lens in db["lenses"] if model in lens["models"]]
    return hits[0] if len(hits) == 1 else None


def selftest(db):
    results = []

    def record(identifier, passed, detail):
        results.append({"id": identifier, "result": "PASS" if passed else "FAIL", "detail": detail})

    record("inventory", (len(db["lenses"]), len(db["cameras"]), db["mountElements"]) == (1569, 1057, 52),
           {"lenses": len(db["lenses"]), "cameras": len(db["cameras"]), "mounts": db["mountElements"], "mountNames": len(db["mounts"])})
    for name, model, focal, crop, ex, ey in DISTORTION_VECTORS:
        lens = find_lens(db, model)
        sample = interpolate_distortion(lens, focal) if lens else None
        if not sample:
            record(f"L-1 distortion {name}", False, "lens or calibration missing")
            continue
        evaluator = Evaluator(lens, sample["real"], crop, 1500, 1000)
        evaluator.set_distortion(sample)
        worst = max(max(abs(evaluator.source(*p)[1][0] - ex[i]), abs(evaluator.source(*p)[1][1] - ey[i])) for i, p in enumerate(POINTS))
        record(f"L-1 distortion {name}", worst <= 1e-3, {"worstPx": worst})
    lens = find_lens(db, OLYMPUS)
    sample = interpolate_vignetting(lens, 17.89, 5.0, 1000) if lens else None
    if sample:
        distortion = interpolate_distortion(lens, 17.89)
        evaluator = Evaluator(lens, distortion["real"] if distortion else 17.89, 2.0, 1500, 1000)
        evaluator.set_vignetting(sample)
        pixel, got = 16000, []
        for p in POINTS:
            c10 = min(int(evaluator.gain(*p) * 1024.0), 31 << 10)
            pixel = min(max((pixel * c10 + 512) >> 10, 0), 65535)
            got.append(pixel)
        record("L-1 vignetting pa", got == VIGNETTING_VECTOR, {"got": got, "expected": VIGNETTING_VECTOR})
    else:
        record("L-1 vignetting pa", False, "missing")
    for focal, expected in TCA_VECTORS:
        sample = interpolate_tca(lens, focal) if lens else None
        if not sample:
            record(f"L-1 tca poly3 @{focal}", False, "missing")
            continue
        distortion = interpolate_distortion(lens, focal)
        evaluator = Evaluator(lens, distortion["real"] if distortion else focal, 2.0, 1500, 1000)
        evaluator.set_tca(sample)
        worst = 0.0
        for i, p in enumerate(POINTS):
            red, green, blue = evaluator.source(*p)
            flat = [red[0], red[1], green[0], green[1], blue[0], blue[1]]
            worst = max(worst, max(abs(flat[j] - expected[i][j]) for j in range(6)))
        record(f"L-1 tca poly3 @{focal}", worst <= 1e-3, {"worstPx": worst})

    # C-1 (S17 brief section 12): normalization vectors on an R7 6960 x 4640 frame, crop 1.613.
    sigma = find_lens(db, "Sigma 17-40mm F1.8 DC | Art 025")
    if sigma:
        sample = interpolate_distortion(sigma, 40)
        evaluator = Evaluator(sigma, sample["real"], 1.613, 6960, 4640)
        evaluator.set_distortion(sample)
        green = evaluator.source(0, 0)[1]
        record("C-1 17-40 at 40 mm corner", abs(green[0] + 200.366) <= 1e-3 and abs(green[1] + 133.568) <= 1e-3, {"source": green})
    else:
        record("C-1 17-40 at 40 mm corner", False, "lens missing")
    rf = find_lens(db, "Canon RF 100-400mm F5.6-8 IS USM")
    if rf:
        distortion, tca = interpolate_distortion(rf, 100), interpolate_tca(rf, 100)
        vignetting = interpolate_vignetting(rf, 100, 5.6, 1000)
        evaluator = Evaluator(rf, distortion["real"], 1.613, 6960, 4640)
        evaluator.set_distortion(distortion)
        evaluator.set_tca(tca)
        evaluator.set_vignetting(vignetting)
        red, green, blue = evaluator.source(0, 0)
        gain_ev = math.log2(evaluator.gain(0, 0))
        checks = {
            "shift": (green[0], green[1], -31.187, -20.790), "redMinusGreen": (red[0] - green[0], red[1] - green[1], -0.573, -0.382),
            "blueMinusGreen": (blue[0] - green[0], blue[1] - green[1], 0.308, 0.205),
        }
        passed = all(abs(v[0] - v[2]) <= 1e-3 and abs(v[1] - v[3]) <= 1e-3 for v in checks.values()) and abs(gain_ev - 0.330) <= 5e-4
        record("C-1 RF100-400 at 100 mm corner", passed, {"checks": checks, "gainEV": gain_ev})
    else:
        record("C-1 RF100-400 at 100 mm corner", False, "lens missing")

    for make, model, lens_model, expected in KIT:
        outcome = match(db, make, model, lens_model, same_optics={("Sigma", "Sigma 56mm F1.4 DC DN | Contemporary 018", "Canon RF")})
        detail = {"outcome": outcome["outcome"], "candidates": [
            {k: c[k] for k in ("model", "mountRelation", "calibrationCrop", "cropUsable", "components") if k in c}
            | ({"aliasKind": c["aliasKind"]} if "aliasKind" in c else {}) for c in outcome.get("candidates", [])]}
        record(f"M-1 kit {lens_model or '(no lens data)'}", outcome["outcome"] == expected, detail)
    record("M-2 YN33 R never equals S", not same_model("YN33mm F/1.4R DA DSM", "Yongnuo YN 33mm F/1.4S DA DSM WL Pro", ["Yongnuo"]), "")
    record("M-2 order matters", not same_model("F1.8 17-40mm DC | Art 025", "Sigma 17-40mm F1.8 DC | Art 025", ["Sigma"]), "")
    record("M-2 no subset", not same_model("17-40mm F1.8 DC", "Sigma 17-40mm F1.8 DC | Art 025", ["Sigma"]), "")
    record("M-2 words", words("smc PENTAX-DA 12-24mm F4 ED AL [IF]") == ["smc", "pentax", "da", "12", "24", "mm", "4", "ed", "al", "if"]
           and words("50mm f/2.0 +") == ["50", "mm", "2", "+"], "")
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["selftest", "match"])
    parser.add_argument("--db", required=True, help="folder with the pinned Lensfun data/db XML files")
    parser.add_argument("--make", default="")
    parser.add_argument("--model", default="")
    parser.add_argument("--lens", default="")
    parser.add_argument("--output")
    args = parser.parse_args()
    if not os.path.isdir(args.db):
        print(f"database folder not found: {args.db}", file=sys.stderr)
        return 2
    db = load_database(args.db)
    if args.command == "match":
        outcome = match(db, args.make, args.model, args.lens)
        for candidate in outcome.get("candidates", []):
            candidate.pop("lens", None)
        print(json.dumps(outcome, indent=2, sort_keys=True))
        return 0
    results = selftest(db)
    failed = [r for r in results if r["result"] != "PASS"]
    report = {"schemaVersion": 1, "tool": "Tests/IndependentVerifier/s17_lens_oracle.py", "assertions": results,
              "result": "FAIL" if failed else "PASS"}
    text = json.dumps(report, indent=2, sort_keys=True, default=str)
    if args.output:
        with open(args.output, "w", encoding="utf-8") as handle:
            handle.write(text + "\n")
    print(text)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
