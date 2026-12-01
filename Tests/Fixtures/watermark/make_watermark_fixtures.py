#!/usr/bin/env python3
"""Makes the S21c watermark fixtures (OP-WATERMARK-1; S21 brief section 4). Everything is synthetic
and made here (CC0 1.0), so the files are committed.

    <venv>/bin/python Tests/Fixtures/watermark/make_watermark_fixtures.py

The PNG and JPEG files are written with the standard library only (zlib, struct; the ICC profile is
built here from the Display P3 primaries). The golden vectors need numpy and Pillow from the
test-only venv (TestWork/S21b/experiments/venv: numpy 2.5.3, Pillow 12.3.0); Pillow only decodes
the PNGs made here (its own PNG decoder, independent of ImageIO).

  images/  logo-400x120-alpha-ramp.png    RGBA8, alpha ramp left to right, color ramp top to bottom
           logo16-64x32-rgba.png          RGBA16
           white-100x100-opaque.png       RGB8, all 255
           red-p3-64x64.png               RGB8 (255, 0, 0) with an iCCP Display P3 profile (made here)
           red-untagged-64x64.png         RGB8 (255, 0, 0), no color chunk (= sRGB)
           dark-96x64-alpha.png           RGBA8 near black (codes 0…23), alpha ramp below row 16, no color chunk
  hostile/ bomb-100000x100000.png         valid header declaring 10 gigapixels (refused before decode)
           bomb-9000x9000.png             81 MP: over the 64 MP header ceiling
           large-5000x5000.png            25 MP: under the ceiling, over the 16 MP working limit
           truncated-ihdr.png, bad-crc.png, iend-before-idat.png, unknown-critical.png,
           palette-without-plte.png, not-an-image.gif, empty.png
           jpeg-orientation-6.jpg, jpeg-cmyk.jpg, jpeg-bomb-65000x65000.jpg, jpeg-sos-before-sof.jpg
  geometry-golden.json  T21-8: image marks (9 anchors x 4 rotations x 2 orientations, insets, fit
                        inside) and text marks with a linear stand-in measure (width 0.55 em per
                        character, height 1.2 em), placed by watermark_reference.py
  layer-*.bin           image layers made by watermark_reference.image_layer (premultiplied linear
                        Rec. 2020, opacity applied, rotated): "TRWM", u32 version 1, u32 width,
                        u32 height, then float32 RGBA, little-endian
  manifest.json         every file with its SHA-256, the cases and the predeclared tolerances
"""

import hashlib
import json
import os
import struct
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(HERE, "..", "..", "IndependentVerifier"))
import watermark_reference as ref  # noqa: E402

IMAGES = os.path.join(HERE, "images")
HOSTILE = os.path.join(HERE, "hostile")

# ---------------------------------------------------------------------------------------------
# PNG and JPEG writers (standard library)
# ---------------------------------------------------------------------------------------------


def chunk(kind, payload):
    return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF)


def png_bytes(width, height, depth, color_type, rows, extra=(), ihdr=None, idat=None):
    raw = b"".join(b"\x00" + row for row in rows)
    header = ihdr if ihdr is not None else struct.pack(">IIBBBBB", width, height, depth, color_type, 0, 0, 0)
    body = chunk(b"IHDR", header)
    for kind, payload in extra:
        body += chunk(kind, payload)
    body += chunk(b"IDAT", idat if idat is not None else zlib.compress(raw, 9))
    body += chunk(b"IEND", b"")
    return b"\x89PNG\r\n\x1a\n" + body


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.write(data)


def s15(value):
    return struct.pack(">i", int(round(value * 65536)))


def bradford(source, target):
    m = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]]
    inverse, _ = ref._solve3(m, [0, 0, 0])
    s = [sum(m[r][k] * source[k] for k in range(3)) for r in range(3)]
    t = [sum(m[r][k] * target[k] for k in range(3)) for r in range(3)]
    scale = [[t[0] / s[0], 0, 0], [0, t[1] / s[1], 0], [0, 0, t[2] / s[2]]]
    return ref.matmul(inverse, ref.matmul(scale, m))


D65 = [0.3127 / 0.3290, 1.0, (1 - 0.3127 - 0.3290) / 0.3290]
D50 = [0.96422, 1.0, 0.82521]


def mluc(text):
    encoded = text.encode("utf-16-be")
    return b"mluc" + b"\0" * 4 + struct.pack(">II", 1, 12) + b"enUS" + struct.pack(">II", len(encoded), 28) + encoded


def icc_profile(primaries, description):
    """A minimal ICC v4.3 display profile: D50-adapted colorants (Bradford), sRGB parametric curves."""
    adapt = bradford(D65, D50)
    to_xyz = ref.matmul(adapt, ref.rgb_to_xyz(primaries))
    curve = b"para" + b"\0" * 4 + struct.pack(">HH", 3, 0) + b"".join(
        s15(v) for v in (2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045))
    xyz = lambda v: b"XYZ " + b"\0" * 4 + b"".join(s15(c) for c in v)  # noqa: E731
    tags = [
        (b"desc", mluc(description)),
        (b"cprt", mluc("CC0 1.0: TruongRoom test fixture")),
        (b"wtpt", xyz(D50)),
        (b"chad", b"sf32" + b"\0" * 4 + b"".join(s15(adapt[r][c]) for r in range(3) for c in range(3))),
        (b"rXYZ", xyz([to_xyz[r][0] for r in range(3)])),
        (b"gXYZ", xyz([to_xyz[r][1] for r in range(3)])),
        (b"bXYZ", xyz([to_xyz[r][2] for r in range(3)])),
        (b"rTRC", curve),
        (b"gTRC", curve),
        (b"bTRC", curve),
    ]
    table_size = 4 + 12 * len(tags)
    offset = 128 + table_size
    table = struct.pack(">I", len(tags))
    data = b""
    for signature, payload in tags:
        while (offset + len(data)) % 4:
            data += b"\0"
        table += signature + struct.pack(">II", offset + len(data), len(payload))
        data += payload
    while (offset + len(data)) % 4:
        data += b"\0"
    size = 128 + table_size + len(data)
    header = (struct.pack(">I", size) + b"\0" * 4 + struct.pack(">I", 0x04300000) + b"mntr" + b"RGB " + b"XYZ "
              + struct.pack(">6H", 2026, 10, 2, 0, 0, 0) + b"acsp" + b"\0" * 4 + b"\0" * 4 + b"\0" * 8 + b"\0" * 8
              + struct.pack(">I", 0) + b"".join(s15(v) for v in D50) + b"\0" * 4 + b"\0" * 16 + b"\0" * 28)
    assert len(header) == 128
    return header + table + data


def jpeg_segment(marker, payload):
    return bytes([0xFF, marker]) + struct.pack(">H", len(payload) + 2) + payload


def sof(width, height, components):
    return jpeg_segment(0xC0, struct.pack(">BHHB", 8, height, width, components)
                        + b"".join(bytes([i + 1, 0x11, 0]) for i in range(components)))


def exif_orientation(value):
    tiff = b"MM\x00\x2a" + struct.pack(">I", 8) + struct.pack(">H", 1) + struct.pack(">HHI", 0x0112, 3, 1) + struct.pack(">HH", value, 0) \
        + struct.pack(">I", 0)
    return jpeg_segment(0xE1, b"Exif\x00\x00" + tiff)


# ---------------------------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------------------------


def images():
    made = {}
    rows = []
    for y in range(120):
        row = b""
        for x in range(400):
            green = round(255 * y / 119)
            alpha = round(255 * x / 399)
            row += bytes([255, green, 128, alpha])
        rows.append(row)
    made["logo-400x120-alpha-ramp.png"] = png_bytes(400, 120, 8, 6, rows)
    rows16 = []
    for y in range(32):
        row = b""
        for x in range(64):
            row += struct.pack(">HHHH", 65535 - x * 1000, y * 2000, 30000, 65535 if 8 <= x < 56 and 4 <= y < 28 else 20000)
        rows16.append(row)
    made["logo16-64x32-rgba.png"] = png_bytes(64, 32, 16, 6, rows16)
    made["white-100x100-opaque.png"] = png_bytes(100, 100, 8, 2, [b"\xff" * 300] * 100)
    red = [bytes([255, 0, 0]) * 64] * 64
    profile = icc_profile(ref.PRIMARIES["p3"], "Display P3 (TruongRoom test fixture)")
    made["red-p3-64x64.png"] = png_bytes(64, 64, 8, 2, red, extra=[(b"iCCP", b"Display P3 test\x00\x00" + zlib.compress(profile))])
    made["red-untagged-64x64.png"] = png_bytes(64, 64, 8, 2, red)
    # ADR-129 (S21c V111): a near-black, colored, partly transparent untagged logo (codes 0…23; opaque top rows).
    dark = []
    for y in range(64):
        row = b""
        for x in range(96):
            alpha = 255 if y < 16 else round(255 * x / 95)
            row += bytes([x % 24, y % 20, (x + y) % 16, alpha])
        dark.append(row)
    made["dark-96x64-alpha.png"] = png_bytes(96, 64, 8, 6, dark)
    for name, data in made.items():
        write(os.path.join(IMAGES, name), data)
    return made


def hostile():
    made = {}
    tiny = zlib.compress(b"\x00\x00\x00\x00\x00")
    made["bomb-100000x100000.png"] = png_bytes(100000, 100000, 8, 6, [], idat=tiny)
    made["bomb-9000x9000.png"] = png_bytes(9000, 9000, 8, 2, [], idat=tiny)
    made["large-5000x5000.png"] = png_bytes(5000, 5000, 8, 2, [], idat=tiny)
    good = png_bytes(4, 4, 8, 2, [b"\x10" * 12] * 4)
    made["truncated-ihdr.png"] = good[:20]
    bad = bytearray(good)
    bad[29] ^= 0xFF  # inside the IHDR CRC
    made["bad-crc.png"] = bytes(bad)
    made["iend-before-idat.png"] = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 2, 0, 0, 0)) + chunk(b"IEND", b"")
    made["unknown-critical.png"] = png_bytes(4, 4, 8, 2, [b"\x10" * 12] * 4, extra=[(b"QQQQ", b"x")])
    made["palette-without-plte.png"] = png_bytes(4, 4, 8, 3, [b"\x00" * 4] * 4)
    made["not-an-image.gif"] = b"GIF89a" + b"\x01\x00\x01\x00\x00\x00\x00;"
    made["empty.png"] = b""
    soi, eoi = b"\xff\xd8", b"\xff\xd9"
    sos = jpeg_segment(0xDA, b"\x01\x01\x00\x00\x3f\x00") + b"\x00" * 8
    made["jpeg-orientation-6.jpg"] = soi + exif_orientation(6) + sof(64, 48, 3) + sos + eoi
    made["jpeg-cmyk.jpg"] = soi + sof(64, 48, 4) + sos + eoi
    made["jpeg-bomb-65000x65000.jpg"] = soi + sof(65000, 65000, 3) + sos + eoi
    made["jpeg-sos-before-sof.jpg"] = soi + sos + sof(64, 48, 3) + eoi
    for name, data in made.items():
        write(os.path.join(HOSTILE, name), data)
    return made


def spec(kind="image", anchor="bottomRight", rotation=0, size=150, inset_x=20, inset_y=20, opacity=60, image=None, shadow=False):
    return {"kind": kind, "anchor": anchor, "rotation": rotation, "sizePermille": size, "insetXPermille": inset_x,
            "insetYPermille": inset_y, "opacity": opacity, "image": image, "shadow": shadow}


LOGO = {"sha256": "0" * 64, "width": 400, "height": 120, "format": "png"}


def geometry_cases():
    cases = []
    for width, height in ((2048, 1365), (1365, 2048)):
        for anchor in ref.ANCHORS:
            for rotation in ref.ROTATIONS:
                cases.append({"output": [width, height], "spec": spec(anchor=anchor, rotation=rotation, image=LOGO)})
    extra = [
        ([6960, 4640], spec(anchor="topLeft", size=250, inset_x=0, inset_y=250, image=LOGO)),
        ([800, 1200], spec(anchor="center", size=250, inset_x=250, inset_y=0, rotation=90,
                           image={"sha256": "0" * 64, "width": 8000, "height": 100, "format": "png"})),
        ([1, 1], spec(anchor="bottomRight", size=5, image=LOGO)),
        ([4000, 7], spec(anchor="bottom", size=250, image={"sha256": "0" * 64, "width": 1, "height": 8000, "format": "png"})),
        ([1024, 683], spec(anchor="right", size=5, inset_x=0, inset_y=0, image={"sha256": "0" * 64, "width": 3, "height": 2, "format": "jpeg"})),
        # The fit-inside rule for an image mark (batch B1-D). Within the validated limits (size <= 250 permille of the short
        # edge, insets <= 250 permille) an image mark never needs it: its long side is at most a quarter of the short edge,
        # the area at least half of it. These two cases use insets beyond the limit (refused by validation, so never in a
        # real export) to exercise the geometry's own rule: 250 x 75 into a 200 x 200 area, upright and turned 90 degrees.
        ([1000, 1000], spec(anchor="center", size=250, inset_x=400, inset_y=400, image=LOGO)),
        ([1000, 1000], spec(anchor="topLeft", size=250, inset_x=400, inset_y=400, rotation=90, image=LOGO)),
    ]
    cases += [{"output": out, "spec": s} for out, s in extra]
    for case in cases:
        case["expected"] = ref.image_placement(case["spec"], *case["output"])
    texts = []
    for width, height in ((2048, 1365), (1365, 2048), (300, 200), (16384, 3800)):
        for anchor in ("topLeft", "center", "bottomRight", "bottom"):
            for rotation in (0, 90):
                for characters, shadow, size in ((22, False, 30), (256, True, 250), (1, False, 5)):
                    texts.append({"output": [width, height], "characters": characters,
                                  "spec": spec(kind="text", anchor=anchor, rotation=rotation, size=size, shadow=shadow)})
    texts.append({"output": [2048, 1365], "characters": 0, "spec": spec(kind="text")})
    for case in texts:
        count = case["characters"]
        case["expected"] = ref.text_placement(case["spec"], *case["output"], "x" * count, lambda em, n=count: (0.55 * em * n, 1.2 * em))
    return cases, texts


def write_layer(name, layer):
    import numpy as np
    data = np.ascontiguousarray(layer, dtype="<f4")
    payload = b"TRWM" + struct.pack("<III", 1, data.shape[1], data.shape[0]) + data.tobytes()
    write(os.path.join(HERE, name), payload)
    return payload


def layers():
    import numpy as np
    from PIL import Image
    out = []

    def decode(name):
        image = Image.open(os.path.join(IMAGES, name))
        image.load()
        return np.asarray(image.convert("RGBA" if "A" in image.mode else "RGB"), dtype=np.float64), 255.0

    def decode16(name):
        # Pillow reads 16-bit RGBA as 8-bit RGBA, so the 16-bit samples are inflated here (stdlib).
        with open(os.path.join(IMAGES, name), "rb") as handle:
            data = handle.read()
        width, height = struct.unpack(">II", data[16:24])
        offset, idat = 8, b""
        while offset < len(data):
            length = struct.unpack(">I", data[offset:offset + 4])[0]
            kind = data[offset + 4:offset + 8]
            if kind == b"IDAT":
                idat += data[offset + 8:offset + 8 + length]
            offset += 12 + length
        raw = zlib.decompress(idat)
        stride = width * 8
        rows = [raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)] for y in range(height)]
        assert all(raw[y * (stride + 1)] == 0 for y in range(height)), "the generator writes filter 0 only"
        values = np.array([struct.unpack(f">{width * 4}H", row) for row in rows], dtype=np.float64).reshape(height, width, 4)
        return values, 65535.0

    cases = [
        ("layer-logo-2048x1365-r0-o60.bin", "logo-400x120-alpha-ramp.png", [2048, 1365], spec(image=LOGO, opacity=60), "rec709"),
        ("layer-logo-1365x2048-r90-o100.bin", "logo-400x120-alpha-ramp.png", [1365, 2048], spec(image=LOGO, rotation=90, opacity=100), "rec709"),
        ("layer-white-1000x1000-o50.bin", "white-100x100-opaque.png", [1000, 1000],
         spec(image={"sha256": "0" * 64, "width": 100, "height": 100, "format": "png"}, size=50, opacity=50), "rec709"),
        ("layer-logo16-800x1200-r180-o75.bin", "logo16-64x32-rgba.png", [800, 1200],
         spec(image={"sha256": "0" * 64, "width": 64, "height": 32, "format": "png"}, size=200, rotation=180, opacity=75), "rec709"),
        ("layer-red-p3-1000x1000.bin", "red-p3-64x64.png", [1000, 1000],
         spec(image={"sha256": "0" * 64, "width": 64, "height": 64, "format": "png"}, size=64, opacity=100), "p3"),
        ("layer-red-untagged-1000x1000.bin", "red-untagged-64x64.png", [1000, 1000],
         spec(image={"sha256": "0" * 64, "width": 64, "height": 64, "format": "png"}, size=64, opacity=100), "rec709"),
        ("layer-dark-1500x1000-o100.bin", "dark-96x64-alpha.png", [1500, 1000],
         spec(image={"sha256": "0" * 64, "width": 96, "height": 64, "format": "png"}, size=150, opacity=100), "rec709"),
    ]
    for name, source, output, case_spec, primaries in cases:
        pixels, maximum = decode16(source) if source.startswith("logo16") else decode(source)
        placement = ref.image_placement(case_spec, *output)
        mark_w, mark_h = placement["markSize"]
        layer = ref.image_layer(pixels, case_spec["opacity"], mark_w, mark_h, case_spec["rotation"], source=primaries, alpha_max=maximum)
        payload = write_layer(name, layer)
        out.append({"file": name, "source": source, "output": output, "spec": case_spec, "placement": placement,
                    "layerSize": [int(layer.shape[1]), int(layer.shape[0])], "primaries": primaries,
                    "sha256": hashlib.sha256(payload).hexdigest()})
    return out


def main():
    made = {**{f"images/{k}": v for k, v in images().items()}, **{f"hostile/{k}": v for k, v in hostile().items()}}
    geometry, texts = geometry_cases()
    with open(os.path.join(HERE, "geometry-golden.json"), "w", encoding="utf-8") as handle:
        json.dump({"schema": 1, "generator": "Tests/Fixtures/watermark/make_watermark_fixtures.py",
                   "textMeasure": "width = 0.55 * em * characters, height = 1.2 * em", "image": geometry, "text": texts},
                  handle, indent=1, sort_keys=True)
        handle.write("\n")
    try:
        import numpy
        import PIL
        layer_cases = layers()
        versions = {"numpy": numpy.__version__, "Pillow": PIL.__version__}
    except ImportError as error:
        print(f"golden layers not made (numpy/Pillow missing): {error}", file=sys.stderr)
        return 2
    manifest = {
        "schema": 1,
        "license": "CC0 1.0 (made by this script; no third-party content)",
        "generator": "Tests/Fixtures/watermark/make_watermark_fixtures.py",
        "python": sys.version.split()[0], "versions": versions,
        "files": {name: hashlib.sha256(data).hexdigest() for name, data in sorted(made.items())},
        "geometryGolden": hashlib.sha256(open(os.path.join(HERE, "geometry-golden.json"), "rb").read()).hexdigest(),
        "layers": layer_cases,
        "tolerances": {
            "geometry": "exact (integers; the same IEEE operations in the same order)",
            "layerSRGBUntagged": 5e-4,
            "layerSRGBUntaggedAnalytic": 1e-6,
            "layerP3": 2e-3,
            "compositeClosedForm": 1e-6,
            "gpuVersusCPU": 1e-6,
            "note": "the app converts with ColorSync (ICC) and this reference analytically; predeclared before any comparison. "
                    "ADR-129: untagged sRGB images are converted analytically by the app too; layerSRGBUntaggedAnalytic "
                    "(predeclared 2026-11-07 before the comparison) bounds every untagged rec709 layer",
        },
        "expectedLinearRec2020": {
            "red-p3": list(ref.color_linear_rec2020("#FF0000", source="p3")),
            "red-untagged": list(ref.color_linear_rec2020("#FF0000")),
            "white": list(ref.color_linear_rec2020("#FFFFFF")),
        },
    }
    with open(os.path.join(HERE, "manifest.json"), "w", encoding="utf-8") as handle:
        json.dump(manifest, handle, indent=1, sort_keys=True)
        handle.write("\n")
    print(json.dumps({"files": len(made), "geometry": len(geometry), "text": len(texts), "layers": len(layer_cases)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
