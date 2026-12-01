#!/usr/bin/env python3
"""Writes the S17b lens fixtures (project-made, MIT): lens-fixtures.json (from the independent
oracle Tests/IndependentVerifier/s17_oracle.py), the synthetic LCP files in lcp/ and
lcp-expected.json (the oracle's lcp-resolve results for those files).

  python3 Tests/Fixtures/lens/make_lens_fixtures.py          write the files next to this script
  python3 Tests/Fixtures/lens/make_lens_fixtures.py --check  compare with the committed files (exit 0/1)

Every LCP written here is a project-made synthetic test profile with invented numbers, not an Adobe
profile and not calibration data. Standard library only; deterministic output.
"""

import json
import math
import os
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
VERIFIER = os.path.normpath(os.path.join(HERE, "..", "..", "IndependentVerifier"))
if VERIFIER not in sys.path:
    sys.path.insert(0, VERIFIER)

import s17_oracle  # noqa: E402

HEADER = ("Synthetic, project-made test profile, not an Adobe profile. S17b fixture (MIT); every number is invented "
          "and is not calibration data.")


def fmt(value):
    text = f"{value:.6f}".rstrip("0").rstrip(".")
    return "0" if text in ("-0", "") else text


def apex(f_number):
    return round(2 * math.log2(f_number), 6)


# --- synthetic data -----------------------------------------------------------------------------

def other_mount_75mm():
    """Viltrox-style 75 mm prime on Fujifilm X (crop 1.5): 7 apertures x 2 focus distances."""
    meta = {"Make": "Fujifilm", "Model": "X-T3", "Lens": "Viltrox 75mm F1.2 XF",
            "LensPrettyName": "Viltrox 75mm F1.2 XF (synthetic)", "CameraPrettyName": "Fujifilm X-T3",
            "ImageWidth": 6240, "ImageLength": 4160, "SensorFormatFactor": 1.5, "CameraRawProfile": "True"}
    subs = []
    for distance in (12.0, 1.5):
        near = distance < 2
        for n in (1.2, 1.4, 2, 2.8, 4, 5.6, 8):
            av = apex(n)
            focal = 3.235 if near else 3.19
            geometry = {"FocalLengthX": focal, "FocalLengthY": focal, "ImageXCenter": 0.5013, "ImageYCenter": 0.4991,
                        "radial": [0.018 + 0.0005 * (av - 6) + (0.003 if near else 0.0), -0.041, 0.019], "tangential": [0.00012, -0.00008]}
            red = {"ScaleFactor": 1.0003 if near else 1.00025, "FocalLengthX": focal, "FocalLengthY": focal, "ImageXCenter": 0.5013,
                   "ImageYCenter": 0.4991, "radial": [0.0012 + 0.00002 * av, -0.0009, 0.0003], "tangential": [0.00002, -0.00001]}
            blue = {"ScaleFactor": 0.9997 if near else 0.99975, "FocalLengthX": focal, "FocalLengthY": focal, "ImageXCenter": 0.5013,
                    "ImageYCenter": 0.4991, "radial": [-0.001 - 0.00002 * av, 0.0007, -0.0002], "tangential": [-0.00001, 0.00002]}
            boost = 1.08 if near else 1.0
            vignette = {"FocalLengthX": focal, "FocalLengthY": focal, "ImageXCenter": 0.5008, "ImageYCenter": 0.4995,
                        "params": [(-1.35 + 0.19 * av) * boost, (0.55 - 0.08 * av) * boost, (-0.12 + 0.018 * av) * boost]}
            subs.append({"FocalLength": 75, "ApertureValue": av, "FocusDistance": distance, "geometry": geometry,
                         "green": geometry, "red": red, "blue": blue, "vignette": vignette})
    return meta, subs


def native_zoom():
    """A synthetic Canon RF 24-70 on the R7 (crop 1.613): 4 focals x 3 apertures x 2 distances,
    geometry with tangential terms and vignetting, no chromatic models."""
    meta = {"Make": "Canon", "Model": "Canon EOS R7", "Lens": "Synthetic RF 24-70mm",
            "LensPrettyName": "Synthetic RF 24-70mm F2.8 (project-made)", "CameraPrettyName": "Canon EOS R7",
            "ImageWidth": 6960, "ImageLength": 4640, "SensorFormatFactor": 1.613, "CameraRawProfile": "True"}
    subs = []
    for focal_mm in (24, 35, 50, 70):
        t = (focal_mm - 24) / 46
        for distance in (20.0, 0.8):
            near = distance < 1
            for n in (2.8, 4, 8):
                av = apex(n)
                focal = focal_mm / 22.3 * (1.01 if near else 1.0)
                geometry = {"FocalLengthX": focal, "FocalLengthY": focal, "ImageXCenter": 0.4994, "ImageYCenter": 0.5021,
                            "radial": [-0.09 + 0.11 * t + 0.0003 * (av - 6) + (0.004 if near else 0.0), 0.05 - 0.04 * t, -0.01 + 0.005 * t],
                            "tangential": [0.0003 - 0.0002 * t, -0.0002 + 0.0001 * t]}
                boost = 1.05 if near else 1.0
                vignette = {"FocalLengthX": focal, "FocalLengthY": focal, "ImageXCenter": 0.4996, "ImageYCenter": 0.5017,
                            "params": [-(1.1 - 0.12 * av) * (1 - 0.35 * t) * boost, (0.3 - 0.03 * av) * boost, (-0.06 + 0.006 * av) * boost]}
                subs.append({"FocalLength": focal_mm, "ApertureValue": av, "FocusDistance": distance, "geometry": geometry,
                             "vignette": vignette})
    return meta, subs


META_ORDER = ["Make", "Model", "Lens", "LensPrettyName", "CameraPrettyName", "ImageWidth", "ImageLength"]


def _model_props(model, kind):
    props = []
    if "ScaleFactor" in model:
        props.append(("ScaleFactor", fmt(model["ScaleFactor"])))
    props += [("FocalLengthX", fmt(model["FocalLengthX"])), ("FocalLengthY", fmt(model["FocalLengthY"])),
              ("ImageXCenter", fmt(model["ImageXCenter"])), ("ImageYCenter", fmt(model["ImageYCenter"]))]
    if kind == "vignette":
        props += [(f"VignetteModelParam{i + 1}", fmt(v)) for i, v in enumerate(model["params"])]
    else:
        props += [(f"RadialDistortParam{i + 1}", fmt(v)) for i, v in enumerate(model["radial"])]
        props += [(f"TangentialDistortParam{i + 1}", fmt(v)) for i, v in enumerate(model["tangential"])]
    return props


def _sub_props(meta, sub):
    props = [(key, str(meta[key])) for key in META_ORDER]
    props += [("FocalLength", fmt(sub["FocalLength"])), ("ApertureValue", fmt(sub["ApertureValue"])),
              ("CameraRawProfile", meta["CameraRawProfile"]), ("FocusDistance", fmt(sub["FocusDistance"])),
              ("SensorFormatFactor", fmt(meta["SensorFormatFactor"]))]
    return props


NESTED = [("green", "ChromaticGreenModel", "geometry"), ("red", "ChromaticRedGreenModel", "geometry"),
          ("blue", "ChromaticBlueGreenModel", "geometry"), ("vignette", "VignetteModel", "vignette")]


def _open(comment, packet):
    lines = ['<?xpacket begin="﻿" id="W5M0MpCehiHzreSzNTczkc9d"?>' if packet else '<?xml version="1.0" encoding="UTF-8"?>',
             f"<!-- {HEADER} {comment} -->",
             '<x:xmpmeta xmlns:x="adobe:ns:meta/">',
             ' <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">',
             '  <rdf:Description rdf:about=""',
             '    xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"',
             '    xmlns:stCamera="http://ns.adobe.com/photoshop/1.0/camera-profile">']
    return lines


def _close(packet):
    lines = ["  </rdf:Description>", " </rdf:RDF>", "</x:xmpmeta>"]
    if packet:
        lines.append('<?xpacket end="w"?>')
    return lines


def element_form(meta, subs, comment, packet=False):
    lines = _open(comment, packet) + ["   <photoshop:CameraProfiles>", "    <rdf:Seq>"]
    for sub in subs:
        lines.append('     <rdf:li rdf:parseType="Resource">')
        lines += [f"      <stCamera:{k}>{v}</stCamera:{k}>" for k, v in _sub_props(meta, sub)]
        lines.append('      <stCamera:PerspectiveModel rdf:parseType="Resource">')
        lines.append("       <stCamera:Version>2</stCamera:Version>")
        lines += [f"       <stCamera:{k}>{v}</stCamera:{k}>" for k, v in _model_props(sub["geometry"], "geometry")]
        for key, tag, kind in NESTED:
            if key in sub:
                lines.append(f'       <stCamera:{tag} rdf:parseType="Resource">')
                lines += [f"        <stCamera:{k}>{v}</stCamera:{k}>" for k, v in _model_props(sub[key], kind)]
                lines.append(f"       </stCamera:{tag}>")
        lines.append("      </stCamera:PerspectiveModel>")
        lines.append("     </rdf:li>")
    lines += ["    </rdf:Seq>", "   </photoshop:CameraProfiles>"] + _close(packet)
    return "\n".join(lines) + "\n"


def _attributes(props, indent):
    return ("\n" + " " * indent).join(f'stCamera:{k}="{v}"' for k, v in props)


def attribute_form(meta, subs, comment):
    lines = _open(comment, False) + ["   <photoshop:CameraProfiles>", "    <rdf:Seq>"]
    for sub in subs:
        lines.append("     <rdf:li>")
        lines.append(f"      <rdf:Description {_attributes(_sub_props(meta, sub), 8)}>")
        lines.append("       <stCamera:PerspectiveModel>")
        lines.append(f'        <rdf:Description stCamera:Version="2" {_attributes(_model_props(sub["geometry"], "geometry"), 10)}>')
        for key, tag, kind in NESTED:
            if key in sub:
                lines.append(f"         <stCamera:{tag}><rdf:Description {_attributes(_model_props(sub[key], kind), 11)}/></stCamera:{tag}>")
        lines.append("        </rdf:Description>")
        lines.append("       </stCamera:PerspectiveModel>")
        lines.append("      </rdf:Description>")
        lines.append("     </rdf:li>")
    lines += ["    </rdf:Seq>", "   </photoshop:CameraProfiles>"] + _close(False)
    return "\n".join(lines) + "\n"


def no_profiles():
    lines = _open("Deliberately invalid: a well-formed XMP packet with no photoshop:CameraProfiles.", False)
    lines += ["   <stCamera:Make>Canon</stCamera:Make>", "   <stCamera:Model>Canon EOS R7</stCamera:Model>",
              "   <stCamera:LensPrettyName>Synthetic lens without profiles</stCamera:LensPrettyName>"] + _close(False)
    return "\n".join(lines) + "\n"


def lcp_files():
    fuji_meta, fuji_subs = other_mount_75mm()
    zoom_meta, zoom_subs = native_zoom()
    files = {
        "synthetic-other-mount-75mm.lcp": element_form(fuji_meta, fuji_subs, "Other-mount 75 mm prime, element form.", packet=True),
        "synthetic-native-zoom.lcp": element_form(zoom_meta, zoom_subs, "Native R7 zoom, element form, no chromatic models."),
        "synthetic-attributes.lcp": attribute_form(fuji_meta, fuji_subs, "The data of synthetic-other-mount-75mm.lcp in attribute form."),
        "corrupt-no-profiles.lcp": no_profiles(),
    }
    whole = element_form(zoom_meta, zoom_subs[:2], "Deliberately truncated in the middle of an element.")
    cut = whole.index("<stCamera:RadialDistortParam2>") + len("<stCamera:RadialDist")
    files["corrupt-truncated.lcp"] = whole[:cut]
    return {name: text.encode("utf-8") for name, text in files.items()}


SHOTS = [
    ("synthetic-other-mount-75mm.lcp", 75, 1.2, 1), ("synthetic-other-mount-75mm.lcp", 75, 1.8, 1),
    ("synthetic-other-mount-75mm.lcp", 75, 4, 1), ("synthetic-other-mount-75mm.lcp", 75, 16, 1),
    ("synthetic-other-mount-75mm.lcp", 75, 1.0, 1), ("synthetic-other-mount-75mm.lcp", 50, 2.8, 1),
    ("synthetic-other-mount-75mm.lcp", 75, 2.8, 6),
    ("synthetic-attributes.lcp", 75, 1.2, 1), ("synthetic-attributes.lcp", 75, 1.8, 1), ("synthetic-attributes.lcp", 50, 2.8, 1),
    ("synthetic-native-zoom.lcp", 24, 2.8, 1), ("synthetic-native-zoom.lcp", 30, 5.6, 1), ("synthetic-native-zoom.lcp", 42, 3.5, 1),
    ("synthetic-native-zoom.lcp", 70, 8, 1), ("synthetic-native-zoom.lcp", 18, 4, 1), ("synthetic-native-zoom.lcp", 100, 11, 8),
    ("corrupt-truncated.lcp", 75, 1.2, 1), ("corrupt-no-profiles.lcp", 75, 1.2, 1),
]


def lcp_expected(files):
    cases = []
    for name, focal, f_number, orientation in SHOTS:
        width, height = (4640, 6960) if orientation >= 5 else (6960, 4640)
        result = s17_oracle.lcp_resolve_bytes(files[name], float(focal), float(f_number), 1.613, orientation,
                                              "Canon", "Canon EOS R7")
        cases.append({"file": name, "focal": focal, "fNumber": f_number, "imageCrop": 1.613, "orientation": orientation,
                      "width": width, "height": height, "camera": {"make": "Canon", "model": "Canon EOS R7"}, "expected": result})
    return {"schemaVersion": 1, "generator": "Tests/Fixtures/lens/make_lens_fixtures.py (s17_oracle.lcp_resolve_bytes)",
            "normative": "expected.resolved (numbers rounded to 1e-12), profile.calibCrop, profile.calibAspect, and "
                         "error vs non-error. profile.key/name/sourceVersion/mountRelation and the error reason strings "
                         "are the oracle's illustrative choices.",
            "cases": cases}


def render_all():
    """{relative path: bytes} of every generated file."""
    files = lcp_files()
    out = {f"lcp/{name}": data for name, data in files.items()}
    out["lens-fixtures.json"] = s17_oracle.fixture_text().encode("utf-8")
    out["lcp-expected.json"] = (json.dumps(lcp_expected(files), indent=1, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")
    return out


def main(argv):
    files = render_all()
    if "--check" in argv:
        stale = []
        for path, data in sorted(files.items()):
            target = os.path.join(HERE, path)
            if not os.path.exists(target) or open(target, "rb").read() != data:
                stale.append(path)
        print(json.dumps({"check": "lens fixtures up to date", "stale": stale, "result": "PASS" if not stale else "FAIL"}, indent=1))
        return 0 if not stale else 1
    os.makedirs(os.path.join(HERE, "lcp"), exist_ok=True)
    for path, data in sorted(files.items()):
        with open(os.path.join(HERE, path), "wb") as handle:
            handle.write(data)
        print(f"wrote {path} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
