/// The PEALPHA v1 encoder (document 30; ADR-042). Deterministic: the same coverage and
/// manifest always give the same bytes (so the same SHA-256 catalog identity).
///
/// - Coverage must already be finite within [0, 1] (−0 allowed). The writer refuses anything
///   else instead of clamping: producers normalize explicitly and record the normalization in
///   the manifest (ADR-042 item 4).
/// - Sparse codec 0 only when every byte of the tile is zero (so −0 tiles are stored).
/// - zlib level 6 only when strictly smaller than raw, otherwise raw.
public enum PEALPHAWriter {
    public static func encode(_ values: [Float], width: Int, height: Int, manifest: PEALPHAManifest) throws(ParseFailure) -> [UInt8] {
        var result: Result<[UInt8], ParseFailure>?
        values.withUnsafeBufferPointer { buffer in
            do {
                result = .success(try encode(buffer, width: width, height: height, manifest: manifest))
            } catch {
                result = .failure((error as Any) as? ParseFailure ?? ParseFailure(.malformed, "encode failed"))
            }
        }
        switch result {
        case .success(let bytes)?: return bytes
        case .failure(let failure)?: throw failure
        case nil: throw ParseFailure(.malformed, "encode failed")
        }
    }

    public static func encode(
        _ values: UnsafeBufferPointer<Float>, width: Int, height: Int, manifest: PEALPHAManifest
    ) throws(ParseFailure) -> [UInt8] {
        guard (1...PEALPHAFormat.maximumSide).contains(width), (1...PEALPHAFormat.maximumSide).contains(height) else {
            throw ParseFailure(.limitExceeded, "image side outside 1...131072")
        }
        guard width * height <= PEALPHAFormat.maximumPixels else { throw ParseFailure(.limitExceeded, "image area over 268,435,456 pixels") }
        guard values.count == width * height else { throw ParseFailure(.malformed, "\(values.count) values for a \(width)×\(height) mask") }
        guard manifest.coverageWidth == width, manifest.coverageHeight == height else {
            throw ParseFailure(.malformed, "manifest coverageDimensions differ from the mask")
        }
        for index in 0..<values.count where !PEALPHAFormat.isValidCoverage(bits: values[index].bitPattern) {
            throw ParseFailure(.malformed, "coverage at pixel \(index) is not finite within [0, 1]; normalize before encoding")
        }
        let manifestBytes = try manifest.encoded()
        let side = PEALPHAFormat.tileSide
        let across = (width + side - 1) / side
        let down = (height + side - 1) / side
        let tileCount = across * down
        let indexOffset = PEALPHAFormat.headerBytes + manifestBytes.count
        let payloadOffset = indexOffset + PEALPHAFormat.entryBytes * tileCount

        var index: [UInt8] = []
        index.reserveCapacity(PEALPHAFormat.entryBytes * tileCount)
        var payloads: [UInt8] = []
        var tile = [UInt8](repeating: 0, count: PEALPHAFormat.maximumTileBytes)
        var zeroDigests: [Int: [UInt8]] = [:]
        for row in 0..<down {
            for column in 0..<across {
                let tileWidth = min(side, width - column * side)
                let tileHeight = min(side, height - row * side)
                let decodedBytes = tileWidth * tileHeight * 4
                var allZero = true
                for y in 0..<tileHeight {
                    let source = (row * side + y) * width + column * side
                    for x in 0..<tileWidth {
                        let bits = values[source + x].bitPattern
                        if bits != 0 { allZero = false }
                        let target = (y * tileWidth + x) * 4
                        tile[target] = UInt8(truncatingIfNeeded: bits)
                        tile[target + 1] = UInt8(truncatingIfNeeded: bits >> 8)
                        tile[target + 2] = UInt8(truncatingIfNeeded: bits >> 16)
                        tile[target + 3] = UInt8(truncatingIfNeeded: bits >> 24)
                    }
                }
                let raw = Array(tile[0..<decodedBytes])
                let codec: PEALPHAFormat.Codec
                let digest: [UInt8]
                var stored: [UInt8] = []
                if allZero {
                    codec = .positiveZero
                    digest = zeroDigests[decodedBytes] ?? ParserSHA256.digest(raw)
                    zeroDigests[decodedBytes] = digest
                } else {
                    digest = ParserSHA256.digest(raw)
                    let compressed = try BoundedZlib.deflate(raw, level: 6)
                    if compressed.count < raw.count {
                        codec = .zlib
                        stored = compressed
                    } else {
                        codec = .raw
                        stored = raw
                    }
                }
                let offset = codec == .positiveZero ? 0 : UInt64(payloadOffset + payloads.count)
                append(&index, UInt32(column))
                append(&index, UInt32(row))
                append(&index, UInt16(tileWidth))
                append(&index, UInt16(tileHeight))
                index += [codec.rawValue, 0, 0, 0]
                append(&index, offset)
                append(&index, UInt32(stored.count))
                append(&index, UInt32(decodedBytes))
                index += digest
                payloads += stored
            }
        }

        let total = payloadOffset + payloads.count
        var file: [UInt8] = []
        file.reserveCapacity(total)
        file += PEALPHAFormat.magic
        append(&file, PEALPHAFormat.containerVersion)
        append(&file, UInt16(0))
        append(&file, UInt32(PEALPHAFormat.headerBytes))
        append(&file, UInt32(width))
        append(&file, UInt32(height))
        append(&file, UInt16(side))
        append(&file, UInt16(1))
        append(&file, UInt32(tileCount))
        append(&file, UInt64(manifestBytes.count))
        append(&file, UInt64(indexOffset))
        append(&file, UInt64(payloadOffset))
        append(&file, UInt64(total))
        file += manifestBytes
        file += index
        file += payloads
        return file
    }

    static func append<T: FixedWidthInteger>(_ bytes: inout [UInt8], _ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { bytes += $0 }
    }
}
