#!/usr/bin/env python3
"""Independent PEALPHA v1 reader (verifier check V40).

Written only from the written specification: document 30 ("Version and validation rules",
"Alpha artifact: PEALPHA v1"), document 26 ("Mask v0", typed errors), ADR-042, and the
orchestrator's manifest key-set decision (2026-10-01). It does not share code with the Swift
codec in PhotoParsers or with any fixture generator.

    read_pealpha(data: bytes) -> {"width": int, "height": int,
                                  "manifest": bytes, "coverage": bytes}

`coverage` is the full mask as row-major little-endian Float32 bytes. Every violation raises
`ValueError` (`PealphaError`) whose message names the failed rule. Python 3 standard library only.

CLI: python3 pealpha_reader.py FILE  -> "width W\\nheight H\\ncoverage_sha256 HEX", or
     "REJECT: <reason>" with exit status 1.

Interpretations of points the specification leaves open are listed in INTERPRETATIONS below.
"""

import hashlib
import json
import math
import struct
import sys
import zlib
from array import array

MAGIC = b"PEALPHA\x00"
CONTAINER_VERSION = 1
HEADER_BYTES = 64
INDEX_ENTRY_BYTES = 64
TILE_SIDE = 256
CHANNELS = 1
MAX_SIDE = 131072
MAX_PIXELS = 268435456
MAX_MANIFEST_BYTES = 1 << 20  # 1 MiB
U64_MAX = (1 << 64) - 1

CODEC_ZERO = 0
CODEC_RAW = 1
CODEC_ZLIB = 2

ONE_BITS = 0x3F800000  # +1.0f
NEG_ZERO_BITS = 0x80000000  # -0.0f

MANIFEST_KEYS = frozenset({
    "coordinateVersion", "coverageDimensions", "sourceAssetID", "sourceDimensions",
    "producer", "dependencyHash", "selectedInstances", "coverageToOrientedSource",
    "normalization",
})
PRODUCER_KEYS = frozenset({"id", "version"})
TRANSFORM_KEYS = frozenset({"direction", "matrix", "units"})
NORMALIZATION_KEYS = frozenset({"id", "version"})
REGISTERED_COORDINATE_VERSIONS = frozenset({1})
REGISTERED_NORMALIZATIONS = frozenset({("clamp-unit", 1)})  # orchestrator ruling 2026-10-01

INTERPRETATIONS = """
- Check order is not specified; only accept/reject is compared, not which rule fires first.
- Arithmetic is exact (unbounded Python ints); any derived offset/size above 2^64-1 rejects.
- codec 2 requires 0 < storedBytes < decodedBytes (doc 30: zlib only when strictly smaller).
- codec 1 storedBytes == decodedBytes; codec 0 offset == 0 and storedBytes == 0.
- The first non-sparse payload must start exactly at payloadOffset; the last one must end
  exactly at totalFileBytes; with no non-sparse tiles payloadOffset must equal totalFileBytes.
- A raw or zlib tile whose decoded bytes are all zero is accepted (doc 30 only says the
  sparse codec may be used only when every byte is zero; the converse is an encoder rule).
- The codec 0 index hash must equal SHA-256 of decodedBytes zero bytes.
- Values: bit patterns 0x00000000..0x3F800000 (+0, subnormals, normals up to 1.0) and
  0x80000000 (-0) are valid; everything else (negatives incl. negative subnormals, >1, Inf,
  NaN) rejects.
- All nine manifest keys are required (orchestrator ruling 2026-10-01).
- Manifest: strict UTF-8 (no BOM), RFC 8259 JSON, no NaN/Infinity literals, no number that
  overflows to infinity, no duplicate keys at any depth, no lone surrogate escapes, top level
  an object with exactly the nine agreed keys; producer/normalization exactly {id, version};
  coverageToOrientedSource exactly {direction, matrix, units}.
- Manifest field types (not fixed by doc 30, chosen here): integer fields must be JSON
  integers (1.0 rejects; booleans reject). coordinateVersion must equal 1 (registered
  versions only; orchestrator ruling 2026-10-01);
  coverageDimensions == [width, height]; sourceDimensions two integers >= 1; sourceAssetID
  non-empty string; dependencyHash 64 lowercase hex digits (doc 30 hash convention);
  selectedInstances an array (element type unspecified, not checked); producer.id non-empty
  string, producer.version non-empty string or integer >= 0; normalization must be exactly
  {"id": "clamp-unit", "version": 1}, the only registered normalization (orchestrator ruling
  2026-10-01); transform direction/units non-empty strings; matrix 3x3 finite numbers,
  given either as 3 rows of 3 or as a flat list of 9.
"""


class PealphaError(ValueError):
    """A PEALPHA v1 file violates the specification (maps to integrityFailure)."""


def _fail(rule, detail=""):
    raise PealphaError(rule + (": " + detail if detail else ""))


# --- Manifest ---------------------------------------------------------------------------------

def _no_duplicates(pairs):
    seen = {}
    for key, value in pairs:
        if key in seen:
            _fail("manifest.duplicateKey", repr(key))
        seen[key] = value
    return seen


def _reject_constant(name):
    _fail("manifest.nonfiniteNumber", name)


def _parse_float(text):
    value = float(text)
    if not math.isfinite(value):
        _fail("manifest.nonfiniteNumber", text)
    return value


def _check_strings(value):
    """Reject lone UTF-16 surrogates introduced by \\u escapes (not valid Unicode text)."""
    if isinstance(value, str):
        try:
            value.encode("utf-8")
        except UnicodeEncodeError:
            _fail("manifest.loneSurrogate")
    elif isinstance(value, dict):
        for key, item in value.items():
            _check_strings(key)
            _check_strings(item)
    elif isinstance(value, list):
        for item in value:
            _check_strings(item)


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _is_number(value):
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and math.isfinite(value))


def _nonempty_str(value):
    return isinstance(value, str) and len(value) > 0


def _exact_keys(obj, keys, rule):
    if not isinstance(obj, dict):
        _fail(rule, "not an object")
    if set(obj.keys()) != keys:
        missing = sorted(keys - set(obj.keys()))
        extra = sorted(set(obj.keys()) - keys)
        _fail(rule, "missing %s, unexpected %s" % (missing, extra))


def _parse_manifest(raw, width, height):
    if raw.startswith(b"\xef\xbb\xbf"):
        _fail("manifest.utf8", "byte-order mark")
    try:
        text = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError as error:
        _fail("manifest.utf8", str(error))
    try:
        doc = json.loads(text, object_pairs_hook=_no_duplicates,
                         parse_constant=_reject_constant, parse_float=_parse_float)
        _check_strings(doc)
    except PealphaError:
        raise
    except (ValueError, RecursionError) as error:
        _fail("manifest.json", str(error) or type(error).__name__)
    _exact_keys(doc, MANIFEST_KEYS, "manifest.keySet")

    cv = doc["coordinateVersion"]
    if not (_is_int(cv) and cv in REGISTERED_COORDINATE_VERSIONS):
        _fail("manifest.coordinateVersion", "unregistered %r (registered: 1)" % (cv,))
    cov = doc["coverageDimensions"]
    if not (isinstance(cov, list) and len(cov) == 2 and all(_is_int(v) for v in cov)
            and cov[0] == width and cov[1] == height):
        _fail("manifest.coverageDimensions", "must equal [width, height] = [%d, %d]" % (width, height))
    src = doc["sourceDimensions"]
    if not (isinstance(src, list) and len(src) == 2 and all(_is_int(v) and v >= 1 for v in src)):
        _fail("manifest.sourceDimensions")
    if not _nonempty_str(doc["sourceAssetID"]):
        _fail("manifest.sourceAssetID")
    dep = doc["dependencyHash"]
    if not (isinstance(dep, str) and len(dep) == 64 and all(c in "0123456789abcdef" for c in dep)):
        _fail("manifest.dependencyHash", "expected 64 lowercase hex digits")
    if not isinstance(doc["selectedInstances"], list):
        _fail("manifest.selectedInstances", "not an array")

    producer = doc["producer"]
    _exact_keys(producer, PRODUCER_KEYS, "manifest.producer")
    if not _nonempty_str(producer["id"]):
        _fail("manifest.producer.id")
    pv = producer["version"]
    if not (_nonempty_str(pv) or (_is_int(pv) and pv >= 0)):
        _fail("manifest.producer.version")

    transform = doc["coverageToOrientedSource"]
    _exact_keys(transform, TRANSFORM_KEYS, "manifest.coverageToOrientedSource")
    if not _nonempty_str(transform["direction"]):
        _fail("manifest.coverageToOrientedSource.direction")
    if not _nonempty_str(transform["units"]):
        _fail("manifest.coverageToOrientedSource.units")
    matrix = transform["matrix"]
    if isinstance(matrix, list) and len(matrix) == 3 and all(isinstance(r, list) for r in matrix):
        flat = [v for row in matrix if len(row) == 3 for v in row]
        ok = all(len(row) == 3 for row in matrix)
    elif isinstance(matrix, list) and len(matrix) == 9:
        flat, ok = matrix, True
    else:
        flat, ok = [], False
    if not (ok and len(flat) == 9 and all(_is_number(v) for v in flat)):
        _fail("manifest.coverageToOrientedSource.matrix", "expected finite 3x3")

    normalization = doc["normalization"]
    _exact_keys(normalization, NORMALIZATION_KEYS, "manifest.normalization")
    nid, nver = normalization["id"], normalization["version"]
    if not (isinstance(nid, str) and _is_int(nver) and (nid, nver) in REGISTERED_NORMALIZATIONS):
        _fail("manifest.normalization", "unregistered %r v%r (registered: clamp-unit v1)" % (nid, nver))
    return doc


# --- Tiles ------------------------------------------------------------------------------------

def _inflate_exact(payload, expected):
    """Inflate a zlib-framed stream to exactly `expected` bytes; never produce more."""
    try:
        d = zlib.decompressobj(zlib.MAX_WBITS)  # zlib framing only (not raw deflate, not gzip)
        out = d.decompress(payload, expected)
        # The output cap can stop inflation before the final block/Adler-32 are consumed;
        # drain the remaining input one output byte at a time to detect overrun.
        tail = d.unconsumed_tail
        while not d.eof and tail:
            extra = d.decompress(tail, 1)
            if extra:
                _fail("tile.zlib.overrun", "inflates beyond decodedBytes %d" % expected)
            if len(d.unconsumed_tail) >= len(tail):
                break
            tail = d.unconsumed_tail
    except zlib.error as error:
        _fail("tile.zlib.invalid", str(error))
    if len(out) != expected:
        _fail("tile.zlib.truncated" if len(out) < expected else "tile.zlib.overrun",
              "inflated %d of %d bytes" % (len(out), expected))
    if d.unconsumed_tail and not d.eof:
        _fail("tile.zlib.overrun", "compressed input remains after decodedBytes")
    if not d.eof:
        _fail("tile.zlib.truncated", "stream end/Adler-32 missing")
    if d.unused_data or d.unconsumed_tail:
        _fail("tile.zlib.trailingData", "%d bytes after stream end" % (len(d.unused_data) + len(d.unconsumed_tail)))
    return out


def _check_values(tile, where):
    values = array("I")
    if values.itemsize != 4:  # pragma: no cover - every supported CPython has 4-byte 'I'
        values = array("L")
    values.frombytes(tile)
    if sys.byteorder == "big":  # pragma: no cover
        values.byteswap()
    if max(values) <= ONE_BITS:
        return
    for i, bits in enumerate(values):
        if bits > ONE_BITS and bits != NEG_ZERO_BITS:
            value = struct.unpack("<f", struct.pack("<I", bits))[0]
            _fail("tile.value", "%s sample %d is %r (0x%08x); must be finite in [0,1]" % (where, i, value, bits))


def read_pealpha(data):
    data = bytes(data)
    size = len(data)
    if size < HEADER_BYTES:
        _fail("header.length", "file is %d bytes, header needs 64" % size)
    (magic, version, flags, header_bytes, width, height, tile_side, channels, tile_count,
     manifest_bytes, index_offset, payload_offset, total_bytes) = struct.unpack_from(
        "<8sHHIIIHHIQQQQ", data, 0)
    if magic != MAGIC:
        _fail("header.magic")
    if version != CONTAINER_VERSION:
        _fail("header.containerVersion", "unsupported version %d" % version)
    if flags != 0:
        _fail("header.flags", "unknown flags 0x%04x" % flags)
    if header_bytes != HEADER_BYTES:
        _fail("header.headerBytes", str(header_bytes))
    if not 1 <= width <= MAX_SIDE:
        _fail("header.width", str(width))
    if not 1 <= height <= MAX_SIDE:
        _fail("header.height", str(height))
    if width * height > MAX_PIXELS:
        _fail("header.area", "%d x %d exceeds %d pixels" % (width, height, MAX_PIXELS))
    if tile_side != TILE_SIDE:
        _fail("header.tileSide", str(tile_side))
    if channels != CHANNELS:
        _fail("header.channels", str(channels))
    tiles_x = -(-width // TILE_SIDE)
    tiles_y = -(-height // TILE_SIDE)
    if tile_count != tiles_x * tiles_y:
        _fail("header.tileCount", "%d, expected %d" % (tile_count, tiles_x * tiles_y))
    if manifest_bytes > MAX_MANIFEST_BYTES:
        _fail("header.manifestByteCount", "%d exceeds 1 MiB" % manifest_bytes)
    expected_index = HEADER_BYTES + manifest_bytes
    if expected_index > U64_MAX or index_offset != expected_index:
        _fail("header.indexOffset", "%d, expected %d" % (index_offset, expected_index))
    expected_payload = index_offset + INDEX_ENTRY_BYTES * tile_count
    if expected_payload > U64_MAX or payload_offset != expected_payload:
        _fail("header.payloadOffset", "%d, expected %d" % (payload_offset, expected_payload))
    if total_bytes != size:
        _fail("header.totalFileBytes", "declares %d, file is %d" % (total_bytes, size))
    if payload_offset > size:
        _fail("header.payloadOffset", "beyond end of file")

    manifest = data[HEADER_BYTES:index_offset]
    _parse_manifest(manifest, width, height)

    # Validate every index entry and the cumulative payload layout before decoding anything.
    entries = []
    cursor = payload_offset
    for i in range(tile_count):
        base = index_offset + i * INDEX_ENTRY_BYTES
        tx, ty, tw, th, codec = struct.unpack_from("<IIHHB", data, base)
        reserved = data[base + 13:base + 16]
        offset, stored, decoded = struct.unpack_from("<QII", data, base + 16)
        digest = data[base + 32:base + 64]
        where = "tile %d" % i
        ex, ey = i % tiles_x, i // tiles_x
        if (tx, ty) != (ex, ey):
            _fail("index.order", "%s is (%d,%d), expected (%d,%d)" % (where, tx, ty, ex, ey))
        ew = min(TILE_SIDE, width - ex * TILE_SIDE)
        eh = min(TILE_SIDE, height - ey * TILE_SIDE)
        if (tw, th) != (ew, eh):
            _fail("index.tileDims", "%s is %dx%d, expected %dx%d" % (where, tw, th, ew, eh))
        if reserved != b"\x00\x00\x00":
            _fail("index.reserved", where)
        if codec not in (CODEC_ZERO, CODEC_RAW, CODEC_ZLIB):
            _fail("index.codec", "%s codec %d" % (where, codec))
        if decoded != ew * eh * 4:
            _fail("index.decodedBytes", "%s declares %d, expected %d" % (where, decoded, ew * eh * 4))
        if codec == CODEC_ZERO:
            if offset != 0 or stored != 0:
                _fail("index.sparse", "%s codec 0 needs offset 0 and storedBytes 0" % where)
        else:
            if codec == CODEC_RAW and stored != decoded:
                _fail("index.rawSize", "%s storedBytes %d != decodedBytes %d" % (where, stored, decoded))
            if codec == CODEC_ZLIB and not 0 < stored < decoded:
                _fail("index.zlibSize", "%s storedBytes %d not in (0, %d)" % (where, stored, decoded))
            if offset != cursor:
                _fail("index.payloadLayout", "%s offset %d, expected %d (gap/overlap/order)" % (where, offset, cursor))
            cursor += stored
            if cursor > size:
                _fail("index.payloadBounds", "%s payload ends past end of file" % where)
        entries.append((ex, ey, ew, eh, codec, offset, stored, decoded, digest))
    if cursor != size:
        _fail("index.trailingBytes", "payloads end at %d, file is %d bytes" % (cursor, size))

    # Decode, hash and range-check each tile before exposing it.
    zero_digests = {}
    if all(entry[4] == CODEC_ZERO for entry in entries):
        # All sparse: hash checks only; return a zero-filled buffer without a second copy.
        for i, entry in enumerate(entries):
            decoded, digest = entry[7], entry[8]
            if decoded not in zero_digests:
                zero_digests[decoded] = hashlib.sha256(bytes(decoded)).digest()
            if zero_digests[decoded] != digest:
                _fail("tile.sha256", "tile %d" % i)
        return {"width": width, "height": height, "manifest": manifest,
                "coverage": bytes(width * height * 4)}
    coverage = bytearray(width * height * 4)
    row_bytes = width * 4
    for i, (tx, ty, tw, th, codec, offset, stored, decoded, digest) in enumerate(entries):
        where = "tile %d" % i
        if codec == CODEC_ZERO:
            if decoded not in zero_digests:
                zero_digests[decoded] = hashlib.sha256(bytes(decoded)).digest()
            if zero_digests[decoded] != digest:
                _fail("tile.sha256", where)
            continue
        if codec == CODEC_RAW:
            tile = data[offset:offset + stored]
        else:
            tile = _inflate_exact(data[offset:offset + stored], decoded)
        if hashlib.sha256(tile).digest() != digest:
            _fail("tile.sha256", where)
        _check_values(tile, where)
        tile_row = tw * 4
        dest = (ty * TILE_SIDE) * row_bytes + tx * TILE_SIDE * 4
        for r in range(th):
            coverage[dest:dest + tile_row] = tile[r * tile_row:(r + 1) * tile_row]
            dest += row_bytes
    return {"width": width, "height": height, "manifest": manifest, "coverage": bytes(coverage)}


def main(argv):
    if len(argv) != 2:
        print("usage: pealpha_reader.py FILE", file=sys.stderr)
        return 2
    try:
        with open(argv[1], "rb") as handle:
            data = handle.read()
        result = read_pealpha(data)
    except ValueError as error:
        print("REJECT: %s" % error)
        return 1
    print("width %d" % result["width"])
    print("height %d" % result["height"])
    print("coverage_sha256 %s" % hashlib.sha256(result["coverage"]).hexdigest())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
