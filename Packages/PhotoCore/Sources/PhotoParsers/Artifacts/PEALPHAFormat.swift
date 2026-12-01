/// PEALPHA v1, the accepted-mask artifact container (document 30 "Alpha artifact: PEALPHA v1";
/// ADR-042). Little-endian integers and IEEE 754 binary32 coverage, one channel, 256×256
/// tiles in row-major order, a 64-byte header, a UTF-8 JSON manifest, one 64-byte index entry
/// per tile (sorted by y then x) and the concatenated non-sparse payloads:
///
/// ```text
/// header 64 B | manifest (≤1 MiB) | index 64 B × tileCount | payloads (raw or zlib), no gaps
/// ```
///
/// Coverage must be finite within [0, 1]; −0 is preserved as bytes (it is not a sparse
/// positive-zero tile). A sparse tile (codec 0) stands for all positive zeros and carries the
/// SHA-256 of those zero bytes. Corrupt input is a typed failure, never a substitute mask.
public enum PEALPHAFormat {
    public static let magic: [UInt8] = Array("PEALPHA".utf8) + [0]
    public static let formatID = "pealpha"
    public static let containerVersion: UInt16 = 1
    public static let headerBytes = 64
    public static let entryBytes = 64
    public static let tileSide = 256
    public static let maximumSide = 131_072
    public static let maximumPixels = 268_435_456
    public static let maximumManifestBytes = 1 << 20
    public static let maximumTileBytes = 256 * 256 * 4

    public enum Codec: UInt8, Sendable, Hashable {
        case positiveZero = 0
        case raw = 1
        case zlib = 2
    }

    /// The only coverage values allowed: finite in [0, 1], −0 included (bit-pattern test).
    @inline(__always) public static func isValidCoverage(bits: UInt32) -> Bool {
        bits <= 0x3F80_0000 || bits == 0x8000_0000
    }
}

public struct PEALPHAHeader: Sendable, Hashable {
    public let width: Int
    public let height: Int
    public let tilesAcross: Int
    public let tilesDown: Int
    public let manifestByteCount: Int
    public let indexOffset: Int
    public let payloadOffset: Int
    public let totalFileBytes: Int

    public var tileCount: Int { tilesAcross * tilesDown }
}

public struct PEALPHATile: Sendable, Hashable {
    public let column: Int
    public let row: Int
    public let width: Int
    public let height: Int
    public let codec: PEALPHAFormat.Codec
    public let payloadOffset: Int
    public let storedBytes: Int
    public let decodedBytes: Int
    public let sha256: [UInt8]
}

/// What a mask means, stored inside the file (document 30 manifest; ADR-042 item 4;
/// orchestrator rulings 2026-10-01). All nine keys are required and no other key is allowed:
/// `coordinateVersion` (1), `coverageDimensions`, `sourceAssetID`, `sourceDimensions`,
/// `producer{id,version}`, `dependencyHash`, `selectedInstances` (an array of instance
/// indices), `coverageToOrientedSource{direction,matrix,units}` and `normalization{id,version}`
/// from the registry (only clamp-unit v1). No file names or paths, no executable code, no
/// second copy of pixels.
public struct PEALPHAManifest: Sendable, Hashable {
    public static let coordinateVersion = 1

    public var coverageWidth: Int
    public var coverageHeight: Int
    /// Lowercase hyphenated UUID of the source asset.
    public var sourceAssetID: String
    /// Oriented source size in pixels.
    public var sourceWidth: Int
    public var sourceHeight: Int
    /// Model/provider identity, e.g. ("apple.vision.foregroundInstanceMask", "Version 27.0.1 (Build 26A434)").
    public var producerID: String
    public var producerVersion: String
    /// Lowercase 64-digit SHA-256 of what the mask depends on (source, recipe, model).
    public var dependencyHash: String
    /// The producer's instance indices that the coverage combines (empty: no instance found).
    public var selectedInstances: [Int]
    /// Row-major 3×3 matrix mapping coverage pixels to oriented source pixels.
    public var coverageToOrientedSource: [Double]
    /// The producer's versioned normalization into [0, 1] (ADR-042 item 4).
    public var normalization: CoverageNormalization

    public init(
        coverageWidth: Int, coverageHeight: Int, sourceAssetID: String, sourceWidth: Int, sourceHeight: Int, producerID: String,
        producerVersion: String, dependencyHash: String, selectedInstances: [Int], coverageToOrientedSource: [Double],
        normalization: CoverageNormalization
    ) {
        self.coverageWidth = coverageWidth
        self.coverageHeight = coverageHeight
        self.sourceAssetID = sourceAssetID
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.producerID = producerID
        self.producerVersion = producerVersion
        self.dependencyHash = dependencyHash
        self.selectedInstances = selectedInstances
        self.coverageToOrientedSource = coverageToOrientedSource
        self.normalization = normalization
    }

    /// The scale transform from a `coverage` grid to an oriented `source` of another size.
    public static func scale(coverageWidth: Int, coverageHeight: Int, sourceWidth: Int, sourceHeight: Int) -> [Double] {
        [Double(sourceWidth) / Double(coverageWidth), 0, 0, 0, Double(sourceHeight) / Double(coverageHeight), 0, 0, 0, 1]
    }

    static let keys: Set<String> = [
        "coordinateVersion", "coverageDimensions", "coverageToOrientedSource", "dependencyHash", "normalization", "producer",
        "selectedInstances", "sourceAssetID", "sourceDimensions",
    ]

    /// Strict parse (exactly the nine keys, typed values) of manifest bytes for a `width`×`height` file.
    public static func parse(_ bytes: [UInt8], width: Int, height: Int) throws(ParseFailure) -> PEALPHAManifest {
        let limits = StrictJSONLimits(maximumBytes: PEALPHAFormat.maximumManifestBytes, maximumDepth: 8, maximumValues: 4096)
        guard case .object(let root) = try StrictJSON.parse(bytes, limits: limits) else {
            throw ParseFailure(.malformed, "the PEALPHA manifest is not a JSON object")
        }
        // Keys are compared as ASCII bytes (Swift String equality is canonical equivalence).
        guard let keys = asciiKeys(root), keys == Self.keys else {
            throw ParseFailure(.malformed, "the PEALPHA manifest does not have exactly the nine required keys")
        }
        guard try integer(root["coordinateVersion"]) == coordinateVersion else {
            throw ParseFailure(.unsupported, "coordinateVersion is not 1")
        }
        let dimensions = try pair(root["coverageDimensions"])
        guard dimensions == (width, height) else { throw ParseFailure(.integrity, "manifest coverageDimensions differ from the header") }
        guard case .string(let assetID) = root["sourceAssetID"], RecipeDecoder.isLowercaseUUID(assetID) else {
            throw ParseFailure(.malformed, "manifest sourceAssetID is not a lowercase UUID")
        }
        let source = try pair(root["sourceDimensions"])
        guard case .object(let producer) = root["producer"], asciiKeys(producer) == ["id", "version"],
              case .string(let producerID) = producer["id"], RecipeDecoder.isToken(producerID),
              case .string(let producerVersion) = producer["version"], !producerVersion.isEmpty, producerVersion.utf8.count <= 128
        else { throw ParseFailure(.malformed, "manifest producer is not {id, version}") }
        guard case .string(let dependencyHash) = root["dependencyHash"], dependencyHash.utf8.count == 64,
              dependencyHash.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        else { throw ParseFailure(.malformed, "manifest dependencyHash is not 64 lowercase hex digits") }
        guard case .array(let instanceValues) = root["selectedInstances"], instanceValues.count <= 1024 else {
            throw ParseFailure(.malformed, "manifest selectedInstances is not a list of at most 1024 indices")
        }
        var instances: [Int] = []
        for element in instanceValues {
            let index = try integer(element)
            guard index >= 0, index <= 1_000_000 else { throw ParseFailure(.malformed, "manifest instance index out of range") }
            instances.append(index)
        }
        guard case .object(let transform) = root["coverageToOrientedSource"], asciiKeys(transform) == ["direction", "matrix", "units"],
              transform["direction"] == .string("coverageToOrientedSource"), transform["units"] == .string("pixels"),
              case .array(let elements) = transform["matrix"], elements.count == 9
        else { throw ParseFailure(.malformed, "manifest coverageToOrientedSource is not a 3×3 pixel transform") }
        var matrix: [Double] = []
        for element in elements {
            guard case .number(let number) = element else { throw ParseFailure(.malformed, "manifest transform entry is not a number") }
            matrix.append(number.value)
        }
        guard case .object(let normalizationObject) = root["normalization"], asciiKeys(normalizationObject) == ["id", "version"],
              case .string(let normalizationID) = normalizationObject["id"]
        else { throw ParseFailure(.malformed, "manifest normalization is not {id, version}") }
        let normalizationVersion = try integer(normalizationObject["version"])
        guard let normalization = CoverageNormalization(id: normalizationID, version: normalizationVersion) else {
            throw ParseFailure(.unsupported, "manifest normalization is not a registered one (clamp-unit v1)")
        }
        return PEALPHAManifest(
            coverageWidth: width, coverageHeight: height, sourceAssetID: assetID, sourceWidth: source.0, sourceHeight: source.1,
            producerID: producerID, producerVersion: producerVersion, dependencyHash: dependencyHash, selectedInstances: instances,
            coverageToOrientedSource: matrix, normalization: normalization
        )
    }

    static func asciiKeys(_ object: StrictJSONObject) -> Set<String>? {
        guard object.keys.allSatisfy({ $0.utf8.allSatisfy { $0 < 0x80 } }) else { return nil }
        return Set(object.keys)
    }

    static func integer(_ value: StrictJSONValue?) throws(ParseFailure) -> Int {
        guard case .number(let number) = value, let integer = number.int64, integer >= Int64(Int.min), integer <= Int64(Int.max) else {
            throw ParseFailure(.malformed, "a manifest integer is not an integer")
        }
        return Int(integer)
    }

    static func pair(_ value: StrictJSONValue?) throws(ParseFailure) -> (Int, Int) {
        guard case .array(let elements) = value, elements.count == 2 else {
            throw ParseFailure(.malformed, "a manifest dimension pair is not [width, height]")
        }
        let first = try integer(elements[0])
        let second = try integer(elements[1])
        guard (1...PEALPHAFormat.maximumSide).contains(first), (1...PEALPHAFormat.maximumSide).contains(second) else {
            throw ParseFailure(.malformed, "a manifest dimension is outside 1...131072")
        }
        return (first, second)
    }

    /// Sorted-key compact UTF-8 JSON (deterministic; the writer stores exactly these bytes).
    public func encoded() throws(ParseFailure) -> [UInt8] {
        guard coverageToOrientedSource.count == 9, coverageToOrientedSource.allSatisfy(\.isFinite) else {
            throw ParseFailure(.malformed, "the coverage transform must be 9 finite numbers")
        }
        let numbers = coverageToOrientedSource.map { $0 == $0.rounded() && abs($0) < 1e15 ? String(Int64($0)) : "\($0)" }
        let members: [(String, String)] = [
            ("coordinateVersion", String(Self.coordinateVersion)),
            ("coverageDimensions", "[\(coverageWidth),\(coverageHeight)]"),
            ("coverageToOrientedSource",
             "{\"direction\":\"coverageToOrientedSource\",\"matrix\":[\(numbers.joined(separator: ","))],\"units\":\"pixels\"}"),
            ("dependencyHash", Self.quoted(dependencyHash)),
            ("normalization", "{\"id\":\(Self.quoted(normalization.id)),\"version\":\(normalization.version)}"),
            ("producer", "{\"id\":\(Self.quoted(producerID)),\"version\":\(Self.quoted(producerVersion))}"),
            ("selectedInstances", "[\(selectedInstances.map(String.init).joined(separator: ","))]"),
            ("sourceAssetID", Self.quoted(sourceAssetID)),
            ("sourceDimensions", "[\(sourceWidth),\(sourceHeight)]"),
        ]
        let text = "{" + members.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}"
        let bytes = Array(text.utf8)
        // The writer's own output must pass the strict reader (self-consistency).
        guard try Self.parse(bytes, width: coverageWidth, height: coverageHeight) == self else {
            throw ParseFailure(.malformed, "the manifest does not survive a strict parse")
        }
        return bytes
    }

    /// JSON string literal for printable ASCII text (identifiers, versions, hashes).
    static func quoted(_ text: String) -> String {
        var output = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case _ where scalar.value < 0x20 || scalar.value > 0x7E:
                // Outside printable ASCII: \uXXXX (surrogate pairs for the astral planes).
                var units: [UInt16] = []
                units.append(contentsOf: String(scalar).utf16)
                for unit in units {
                    let hex = String(unit, radix: 16)
                    output += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                }
            default: output.unicodeScalars.append(scalar)
            }
        }
        return output + "\""
    }
}
