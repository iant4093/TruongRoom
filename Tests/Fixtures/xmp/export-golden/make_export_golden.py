#!/usr/bin/env python3
"""Writes the S22c golden outputs of the Lightroom-format preset writer (synthetic; invented names,
UUIDs and values; no creative intent and nothing derived from a private preset).

The bytes are produced here independently from the written rule (S22 brief section 10; document 32):
UTF-8, LF line ends, x:xmpmeta / rdf:RDF / one rdf:Description rdf:about="" with only the crs
namespace; crs scalar fields as attributes sorted by local name (byte order); then crs:Group (when the
group is not empty) and crs:Name as rdf:Alt with one x-default rdf:li, and curves as rdf:Seq of
"x, y" items, all as elements sorted by local name. XmpPresetWriterTests compares the Swift writer
with these files byte for byte, and Tests/IndependentVerifier/verify_preset_export.py reads them in
its self-test.

  make_export_golden.py            rewrite the files next to this script
  make_export_golden.py --check    exit 1 if a file differs from what this script writes
"""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
CRS = "http://ns.adobe.com/camera-raw-settings/1.0/"
RDF = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"


def attribute_text(text):
    return (text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")
            .replace("\t", "&#x9;").replace("\n", "&#xA;").replace("\r", "&#xD;"))


def element_text(text):
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\r", "&#xD;")


def packet(name, group, uuid, scalars, sequences):
    attributes = dict(scalars)
    attributes.update({"HasSettings": "True", "PresetType": "Normal", "ProcessVersion": "15.4", "UUID": uuid})
    elements = {}
    for local, items in sequences.items():
        elements[local] = ("   <crs:%s>\n    <rdf:Seq>\n" % local
                           + "".join("     <rdf:li>%s</rdf:li>\n" % element_text(item) for item in items)
                           + "    </rdf:Seq>\n   </crs:%s>\n" % local)
    for local, value in (("Group", group), ("Name", name)):
        if value:
            elements[local] = ("   <crs:%s>\n    <rdf:Alt>\n     <rdf:li xml:lang=\"x-default\">%s</rdf:li>\n    </rdf:Alt>\n"
                               "   </crs:%s>\n" % (local, element_text(value), local))
    text = '<x:xmpmeta xmlns:x="adobe:ns:meta/">\n <rdf:RDF xmlns:rdf="%s">\n  <rdf:Description rdf:about=""\n    xmlns:crs="%s"' % (RDF, CRS)
    for local in sorted(attributes, key=lambda key: key.encode("utf-8")):
        text += '\n    crs:%s="%s"' % (local, attribute_text(attributes[local]))
    text += ">\n"
    for local in sorted(elements, key=lambda key: key.encode("utf-8")):
        text += elements[local]
    text += "  </rdf:Description>\n </rdf:RDF>\n</x:xmpmeta>\n"
    return text.encode("utf-8")


GOLDEN = {
    # A native preset of this build: Exposure only, with a group.
    "g-01-exposure.xmp": packet("TV Export Exposure", "TV Export Group", "0123456789ABCDEF0123456789ABCDEF",
                                {"Exposure2012": "+0.37"}, {}),
    # Escaping in the name; no group (crs:Group is omitted); a negative and a zero-padded value.
    "g-02-escaping-no-group.xmp": packet("TV \"Quotes\" & <Tags> 'Apostrophe' é", "", "FEDCBA9876543210FEDCBA9876543210",
                                         {"Exposure2012": "-0.05"}, {}),
    # Every encoder kind of the public table (serializer level; most rows have no native
    # mapping in this build, so the library would never write them yet).
    "g-03-encoder-coverage.xmp": packet("TV Encoder Coverage", "", "00000000000000000000000000C0FFEE",
                                        {"WhiteBalance": "Custom", "Temperature": "5500", "Tint": "-10", "Contrast2012": "+15",
                                         "Exposure2012": "-1.20"},
                                        {"ToneCurvePV2012": ["0, 0", "64, 60", "192, 200", "255, 255"],
                                         "ToneCurvePV2012Red": ["0, 0", "255, 250"]}),
    # INT-3: a native preset of every Beta 1 operator family the writer writes (white balance, tone, Clarity, presence,
    # the B&W treatment and mix, the point curve and the parametric splits, grading through SplitToning*, sharpening
    # with its one-decimal radius, noise reduction, vignette style 1, grain). The Transform is never written (E-PERSP).
    "g-04-int3-native-export.xmp": packet("TV INT-3 Native Export", "TV Export Group", "0000000000000000000000000000E1A3",
                                          {"WhiteBalance": "Custom", "Temperature": "5600", "Tint": "+8", "Exposure2012": "-0.15",
                                           "Contrast2012": "+12", "Clarity2012": "+7", "Vibrance": "+9", "ConvertToGrayscale": "True",
                                           "GrayMixerYellow": "+4", "ParametricShadows": "+5", "ParametricShadowSplit": "20",
                                           "ParametricMidtoneSplit": "50", "ParametricHighlightSplit": "80", "SplitToningShadowHue": "220",
                                           "SplitToningBalance": "-10", "ColorGradeBlending": "60", "Sharpness": "40", "SharpenRadius": "+1.2",
                                           "ColorNoiseReduction": "30", "LuminanceNoiseReductionDetail": "50", "PostCropVignetteAmount": "-12",
                                           "PostCropVignetteStyle": "1", "GrainAmount": "15"},
                                          {"ToneCurvePV2012": ["0, 6", "70, 64", "190, 198", "255, 250"]}),
}


def main():
    check = "--check" in sys.argv[1:]
    differs = []
    for name, data in sorted(GOLDEN.items()):
        path = os.path.join(HERE, name)
        if check:
            try:
                with open(path, "rb") as handle:
                    if handle.read() != data:
                        differs.append(name)
            except OSError:
                differs.append(name)
        else:
            with open(path, "wb") as handle:
                handle.write(data)
    if differs:
        print("differs: " + ", ".join(differs), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
