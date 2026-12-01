#!/usr/bin/env python3
"""PEALPHA v1 golden fixtures (document 30 "Golden fixtures must cover ..."; ADR-042).

Writes Tests/Fixtures/artifacts/pealpha/*.pealpha and expected.json, deterministically (fixed
seed, Python stdlib only: struct, zlib, hashlib, random). Written from document 30, separately
from the Swift writer. Synthetic values only; no private pixels.

  make_pealpha_fixtures.py          regenerate
  make_pealpha_fixtures.py --check  exit 1 if the committed files differ from a regeneration

expected.json, per file: {"expect": "decode", "width", "height", "sha256"} where sha256 is the
SHA-256 of the decoded little-endian Float32 bytes (row-major, whole image); or
{"expect": "reject", "kind": malformed|limitExceeded|unsupported|integrity, "why"}. The kind is
the production reader's ParseFailure kind for the first violated rule in document 30's order
(header, manifest, every index entry, then per tile: inflate, SHA-256, values).
"""

import hashlib
import json
import os
import random
import struct
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "pealpha")
SEED = 20261001
F_ZERO, F_NEG_ZERO, F_ONE = 0x00000000, 0x80000000, 0x3F800000
F_HALF, F_NAN, F_POS_INF, F_NEG_INF, F_NEG_HALF, F_ONE_HALF = 0x3F000000, 0x7FC00000, 0x7F800000, 0xFF800000, 0xBF000000, 0x3FC00000


def bits_of(value):
    return struct.unpack("<I", struct.pack("<f", value))[0]


def tile_bytes(bits, width, height, column, row):
    tw = min(256, width - 256 * column)
    th = min(256, height - 256 * row)
    out = bytearray()
    for y in range(th):
        start = (256 * row + y) * width + 256 * column
        out += struct.pack("<%dI" % tw, *bits[start:start + tw])
    return bytes(out), tw, th


def full_manifest(width, height, **overrides):
    """All nine keys are required (orchestrator ruling 2026-10-01)."""
    manifest = {
        "coordinateVersion": 1, "coverageDimensions": [width, height],
        "coverageToOrientedSource": {"direction": "coverageToOrientedSource", "matrix": [1, 0, 0, 0, 1, 0, 0, 0, 1], "units": "pixels"},
        "dependencyHash": "0" * 64, "normalization": {"id": "clamp-unit", "version": 1},
        "producer": {"id": "fixture.synthetic", "version": "1"}, "selectedInstances": [0],
        "sourceAssetID": "00000000-0000-4000-8000-000000000001", "sourceDimensions": [width, height]}
    manifest.update(overrides)
    return manifest


def manifest_text(manifest):
    return json.dumps(manifest, sort_keys=True, separators=(",", ":"))


def encode(bits, width, height, manifest=None, force_codec=None):
    """Returns (file bytes, list of entry dicts) for a valid file. force_codec: {k: codec}
    stores tile k with that codec when legal (raw instead of zlib, for example)."""
    if manifest is None:
        manifest = full_manifest(width, height)
    manifest_bytes = manifest if isinstance(manifest, bytes) else manifest_text(manifest).encode()
    across, down = (width + 255) // 256, (height + 255) // 256
    count = across * down
    index_offset = 64 + len(manifest_bytes)
    payload_offset = index_offset + 64 * count
    entries, payloads = [], bytearray()
    for row in range(down):
        for column in range(across):
            raw, tw, th = tile_bytes(bits, width, height, column, row)
            k = row * across + column
            digest = hashlib.sha256(raw).digest()
            if all(b == 0 for b in raw) and (force_codec or {}).get(k) is None:
                codec, stored = 0, b""
            else:
                compressed = zlib.compress(raw, 6)
                codec, stored = (2, compressed) if len(compressed) < len(raw) else (1, raw)
                if (force_codec or {}).get(k) == 1:
                    codec, stored = 1, raw
            offset = 0 if codec == 0 else payload_offset + len(payloads)
            entries.append({"x": column, "y": row, "w": tw, "h": th, "codec": codec, "offset": offset,
                            "stored": len(stored), "decoded": tw * th * 4, "sha": digest})
            payloads += stored
    return assemble(width, height, manifest_bytes, entries, bytes(payloads)), entries


def header(width, height, tile_count, manifest_len, index_offset, payload_offset, total, version=1, flags=0, header_bytes=64,
           side=256, channels=1):
    return (b"PEALPHA\0" + struct.pack("<HHIIIHHI", version, flags, header_bytes, width, height, side, channels, tile_count)
            + struct.pack("<QQQQ", manifest_len, index_offset, payload_offset, total))


def entry_bytes(e):
    return (struct.pack("<IIHHB", e["x"], e["y"], e["w"], e["h"], e["codec"]) + bytes(e.get("reserved", b"\0\0\0"))
            + struct.pack("<QII", e["offset"], e["stored"], e["decoded"]) + e["sha"])


def assemble(width, height, manifest_bytes, entries, payloads):
    index_offset = 64 + len(manifest_bytes)
    payload_offset = index_offset + 64 * len(entries)
    total = payload_offset + len(payloads)
    return (header(width, height, len(entries), len(manifest_bytes), index_offset, payload_offset, total) + manifest_bytes
            + b"".join(entry_bytes(e) for e in entries) + payloads)


def decoded_sha(bits):
    return hashlib.sha256(struct.pack("<%dI" % len(bits), *bits)).hexdigest()


def put_u(data, offset, fmt, value):
    data = bytearray(data)
    struct.pack_into(fmt, data, offset, value)
    return bytes(data)


def build():
    rng = random.Random(SEED)
    files = {}

    def valid(name, bits, width, height, manifest=None, force_codec=None, why=""):
        data, _ = encode(bits, width, height, manifest, force_codec)
        files[name] = (data, {"expect": "decode", "width": width, "height": height, "sha256": decoded_sha(bits), "why": why})

    def reject(name, data, kind, why):
        files[name] = (data, {"expect": "reject", "kind": kind, "why": why})

    # ---- valid ----
    valid("v-1x1-half", [F_HALF], 1, 1, why="1x1, raw (zlib is not smaller)")
    valid("v-1x1-negzero", [F_NEG_ZERO], 1, 1, why="-0 is stored, not sparse")
    valid("v-256-zero", [F_ZERO] * 65536, 256, 256, why="all +0: one sparse tile")
    valid("v-256-negzero", [F_NEG_ZERO] * 65536, 256, 256, why="all -0: zlib, preserved as bytes")
    ramp = [bits_of(((x + y) % 257) / 256.0) for y in range(259) for x in range(257)]
    valid("v-257x259-ramp", ramp, 257, 259, why="edge tiles 1 and 3 px wide/high")
    specials = [F_ZERO, F_NEG_ZERO, F_ONE, 0x00000001, 0x00800000, 0x007FFFFF, F_HALF]
    mixed = [specials[(x * 7 + y * 3) % len(specials)] for y in range(259) for x in range(257)]
    valid("v-257x259-subnormal-mixed", mixed, 257, 259, why="subnormals, +0, -0, 1.0 bit-exact")
    dense = [rng.randrange(0, F_ONE + 1) for _ in range(256 * 160)]
    valid("v-256x160-dense-random", dense, 256, 160, why="random finite coverage (all bit patterns in [0, 1])")
    soft = []
    for y in range(384):
        for x in range(512):
            d = ((x - 256) ** 2 + (y - 192) ** 2) ** 0.5
            soft.append(bits_of(min(1.0, max(0.0, (150.0 - d) / 40.0))))
    valid("v-512x384-soft-edges", soft, 512, 384, why="fractional soft edge (radial), sparse corners")
    codecs = [F_ZERO] * (600 * 300)
    for y in range(300):
        for x in range(256, 512):
            codecs[y * 600 + x] = bits_of(0.25 if (x // 8 + y // 8) % 2 else 0.75)
        for x in range(512, 600):
            codecs[y * 600 + x] = rng.randrange(0, F_ONE + 1)
    valid("v-600x300-mixed-codecs", codecs, 600, 300, why="sparse, zlib and raw tiles in one file")
    scaled = full_manifest(64, 48, coverageToOrientedSource={
        "direction": "coverageToOrientedSource", "matrix": [108.75, 0, 0, 0, 96.666015625, 0, 0, 0, 1], "units": "pixels"},
        dependencyHash="0" * 63 + "1", producer={"id": "fixture.synthetic", "version": "Version 27.0.1 (\u00e9)"},
        selectedInstances=[0, 2], sourceDimensions=[6960, 4640])
    gradient = [bits_of(x / 63.0) for y in range(48) for x in range(64)]
    valid("v-64x48-scaled-manifest", gradient, 64, 48, manifest=scaled, why="scale transform, two instances, non-ASCII version")

    # ---- hostile, built from a small valid base (2x2 tiles: 260x258, mixed codecs) ----
    W, H = 260, 258
    base_bits = [F_ZERO] * (W * H)
    for y in range(H):
        for x in range(W):
            if x < 256 and y < 256:
                base_bits[y * W + x] = bits_of(((x // 16 + y // 16) % 4) / 3.0)
            elif x >= 256 and y < 256:
                base_bits[y * W + x] = rng.randrange(0, F_ONE + 1)
    # Tile 1 is forced raw (random coverage still compresses a little: the top byte is <= 0x3F);
    # document 30 binds the encoder's choice, and readers accept raw either way.
    base, entries = encode(base_bits, W, H, force_codec={1: 1})
    manifest_bytes = manifest_text(full_manifest(W, H)).encode()
    index_offset = 64 + len(manifest_bytes)
    payload_offset = index_offset + 64 * 4
    assert [e["codec"] for e in entries] == [2, 1, 0, 0], [e["codec"] for e in entries]
    payloads = base[payload_offset:]
    valid("v-260x258-base", base_bits, W, H, force_codec={1: 1}, why="the base of the hostile cases (zlib, raw, sparse, sparse)")

    def with_entries(new_entries, new_payloads=None, manifest=manifest_bytes, width=W, height=H):
        return assemble(width, height, manifest, new_entries, payloads if new_payloads is None else new_payloads)

    def changed(k, **fields):
        copy = [dict(e) for e in entries]
        copy[k].update(fields)
        return copy

    reject("r-short-header", base[:63], "malformed", "shorter than the header")
    reject("r-magic", b"PEALPHB\0" + base[8:], "malformed", "wrong magic")
    reject("r-version", put_u(base, 8, "<H", 2), "unsupported", "containerVersion 2")
    reject("r-flags", put_u(base, 10, "<H", 1), "unsupported", "unknown flag")
    reject("r-header-bytes", put_u(base, 12, "<I", 128), "malformed", "headerBytes 128")
    reject("r-width-zero", put_u(base, 16, "<I", 0), "limitExceeded", "width 0")
    reject("r-width-131073", put_u(base, 16, "<I", 131073), "limitExceeded", "side over cap")
    reject("r-width-2p32-1", put_u(base, 16, "<I", 0xFFFFFFFF), "limitExceeded", "side 2^32-1")
    over = put_u(put_u(base, 16, "<I", 131072), 20, "<I", 2049)
    reject("r-area-over", over, "limitExceeded", "area 131072x2049 > 2^28")
    reject("r-tile-side", put_u(base, 24, "<H", 512), "unsupported", "tileSide 512")
    reject("r-channels", put_u(base, 26, "<H", 2), "unsupported", "two channels")
    reject("r-tile-count", put_u(base, 28, "<I", 5), "malformed", "tileCount 5 for 2x2 tiles")
    reject("r-tile-count-overflow", put_u(base, 28, "<I", 0xFFFFFFFF), "malformed", "tileCount 2^32-1")
    reject("r-manifest-2p63", put_u(base, 32, "<Q", 1 << 63), "limitExceeded", "manifest length 2^63")
    reject("r-manifest-over-1mib", put_u(base, 32, "<Q", (1 << 20) + 1), "limitExceeded", "manifest 1 MiB + 1")
    reject("r-index-offset", put_u(base, 40, "<Q", index_offset + 1), "malformed", "indexOffset off by one")
    reject("r-index-offset-wrap", put_u(base, 40, "<Q", (1 << 64) - 1), "malformed", "indexOffset 2^64-1")
    reject("r-payload-offset", put_u(base, 48, "<Q", payload_offset - 64), "malformed", "payloadOffset inside the index")
    reject("r-total-max", put_u(base, 56, "<Q", (1 << 64) - 1), "malformed", "totalFileBytes 2^64-1")
    reject("r-total-mismatch", put_u(base, 56, "<Q", len(base) + 1), "malformed", "totalFileBytes != file length")
    reject("r-truncated", put_u(base[:-1], 56, "<Q", len(base) - 1), "malformed", "last byte cut; length field adjusted")
    reject("r-truncated-raw", base[:-1], "malformed", "last byte cut")
    reject("r-trailing", put_u(base + b"\0", 56, "<Q", len(base) + 1), "malformed", "one byte after the last payload")

    def manifest_case(name, text, kind, why):
        mb = text.encode()
        reject(name, with_entries([dict(e, offset=(e["offset"] - len(manifest_bytes) + len(mb)) if e["codec"] else 0) for e in entries],
                                  manifest=mb), kind, why)
    base_text = manifest_text(full_manifest(W, H))
    manifest_case("r-manifest-not-json", base_text[:-1], "malformed", "manifest is not JSON (truncated)")
    manifest_case("r-manifest-unknown-key", base_text[:-1] + ',"path":"/x"}', "malformed", "unknown manifest key")
    without = full_manifest(W, H)
    del without["dependencyHash"]
    manifest_case("r-manifest-missing-key", manifest_text(without), "malformed", "dependencyHash missing (all nine required)")
    only_two = '{"coordinateVersion":1,"coverageDimensions":[%d,%d]}' % (W, H)
    manifest_case("r-manifest-two-keys", only_two, "malformed", "only coordinateVersion and coverageDimensions")
    manifest_case("r-manifest-dims", manifest_text(full_manifest(W, H, coverageDimensions=[H, W])), "integrity",
                  "coverageDimensions differ from the header")
    manifest_case("r-manifest-version", manifest_text(full_manifest(W, H, coordinateVersion=2)), "unsupported", "coordinateVersion 2")
    manifest_case("r-manifest-normalization", manifest_text(full_manifest(W, H, normalization={"id": "clamp-unit", "version": 2})),
                  "unsupported", "unregistered normalization clamp-unit v2")
    manifest_case("r-manifest-instances-all", manifest_text(full_manifest(W, H, selectedInstances="all")), "malformed",
                  "selectedInstances is not an array")
    manifest_case("r-manifest-duplicate-key", '{"coordinateVersion":1,' + base_text[1:], "malformed", "duplicate key")

    swapped = [dict(e) for e in entries]
    swapped[0], swapped[1] = dict(entries[1]), dict(entries[0])
    reject("r-out-of-order", with_entries(swapped), "malformed", "tiles (1,0) and (0,0) swapped")
    duplicate = [dict(e) for e in entries]
    duplicate[1] = dict(entries[0])
    reject("r-duplicate-tile", with_entries(duplicate), "malformed", "tile (0,0) listed twice")
    reject("r-edge-width", with_entries(changed(1, w=256, decoded=256 * 256 * 4)), "malformed", "edge tile claims 256 wide")
    reject("r-codec-unknown", with_entries(changed(2, codec=3)), "unsupported", "codec 3")
    reject("r-reserved", with_entries(changed(0, reserved=b"\0\1\0")), "malformed", "reserved byte set")
    reject("r-decoded-lie", with_entries(changed(0, decoded=0xFFFFFFFF)), "malformed", "decoded bytes 2^32-1")
    reject("r-offset-2p63", with_entries(changed(0, offset=1 << 63)), "malformed", "payload offset 2^63")
    reject("r-offset-gap", with_entries(changed(1, offset=entries[1]["offset"] + 1)), "malformed", "gap between payloads")
    reject("r-offset-overlap", with_entries(changed(1, offset=entries[1]["offset"] - 1)), "malformed", "payloads overlap")
    reject("r-raw-length", with_entries(changed(1, stored=entries[1]["stored"] - 4), payloads[:-4]), "malformed",
           "raw stored length != decoded length")
    reject("r-sparse-payload", with_entries(changed(2, offset=payload_offset + len(payloads))), "malformed",
           "sparse tile with an offset")
    zlib_not_smaller = changed(0, stored=entries[0]["decoded"])
    reject("r-zlib-not-smaller", with_entries(zlib_not_smaller), "malformed", "zlib stored >= decoded")

    # Tile 0 is zlib. Replace its stream (fixing offsets) to test the inflater.
    def replace_tile0(name, stream, kind, why, rehash_bits=None):
        delta = len(stream) - entries[0]["stored"]
        copy = [dict(e) for e in entries]
        copy[0]["stored"] = len(stream)
        copy[1]["offset"] = entries[1]["offset"] + delta
        if rehash_bits is not None:
            copy[0]["sha"] = hashlib.sha256(rehash_bits).digest()
        reject(name, with_entries(copy, stream + payloads[entries[0]["stored"]:]), kind, why)

    tile0_raw, _, _ = tile_bytes(base_bits, W, H, 0, 0)
    stream0 = payloads[:entries[0]["stored"]]
    reject_bomb = zlib.compress(b"\0" * (entries[0]["decoded"] * 4), 9)
    replace_tile0("r-deflate-overrun", reject_bomb, "limitExceeded", "inflates to 4x the declared size")
    replace_tile0("r-deflate-trailing", stream0 + b"\0\0", "malformed", "bytes after the zlib stream end")
    short = zlib.compress(tile0_raw[:-4], 6)
    replace_tile0("r-deflate-short", short, "malformed", "stream decodes to 4 bytes fewer")
    replace_tile0("r-deflate-truncated", stream0[:-10], "malformed", "stream cut in the middle")
    bad_adler = stream0[:-1] + bytes([stream0[-1] ^ 0xFF])
    replace_tile0("r-deflate-adler", bad_adler, "integrity", "Adler-32 checksum flipped")
    raw_deflate = zlib.compressobj(6, zlib.DEFLATED, -15)
    raw_stream = raw_deflate.compress(tile0_raw) + raw_deflate.flush()
    replace_tile0("r-deflate-raw-not-zlib", raw_stream, "integrity", "raw DEFLATE without the zlib header")

    flipped = bytearray(entries[0]["sha"])
    flipped[0] ^= 1
    reject("r-hash", with_entries(changed(0, sha=bytes(flipped))), "integrity", "tile 0 SHA-256 flipped")
    reject("r-sparse-hash", with_entries(changed(2, sha=b"\0" * 32)), "integrity", "sparse tile hash is not SHA-256(zeros)")

    # Out-of-range values with correct hashes (raw tile 1 replaced).
    for name, value, why in [("r-value-nan", F_NAN, "NaN"), ("r-value-posinf", F_POS_INF, "+Inf"), ("r-value-neginf", F_NEG_INF, "-Inf"),
                             ("r-value-neg-half", F_NEG_HALF, "-0.5"), ("r-value-1p5", F_ONE_HALF, "1.5"),
                             ("r-value-neg-subnormal", 0x80000001, "negative subnormal")]:
        tile1 = bytearray(payloads[entries[0]["stored"]:])
        struct.pack_into("<I", tile1, 4 * 17, value)
        copy = changed(1, sha=hashlib.sha256(bytes(tile1)).digest())
        reject(name, with_entries(copy, payloads[:entries[0]["stored"]] + bytes(tile1)), "integrity", why + " with a correct hash")
    return files


def main():
    files = build()
    expected = {"generator": "make_pealpha_fixtures.py", "seed": SEED, "spec": "docs/30 PEALPHA v1 (ADR-042; rulings 2026-10-01: all nine manifest keys required, coordinateVersion 1, normalization clamp-unit v1 only)",
                "files": {name + ".pealpha": meta for name, (_, meta) in sorted(files.items())}}
    expected_bytes = (json.dumps(expected, indent=1, sort_keys=True) + "\n").encode()
    if "--check" in sys.argv:
        bad = []
        for name, (data, _) in files.items():
            path = os.path.join(OUT, name + ".pealpha")
            if not os.path.isfile(path) or open(path, "rb").read() != data:
                bad.append(name)
        path = os.path.join(OUT, "expected.json")
        if not os.path.isfile(path) or open(path, "rb").read() != expected_bytes:
            bad.append("expected.json")
        listed = {n for n in os.listdir(OUT) if n.endswith(".pealpha")} if os.path.isdir(OUT) else set()
        bad += sorted(listed - {n + ".pealpha" for n in files})
        print("PEALPHA fixtures", "differ: " + ", ".join(bad) if bad else "identical")
        return 1 if bad else 0
    os.makedirs(OUT, exist_ok=True)
    for name, (data, _) in files.items():
        with open(os.path.join(OUT, name + ".pealpha"), "wb") as handle:
            handle.write(data)
    with open(os.path.join(OUT, "expected.json"), "wb") as handle:
        handle.write(expected_bytes)
    print(f"wrote {len(files)} fixtures to {OUT}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
