import Foundation

/// A bounded reader of Adobe Lens Correction Profile (LCP) files for **user-imported,
/// local-only** profiles (ADR-031 item 5, ADR-054 items 4 and 9). Nothing here bundles, ships
/// or commits Adobe data; the tests use project-made synthetic files.
///
/// Format source: Adobe, "Adobe Camera Model", Technical Report v1.0 (January 2010), the public
/// Lens Profile Creator documentation: an XMP packet whose `photoshop:CameraProfiles` is an
/// `rdf:Seq` of sub-profiles (one per focal length, aperture and focus distance), each with a
/// rectilinear (`PerspectiveModel`) or fisheye model, optional chromatic models and an optional
/// vignette model. Facts used here:
/// - `ApertureValue` is **APEX**: f-number = 2^(Av/2);
/// - `FocusDistance` is in metres;
/// - `FocalLengthX/Y` and `ImageX/YCenter` are normalized by the longer image side (the
///   image-centre axis convention is unverified, C17-4, and is not used in S17a);
/// - `ScaleFactor` is required for the red/green and blue/green models.
///
/// Three serializations are accepted (they occur in the wild): properties as child elements
/// (`rdf:parseType="Resource"`), as attributes on an `rdf:Description` child, or as attributes
/// directly on the element. Unknown `stCamera` properties are ignored (profiles carry
/// creator-specific extras); a duplicated property is rejected.
///
/// Bounds: ``BoundedXMLReader`` (≤8 MiB, depth ≤32, no DOCTYPE or entities), ≤500
/// sub-profiles, strings ≤512 bytes, strict finite decimals within declared ranges. A file is
/// all or nothing. The parse runs inside ``withParsePool(_:)``.
public struct LCPLimits: Sendable, Hashable {
    public var xml = BoundedXMLLimits(
        maximumBytes: 8 << 20, maximumDepth: 32, maximumElements: 100_000, maximumTextBytes: 4 << 20,
        maximumAttributesPerElement: 64, maximumAttributeValueBytes: 4096, maximumNameBytes: 128
    )
    public var maximumSubProfiles = 500
    public var maximumStringBytes = 512

    public init() {}

    public static let standard = LCPLimits()
}

public enum LCPGeometryKind: String, Sendable, Hashable {
    case rectilinear, fisheye
}

/// One model descriptor of a sub-profile (geometry, chromatic or vignette).
public struct LCPModel: Sendable, Hashable {
    public var version: Int?
    /// Focal length in units of the longer image side; nil when the file omits it.
    public var focalLengthX: Double?
    public var focalLengthY: Double?
    public var imageXCenter = 0.5
    public var imageYCenter = 0.5
    public var scaleFactor = 1.0
    /// k1, k2, k3 (a fisheye model uses k1 and k2).
    public var radial: [Double] = [0, 0, 0]
    /// k4, k5.
    public var tangential: [Double] = [0, 0]
    /// alpha1, alpha2, alpha3 (vignette models only).
    public var vignette: [Double] = [0, 0, 0]
    public var residualMeanError: Double?

    public init() {}
}

/// A recorded deviation of one sub-profile from the documented required fields. The reader
/// reports these instead of repairing them.
public enum LCPIssue: String, Sendable, Hashable, CaseIterable {
    case missingCameraPrettyName
    case missingLensPrettyName
    /// Without a focal length the sub-profile cannot be selected.
    case missingFocalLength
    /// Without an aperture or focus distance the vignette model cannot be selected.
    case missingApertureValue
    case missingFocusDistance
    case missingCameraRawProfile
    /// Fewer than the three chromatic models: no lateral chromatic aberration use.
    case incompleteChromaticModels
}

public struct LCPSubProfile: Sendable, Hashable {
    public var make = ""
    public var model: String?
    public var uniqueCameraModel: String?
    public var cameraPrettyName: String?
    public var lens: String?
    public var lensInfo: String?
    public var lensID: String?
    public var lensPrettyName: String?
    public var imageWidth: Double?
    public var imageLength: Double?
    /// Millimetres.
    public var focalLength: Double?
    /// APEX aperture value as stored.
    public var apertureValueAPEX: Double?
    public var cameraRawProfile: Bool?
    /// Metres.
    public var focusDistance: Double?
    public var sensorFormatFactor: Double?
    public var geometryKind: LCPGeometryKind?
    public var geometry: LCPModel?
    public var chromaticGreen: LCPModel?
    public var chromaticRedGreen: LCPModel?
    public var chromaticBlueGreen: LCPModel?
    public var vignette: LCPModel?
    public var issues: [LCPIssue] = []

    public init() {}

    /// f-number from the APEX value: N = 2^(Av/2).
    public var fNumber: Double? { apertureValueAPEX.map { pow(2, $0 / 2) } }
    public var usableForDistortion: Bool { focalLength != nil && geometry != nil }
    public var usableForVignetting: Bool {
        focalLength != nil && apertureValueAPEX != nil && focusDistance != nil && vignette != nil
    }
    public var usableForChromaticAberration: Bool {
        focalLength != nil && chromaticGreen != nil && chromaticRedGreen != nil && chromaticBlueGreen != nil
    }
}

public struct LCPProfile: Sendable, Hashable {
    public var subProfiles: [LCPSubProfile] = []
    public var geometryKind: LCPGeometryKind?

    public init() {}

    /// The lens name used for identity: `Lens` when it is not empty, else `LensPrettyName`.
    public var lensName: String { Self.firstName(subProfiles.first?.lens, subProfiles.first?.lensPrettyName) }
    /// The name shown to the user: `LensPrettyName` when it is not empty, else `Lens`.
    public var displayLensName: String { Self.firstName(subProfiles.first?.lensPrettyName, subProfiles.first?.lens) }

    private static func firstName(_ first: String?, _ second: String?) -> String {
        if let first, !first.isEmpty { return first }
        return second ?? ""
    }
    public var cameraMake: String { subProfiles.first?.make ?? "" }
    public var cameraModel: String? { subProfiles.first?.model }
    public var isCameraRawProfile: Bool? { subProfiles.first?.cameraRawProfile }
    /// The calibration frame of the first sub-profile that records one.
    public var calibrationImageSize: (width: Int, height: Int)? {
        for sub in subProfiles {
            if let width = sub.imageWidth, let height = sub.imageLength { return (Int(width), Int(height)) }
        }
        return nil
    }
    public var sensorFormatFactor: Double? { subProfiles.lazy.compactMap(\.sensorFormatFactor).first }
    public var focalLengths: [Double] { Array(Set(subProfiles.compactMap(\.focalLength))).sorted() }
    public var fNumbers: [Double] { Array(Set(subProfiles.compactMap(\.fNumber))).sorted() }
    public var focusDistances: [Double] { Array(Set(subProfiles.compactMap(\.focusDistance))).sorted() }
    public var hasDistortion: Bool { subProfiles.contains(where: \.usableForDistortion) }
    public var hasVignetting: Bool { subProfiles.contains(where: \.usableForVignetting) }
    public var hasChromaticAberration: Bool { subProfiles.contains(where: \.usableForChromaticAberration) }
}

public enum LCPReader {
    public static let cameraNamespace = "http://ns.adobe.com/photoshop/1.0/camera-profile"
    public static let rdfNamespace = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    public static let photoshopNamespace = "http://ns.adobe.com/photoshop/1.0/"
    public static let metaNamespace = "adobe:ns:meta/"

    public static func parse(_ bytes: [UInt8], limits: LCPLimits = .standard) throws(ParseFailure) -> LCPProfile {
        try withParsePool { () throws(ParseFailure) -> LCPProfile in
            let root = try BoundedXMLReader.parse(bytes, limits: limits.xml, doctype: .forbidden)
            return try profile(from: root, limits: limits)
        }
    }

    public static func parse(_ data: Data, limits: LCPLimits = .standard) throws(ParseFailure) -> LCPProfile {
        guard data.count <= limits.xml.maximumBytes else {
            throw ParseFailure(.limitExceeded, "input is \(data.count) bytes; at most \(limits.xml.maximumBytes) allowed")
        }
        return try parse([UInt8](data), limits: limits)
    }

    // MARK: Document

    static func profile(from document: BoundedXMLElement, limits: LCPLimits) throws(ParseFailure) -> LCPProfile {
        var root = document
        if root.namespace == metaNamespace, root.name == "xmpmeta" {
            let inner = root.children(named: "RDF", namespace: rdfNamespace)
            guard inner.count == 1 else { throw ParseFailure(.malformed, "lcp: missing rdf:RDF") }
            root = inner[0]
        }
        guard root.namespace == rdfNamespace, root.name == "RDF" else {
            throw ParseFailure(.malformed, "lcp: the root element is not an XMP packet")
        }
        var sequences: [BoundedXMLElement] = []
        for description in root.children(named: "Description", namespace: rdfNamespace) {
            for profiles in description.children(named: "CameraProfiles", namespace: photoshopNamespace) {
                let sequence = profiles.children(named: "Seq", namespace: rdfNamespace)
                guard sequence.count == 1 else { throw ParseFailure(.malformed, "lcp: missing CameraProfiles/rdf:Seq") }
                sequences.append(sequence[0])
            }
        }
        guard !sequences.isEmpty else { throw ParseFailure(.malformed, "lcp: missing photoshop:CameraProfiles") }
        guard sequences.count == 1 else { throw ParseFailure(.malformed, "lcp: duplicate photoshop:CameraProfiles") }

        var profile = LCPProfile()
        for item in sequences[0].children {
            guard item.namespace == rdfNamespace, item.name == "li" else {
                throw ParseFailure(.malformed, "lcp: unexpected element in rdf:Seq")
            }
            guard profile.subProfiles.count < limits.maximumSubProfiles else {
                throw ParseFailure(.limitExceeded, "lcp: more than \(limits.maximumSubProfiles) sub-profiles")
            }
            profile.subProfiles.append(try subProfile(item, limits))
        }
        guard let first = profile.subProfiles.first else { throw ParseFailure(.malformed, "lcp: no sub-profile") }
        // One file describes one camera body and lens, with one geometry type.
        for sub in profile.subProfiles {
            guard sub.make == first.make, sub.model == first.model, sub.lens == first.lens, sub.lensPrettyName == first.lensPrettyName else {
                throw ParseFailure(.malformed, "lcp: sub-profiles for different cameras or lenses")
            }
            guard sub.cameraRawProfile == first.cameraRawProfile else {
                throw ParseFailure(.malformed, "lcp: mixed raw and non-raw sub-profiles")
            }
            if let kind = sub.geometryKind {
                guard profile.geometryKind == nil || profile.geometryKind == kind else {
                    throw ParseFailure(.malformed, "lcp: mixed rectilinear and fisheye sub-profiles")
                }
                profile.geometryKind = kind
            }
        }
        return profile
    }

    // MARK: Properties in the three serializations

    private static let modelNames: Set<String> = [
        "PerspectiveModel", "FisheyeModel", "ChromaticGreenModel", "ChromaticRedGreenModel", "ChromaticBlueGreenModel", "VignetteModel",
    ]

    struct Properties {
        var values: [String: String] = [:]
        var models: [String: BoundedXMLElement] = [:]
    }

    static func collect(_ element: BoundedXMLElement, _ limits: LCPLimits) throws(ParseFailure) -> Properties {
        var properties = Properties()
        let descriptions = element.children(named: "Description", namespace: rdfNamespace)
        guard descriptions.count <= 1 else { throw ParseFailure(.malformed, "lcp: duplicate rdf:Description") }
        for source in [element] + descriptions {
            for attribute in source.attributes where attribute.namespace == cameraNamespace {
                guard properties.values[attribute.name] == nil else { throw ParseFailure(.malformed, "lcp: duplicate property") }
                guard attribute.value.utf8.count <= limits.maximumStringBytes else {
                    throw ParseFailure(.limitExceeded, "lcp: a string longer than \(limits.maximumStringBytes) bytes")
                }
                properties.values[attribute.name] = attribute.value
            }
            for child in source.children where child.namespace == cameraNamespace {
                if modelNames.contains(child.name) {
                    guard properties.models[child.name] == nil else { throw ParseFailure(.malformed, "lcp: duplicate model") }
                    properties.models[child.name] = child
                } else if child.children.isEmpty {
                    guard properties.values[child.name] == nil else { throw ParseFailure(.malformed, "lcp: duplicate property") }
                    let text = child.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard text.utf8.count <= limits.maximumStringBytes else {
                        throw ParseFailure(.limitExceeded, "lcp: a string longer than \(limits.maximumStringBytes) bytes")
                    }
                    properties.values[child.name] = text
                }
                // Any other structured stCamera property is unknown to this reader and ignored.
            }
        }
        return properties
    }

    private static func number(_ properties: Properties, _ key: String, _ range: ClosedRange<Double>) throws(ParseFailure) -> Double? {
        guard let text = properties.values[key] else { return nil }
        guard let value = LensNumber.parse(text) else { throw ParseFailure(.malformed, "lcp: bad number in \(key)") }
        guard range.contains(value) else { throw ParseFailure(.malformed, "lcp: \(key) is out of range") }
        return value
    }

    // MARK: Sub-profile

    /// Radial and vignette coefficients multiply powers of the radius normalised by the model's focal length, so a long
    /// lens (focal length many times the image size) has large coefficients: Adobe's own Camera Raw profiles reach about
    /// 1.2e12 (observed 2026-11-23 on the installed DNG Converter profiles; 478 of 3,652 files exceed 1e6, among them
    /// Canon's RF-S 18-150 and RF 100-400). The bound only refuses absurd values.
    private static let coefficientRange: ClosedRange<Double> = -1e15...1e15

    static func subProfile(_ item: BoundedXMLElement, _ limits: LCPLimits) throws(ParseFailure) -> LCPSubProfile {
        let properties = try collect(item, limits)
        var sub = LCPSubProfile()
        guard let make = properties.values["Make"], !make.isEmpty else { throw ParseFailure(.malformed, "lcp: missing Make") }
        sub.make = make
        sub.model = properties.values["Model"]
        sub.uniqueCameraModel = properties.values["UniqueCameraModel"]
        sub.cameraPrettyName = properties.values["CameraPrettyName"]
        sub.lens = properties.values["Lens"]
        sub.lensInfo = properties.values["LensInfo"]
        sub.lensID = properties.values["LensID"]
        sub.lensPrettyName = properties.values["LensPrettyName"]
        guard !(sub.lens ?? "").isEmpty || !(sub.lensPrettyName ?? "").isEmpty else {
            throw ParseFailure(.malformed, "lcp: missing Lens and LensPrettyName")
        }
        sub.imageWidth = try number(properties, "ImageWidth", 1...1_000_000)
        sub.imageLength = try number(properties, "ImageLength", 1...1_000_000)
        sub.focalLength = try number(properties, "FocalLength", 0.01...100_000)
        sub.apertureValueAPEX = try number(properties, "ApertureValue", -2...20)
        // Profile creators write very large values for "infinity"; the unit is metres.
        sub.focusDistance = try number(properties, "FocusDistance", 0...1e15)
        sub.sensorFormatFactor = try number(properties, "SensorFormatFactor", 0.01...100)
        if let raw = properties.values["CameraRawProfile"] {
            switch raw.lowercased() {
            case "true": sub.cameraRawProfile = true
            case "false": sub.cameraRawProfile = false
            default: throw ParseFailure(.malformed, "lcp: CameraRawProfile is not True or False")
            }
        }

        let perspective = properties.models["PerspectiveModel"]
        let fisheye = properties.models["FisheyeModel"]
        guard perspective == nil || fisheye == nil else {
            throw ParseFailure(.malformed, "lcp: both PerspectiveModel and FisheyeModel in one sub-profile")
        }
        var chromaticCount = 0
        if let geometry = perspective ?? fisheye {
            let kind: LCPGeometryKind = perspective != nil ? .rectilinear : .fisheye
            let inner = try collect(geometry, limits)
            sub.geometryKind = kind
            sub.geometry = try geometryModel(inner, kind: kind, requireK1: true, requireScale: false)
            if let element = inner.models["ChromaticGreenModel"] {
                sub.chromaticGreen = try geometryModel(try collect(element, limits), kind: kind, requireK1: true, requireScale: false)
                chromaticCount += 1
            }
            if let element = inner.models["ChromaticRedGreenModel"] {
                sub.chromaticRedGreen = try geometryModel(try collect(element, limits), kind: .rectilinear, requireK1: false, requireScale: true)
                chromaticCount += 1
            }
            if let element = inner.models["ChromaticBlueGreenModel"] {
                sub.chromaticBlueGreen = try geometryModel(try collect(element, limits), kind: .rectilinear, requireK1: false, requireScale: true)
                chromaticCount += 1
            }
            if let element = inner.models["VignetteModel"] {
                sub.vignette = try vignetteModel(try collect(element, limits))
            }
            guard inner.models["PerspectiveModel"] == nil, inner.models["FisheyeModel"] == nil else {
                throw ParseFailure(.malformed, "lcp: a geometry model nested in a geometry model")
            }
        } else if let element = properties.models["VignetteModel"] {
            // A vignette-only sub-profile.
            sub.vignette = try vignetteModel(try collect(element, limits))
        }
        guard sub.geometry != nil || sub.vignette != nil else { throw ParseFailure(.malformed, "lcp: a sub-profile without a model") }

        if sub.cameraPrettyName == nil { sub.issues.append(.missingCameraPrettyName) }
        if sub.lensPrettyName == nil { sub.issues.append(.missingLensPrettyName) }
        if sub.focalLength == nil { sub.issues.append(.missingFocalLength) }
        if sub.apertureValueAPEX == nil { sub.issues.append(.missingApertureValue) }
        if sub.focusDistance == nil { sub.issues.append(.missingFocusDistance) }
        if sub.cameraRawProfile == nil { sub.issues.append(.missingCameraRawProfile) }
        if chromaticCount != 0, chromaticCount != 3 { sub.issues.append(.incompleteChromaticModels) }
        return sub
    }

    private static func common(_ properties: Properties, into model: inout LCPModel) throws(ParseFailure) {
        if let version = try number(properties, "Version", 0...1000) {
            guard version == version.rounded() else { throw ParseFailure(.malformed, "lcp: bad number in Version") }
            model.version = Int(version)
        }
        model.focalLengthX = try number(properties, "FocalLengthX", 1e-4...1e4)
        model.focalLengthY = try number(properties, "FocalLengthY", 1e-4...1e4)
        if let value = try number(properties, "ImageXCenter", -10...10) { model.imageXCenter = value }
        if let value = try number(properties, "ImageYCenter", -10...10) { model.imageYCenter = value }
        model.residualMeanError = try number(properties, "ResidualMeanError", 0...1e6)
    }

    private static func geometryModel(
        _ properties: Properties, kind: LCPGeometryKind, requireK1: Bool, requireScale: Bool
    ) throws(ParseFailure) -> LCPModel {
        var model = LCPModel()
        try common(properties, into: &model)
        let k1 = try number(properties, "RadialDistortParam1", coefficientRange)
        let k2 = try number(properties, "RadialDistortParam2", coefficientRange)
        let k3 = try number(properties, "RadialDistortParam3", coefficientRange)
        if requireK1, k1 == nil { throw ParseFailure(.malformed, "lcp: missing RadialDistortParam1") }
        if k3 != nil, k2 == nil { throw ParseFailure(.malformed, "lcp: missing RadialDistortParam2") }
        if kind == .fisheye, requireK1, k3 != nil { throw ParseFailure(.malformed, "lcp: a fisheye model with a third radial term") }
        model.radial = [k1 ?? 0, k2 ?? 0, k3 ?? 0]
        model.tangential = [
            try number(properties, "TangentialDistortParam1", coefficientRange) ?? 0,
            try number(properties, "TangentialDistortParam2", coefficientRange) ?? 0,
        ]
        let scale = try number(properties, "ScaleFactor", 0.1...10)
        if requireScale, scale == nil { throw ParseFailure(.malformed, "lcp: missing ScaleFactor") }
        model.scaleFactor = scale ?? 1
        return model
    }

    private static func vignetteModel(_ properties: Properties) throws(ParseFailure) -> LCPModel {
        var model = LCPModel()
        try common(properties, into: &model)
        guard let a1 = try number(properties, "VignetteModelParam1", coefficientRange) else {
            throw ParseFailure(.malformed, "lcp: missing VignetteModelParam1")
        }
        let a2 = try number(properties, "VignetteModelParam2", coefficientRange)
        let a3 = try number(properties, "VignetteModelParam3", coefficientRange)
        if a3 != nil, a2 == nil { throw ParseFailure(.malformed, "lcp: missing VignetteModelParam2") }
        model.vignette = [a1, a2 ?? 0, a3 ?? 0]
        return model
    }
}
