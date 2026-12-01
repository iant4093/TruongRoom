/// The bounded PEALPHA v1 reader (document 30; ADR-042; reimplemented in production from the
/// specification and the lab's bounded-decode procedure, not copied from the lab).
///
/// Order, all before any allocation that grows with the input or any inflation:
/// 1. the header: magic, version, flags, sizes, caps (each side 1…131072, area ≤ 2^28), tile
///    count, manifest length (≤1 MiB) and every offset, with checked 64-bit arithmetic, and the
///    exact file length;
/// 2. the manifest (strict JSON, closed keys, `coverageDimensions` equal to the header);
/// 3. **every** index entry: tile order, edge sizes, codec, reserved bytes, decoded length and
///    payload offsets that concatenate without gaps, overlaps or trailing bytes.
/// Then only the requested region's tiles are decoded, through one tile scratch buffer: raw is
/// read in place, zlib is inflated to exactly the declared size, each tile's SHA-256 is checked
/// before its values, and every value must be finite within [0, 1] (−0 allowed). The output
/// holds only the region. Every failure is a typed ``ParseFailure``; nothing is substituted.
public enum PEALPHAReader {
    public struct Structure: Sendable, Hashable {
        public let header: PEALPHAHeader
        public let manifest: PEALPHAManifest
        public let tiles: [PEALPHATile]
    }

    /// Decoded coverage of a region (row-major, `width × height`).
    public struct Coverage: Sendable, Hashable {
        public let originX: Int
        public let originY: Int
        public let width: Int
        public let height: Int
        public let values: [Float]
    }

    // MARK: Structure

    public static func structure(_ bytes: UnsafeRawBufferPointer) throws(ParseFailure) -> Structure {
        let header = try readHeader(bytes)
        let manifestBytes = Array(UnsafeRawBufferPointer(rebasing: bytes[PEALPHAFormat.headerBytes..<header.indexOffset]))
        let manifest = try PEALPHAManifest.parse(manifestBytes, width: header.width, height: header.height)
        let tiles = try readIndex(bytes, header)
        return Structure(header: header, manifest: manifest, tiles: tiles)
    }

    static func u16(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt16 {
        bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian
    }

    static func u32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian
    }

    static func u64(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt64 {
        bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian
    }

    static func readHeader(_ bytes: UnsafeRawBufferPointer) throws(ParseFailure) -> PEALPHAHeader {
        guard bytes.count >= PEALPHAFormat.headerBytes else { throw ParseFailure(.malformed, "shorter than the 64-byte header") }
        guard Array(bytes[0..<8]) == PEALPHAFormat.magic else { throw ParseFailure(.malformed, "not a PEALPHA file (magic)") }
        guard u16(bytes, 8) == PEALPHAFormat.containerVersion else { throw ParseFailure(.unsupported, "PEALPHA container version \(u16(bytes, 8))") }
        guard u16(bytes, 10) == 0 else { throw ParseFailure(.unsupported, "unknown PEALPHA flags") }
        guard u32(bytes, 12) == UInt32(PEALPHAFormat.headerBytes) else { throw ParseFailure(.malformed, "headerBytes is not 64") }
        let width = UInt64(u32(bytes, 16))
        let height = UInt64(u32(bytes, 20))
        guard (1...UInt64(PEALPHAFormat.maximumSide)).contains(width), (1...UInt64(PEALPHAFormat.maximumSide)).contains(height) else {
            throw ParseFailure(.limitExceeded, "image side outside 1...131072")
        }
        guard width * height <= UInt64(PEALPHAFormat.maximumPixels) else { throw ParseFailure(.limitExceeded, "image area over 268,435,456 pixels") }
        guard u16(bytes, 24) == UInt16(PEALPHAFormat.tileSide), u16(bytes, 26) == 1 else {
            throw ParseFailure(.unsupported, "tile side or channel count")
        }
        let across = (width + 255) / 256
        let down = (height + 255) / 256
        let tileCount = across * down
        guard UInt64(u32(bytes, 28)) == tileCount else { throw ParseFailure(.malformed, "tileCount differs from the image size") }
        let manifestLength = u64(bytes, 32)
        guard manifestLength <= UInt64(PEALPHAFormat.maximumManifestBytes) else { throw ParseFailure(.limitExceeded, "manifest over 1 MiB") }
        let indexOffset = u64(bytes, 40)
        let payloadOffset = u64(bytes, 48)
        let total = u64(bytes, 56)
        guard indexOffset == 64 + manifestLength else { throw ParseFailure(.malformed, "indexOffset is not 64 + manifest length") }
        // Every term is bounded above (manifest ≤ 2^20, tiles ≤ 2^13): no overflow possible.
        guard payloadOffset == indexOffset + 64 * tileCount else { throw ParseFailure(.malformed, "payloadOffset is not after the index") }
        guard total == UInt64(bytes.count) else { throw ParseFailure(.malformed, "totalFileBytes differs from the file length") }
        guard payloadOffset <= total else { throw ParseFailure(.malformed, "the index extends past the end of the file") }
        return PEALPHAHeader(
            width: Int(width), height: Int(height), tilesAcross: Int(across), tilesDown: Int(down), manifestByteCount: Int(manifestLength),
            indexOffset: Int(indexOffset), payloadOffset: Int(payloadOffset), totalFileBytes: Int(total)
        )
    }

    static func readIndex(_ bytes: UnsafeRawBufferPointer, _ header: PEALPHAHeader) throws(ParseFailure) -> [PEALPHATile] {
        var tiles: [PEALPHATile] = []
        tiles.reserveCapacity(header.tileCount)
        var position = UInt64(header.payloadOffset)
        let total = UInt64(header.totalFileBytes)
        for k in 0..<header.tileCount {
            let base = header.indexOffset + PEALPHAFormat.entryBytes * k
            let column = Int(u32(bytes, base))
            let row = Int(u32(bytes, base + 4))
            guard column == k % header.tilesAcross, row == k / header.tilesAcross else {
                throw ParseFailure(.malformed, "index entry \(k) is out of order or duplicated")
            }
            let width = Int(u16(bytes, base + 8))
            let height = Int(u16(bytes, base + 10))
            guard width == min(256, header.width - 256 * column), height == min(256, header.height - 256 * row) else {
                throw ParseFailure(.malformed, "index entry \(k) has wrong tile dimensions")
            }
            guard let codec = PEALPHAFormat.Codec(rawValue: bytes[base + 12]) else {
                throw ParseFailure(.unsupported, "index entry \(k) has an unknown codec")
            }
            guard bytes[base + 13] == 0, bytes[base + 14] == 0, bytes[base + 15] == 0 else {
                throw ParseFailure(.malformed, "index entry \(k) has non-zero reserved bytes")
            }
            let offset = u64(bytes, base + 16)
            let stored = UInt64(u32(bytes, base + 24))
            let decoded = UInt64(u32(bytes, base + 28))
            guard decoded == UInt64(width * height * 4) else { throw ParseFailure(.malformed, "index entry \(k) declares another decoded length") }
            switch codec {
            case .positiveZero:
                guard offset == 0, stored == 0 else { throw ParseFailure(.malformed, "sparse entry \(k) has a payload") }
            case .raw:
                guard offset == position, stored == decoded else { throw ParseFailure(.malformed, "raw entry \(k) offset or length") }
            case .zlib:
                guard offset == position, stored > 0, stored < decoded else {
                    throw ParseFailure(.malformed, "zlib entry \(k) offset or length")
                }
            }
            position += stored
            guard position <= total else { throw ParseFailure(.malformed, "payload \(k) extends past the end of the file") }
            let digest = Array(bytes[(base + 32)..<(base + 64)])
            tiles.append(PEALPHATile(
                column: column, row: row, width: width, height: height, codec: codec, payloadOffset: Int(offset),
                storedBytes: Int(stored), decodedBytes: Int(decoded), sha256: digest
            ))
        }
        guard position == total else { throw ParseFailure(.malformed, "bytes after the last payload") }
        return tiles
    }

    // MARK: Decode

    /// Decodes the whole image.
    public static func decode(_ bytes: UnsafeRawBufferPointer) throws(ParseFailure) -> Coverage {
        let parsed = try Self.structure(bytes)
        return try decode(bytes, parsed, x: 0, y: 0, width: parsed.header.width, height: parsed.header.height, keep: true)!
    }

    /// Decodes only the tiles that intersect the region (clipped to the image).
    public static func decodeRegion(_ bytes: UnsafeRawBufferPointer, x: Int, y: Int, width: Int, height: Int) throws(ParseFailure) -> Coverage {
        let parsed = try Self.structure(bytes)
        guard x >= 0, y >= 0, width >= 1, height >= 1, x < parsed.header.width, y < parsed.header.height else {
            throw ParseFailure(.malformed, "the region is outside the image")
        }
        let clippedWidth = min(width, parsed.header.width - x)
        let clippedHeight = min(height, parsed.header.height - y)
        return try decode(bytes, parsed, x: x, y: y, width: clippedWidth, height: clippedHeight, keep: true)!
    }

    /// Validates every tile (structure, inflation, hashes, values) with one scratch buffer and
    /// no output image: the artifact store's full check before promotion and on read.
    public static func verify(_ bytes: UnsafeRawBufferPointer) throws(ParseFailure) -> Structure {
        let parsed = try Self.structure(bytes)
        _ = try decode(bytes, parsed, x: 0, y: 0, width: parsed.header.width, height: parsed.header.height, keep: false)
        return parsed
    }

    public static func structure(_ bytes: [UInt8]) throws(ParseFailure) -> Structure {
        try withBytes(bytes) { (raw) throws(ParseFailure) in try structure(raw) }
    }

    public static func decode(_ bytes: [UInt8]) throws(ParseFailure) -> Coverage {
        try withBytes(bytes) { (raw) throws(ParseFailure) in try decode(raw) }
    }

    public static func decodeRegion(_ bytes: [UInt8], x: Int, y: Int, width: Int, height: Int) throws(ParseFailure) -> Coverage {
        try withBytes(bytes) { (raw) throws(ParseFailure) in try decodeRegion(raw, x: x, y: y, width: width, height: height) }
    }

    public static func verify(_ bytes: [UInt8]) throws(ParseFailure) -> Structure {
        try withBytes(bytes) { (raw) throws(ParseFailure) in try verify(raw) }
    }

    /// `withUnsafeBytes` without passing a typed-throwing closure through a rethrowing API.
    static func withBytes<T>(_ bytes: [UInt8], _ body: (UnsafeRawBufferPointer) throws(ParseFailure) -> T) throws(ParseFailure) -> T {
        var result: Result<T, ParseFailure>?
        bytes.withUnsafeBytes { raw in
            do {
                result = .success(try body(raw))
            } catch {
                result = .failure((error as Any) as? ParseFailure ?? ParseFailure(.malformed, "decode failed"))
            }
        }
        switch result {
        case .success(let value)?: return value
        case .failure(let failure)?: throw failure
        case nil: throw ParseFailure(.malformed, "decode failed")
        }
    }

    static func decode(
        _ bytes: UnsafeRawBufferPointer, _ structure: Structure, x: Int, y: Int, width: Int, height: Int, keep: Bool
    ) throws(ParseFailure) -> Coverage? {
        let side = PEALPHAFormat.tileSide
        var values = keep ? [Float](repeating: 0, count: width * height) : []
        var scratch = [UInt8](repeating: 0, count: PEALPHAFormat.maximumTileBytes)
        var zeroDigests: [Int: [UInt8]] = [:]
        let firstColumn = x / side
        let lastColumn = (x + width - 1) / side
        let firstRow = y / side
        let lastRow = (y + height - 1) / side
        for row in firstRow...lastRow {
            for column in firstColumn...lastColumn {
                let tile = structure.tiles[row * structure.header.tilesAcross + column]
                // The tile's decoded bytes: the file itself (raw), scratch (zlib) or zeros (sparse).
                var failure: ParseFailure?
                scratch.withUnsafeMutableBytes { scratchBuffer in
                    let decoded: UnsafeRawBufferPointer
                    switch tile.codec {
                    case .positiveZero:
                        let digest = zeroDigests[tile.decodedBytes] ?? {
                            let zeros = [UInt8](repeating: 0, count: tile.decodedBytes)
                            return ParserSHA256.digest(zeros)
                        }()
                        zeroDigests[tile.decodedBytes] = digest
                        if digest != tile.sha256 { failure = ParseFailure(.integrity, "sparse tile (\(column), \(row)) hash mismatch") }
                        return
                    case .raw:
                        decoded = UnsafeRawBufferPointer(rebasing: bytes[tile.payloadOffset..<(tile.payloadOffset + tile.storedBytes)])
                    case .zlib:
                        let output = UnsafeMutableRawBufferPointer(rebasing: scratchBuffer[0..<tile.decodedBytes])
                        do {
                            try BoundedZlib.inflate(
                                UnsafeRawBufferPointer(rebasing: bytes[tile.payloadOffset..<(tile.payloadOffset + tile.storedBytes)]), into: output
                            )
                        } catch {
                            failure = (error as Any) as? ParseFailure ?? ParseFailure(.malformed, "inflate failed")
                            return
                        }
                        decoded = UnsafeRawBufferPointer(output)
                    }
                    guard ParserSHA256.digest(decoded) == tile.sha256 else {
                        failure = ParseFailure(.integrity, "tile (\(column), \(row)) hash mismatch")
                        return
                    }
                    let count = tile.width * tile.height
                    for index in 0..<count where !PEALPHAFormat.isValidCoverage(bits: decoded.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self).littleEndian) {
                        failure = ParseFailure(.integrity, "tile (\(column), \(row)) has a value outside [0, 1] or not finite")
                        return
                    }
                    guard keep else { return }
                    // Copy the intersection of this tile and the region.
                    let tileX = column * side
                    let tileY = row * side
                    let startX = max(x, tileX)
                    let endX = min(x + width, tileX + tile.width)
                    let startY = max(y, tileY)
                    let endY = min(y + height, tileY + tile.height)
                    guard startX < endX, startY < endY else { return }
                    values.withUnsafeMutableBufferPointer { output in
                        for pixelY in startY..<endY {
                            let source = ((pixelY - tileY) * tile.width + (startX - tileX)) * 4
                            let target = (pixelY - y) * width + (startX - x)
                            for offset in 0..<(endX - startX) {
                                let bits = decoded.loadUnaligned(fromByteOffset: source + offset * 4, as: UInt32.self).littleEndian
                                output[target + offset] = Float(bitPattern: bits)
                            }
                        }
                    }
                }
                if let failure { throw failure }
            }
        }
        if !keep {
            // `verify` checks every tile: the loops above covered the whole image.
            return nil
        }
        return Coverage(originX: x, originY: y, width: width, height: height, values: values)
    }
}
