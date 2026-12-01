import Foundation

/// The project's own reader of Lensfun XML database files (S17a; CC BY-SA 3.0 data, read
/// unmodified). Independent implementation from the documented format: no Lensfun (LGPL-3.0)
/// code is linked or copied.
///
/// Bounds and behaviour:
/// - every file goes through ``BoundedXMLReader`` (UTF-8, ≤8 MiB, depth ≤16 here, ≤100,000
///   elements, ≤4 MiB text; only the exact Lensfun external DOCTYPE line is accepted and it is
///   never loaded);
/// - unknown elements and attributes, non-finite or out-of-range numbers, missing required
///   fields and too many records are typed ``ParseFailure``s; a file is all or nothing;
/// - numbers are strict decimals (``LensNumber``); strings are at most 512 bytes;
/// - database versions 0…2 are read; a newer version is `unsupported`;
/// - the whole parse runs inside ``withParsePool(_:)``.
///
/// Missing focal and aperture ranges are completed the way the manual documents (page
/// `el_lens`): from the model name ("70-210mm f/4-5.6", "1:2.8 50mm", "2.8-3.5/25-45"), then
/// from the calibration samples. The name scanner is hand-written and bounded (names over 160
/// bytes are not scanned); it was checked against the reference patterns on all 1,569 pinned
/// lens names (Evidence S17a, phase 1).
public enum LensfunReader {
    public static let supportedVersions = 0...2
    /// The only document type declaration accepted (whitespace-collapsed).
    public static let doctype = "<!DOCTYPE lensdatabase SYSTEM \"lensfun-database.dtd\">"

    public static func parse(_ bytes: [UInt8], fileName: String = "", limits: LensfunLimits = .standard) throws(ParseFailure) -> LensfunFile {
        try withParsePool { () throws(ParseFailure) -> LensfunFile in
            let root = try BoundedXMLReader.parse(bytes, limits: limits.xml, doctype: .exactly(doctype))
            return try file(from: root, fileName: fileName, limits: limits)
        }
    }

    public static func parse(_ data: Data, fileName: String = "", limits: LensfunLimits = .standard) throws(ParseFailure) -> LensfunFile {
        guard data.count <= limits.xml.maximumBytes else {
            throw ParseFailure(.limitExceeded, "input is \(data.count) bytes; at most \(limits.xml.maximumBytes) allowed")
        }
        return try parse([UInt8](data), fileName: fileName, limits: limits)
    }

    // MARK: Document

    static func file(from root: BoundedXMLElement, fileName: String, limits: LensfunLimits) throws(ParseFailure) -> LensfunFile {
        guard root.namespace.isEmpty, root.name == "lensdatabase" else {
            throw ParseFailure(.malformed, "lensfun: the root element is not <lensdatabase>")
        }
        var file = LensfunFile()
        for attribute in root.attributes {
            guard attribute.namespace.isEmpty, attribute.name == "version" else {
                throw ParseFailure(.malformed, "lensfun: unknown attribute on <lensdatabase>")
            }
            let version = try number(attribute.value, "lensdatabase/version", -1_000_000...1_000_000)
            guard version == version.rounded() else { throw ParseFailure(.malformed, "lensfun: bad number in lensdatabase/version") }
            file.version = Int(version)
        }
        guard supportedVersions.contains(file.version) else {
            throw ParseFailure(.unsupported, "lensfun: database version \(file.version); versions 0 to 2 are read")
        }
        try requireNoText(root, "lensdatabase")
        for child in root.children {
            try requirePlain(child, parent: "lensdatabase")
            switch child.name {
            case "mount":
                guard file.mounts.count < limits.maximumMountsPerFile else {
                    throw ParseFailure(.limitExceeded, "lensfun: more than \(limits.maximumMountsPerFile) mounts in one file")
                }
                file.mounts.append(try mount(child, limits))
            case "camera":
                guard file.cameras.count < limits.maximumCamerasPerFile else {
                    throw ParseFailure(.limitExceeded, "lensfun: more than \(limits.maximumCamerasPerFile) cameras in one file")
                }
                file.cameras.append(try camera(child, limits))
            case "lens":
                guard file.lenses.count < limits.maximumLensesPerFile else {
                    throw ParseFailure(.limitExceeded, "lensfun: more than \(limits.maximumLensesPerFile) lenses in one file")
                }
                var parsed = try lens(child, limits)
                parsed.sourceFile = fileName
                parsed.ordinal = file.lenses.count
                file.lenses.append(parsed)
            default:
                throw ParseFailure(.malformed, "lensfun: unexpected element in <lensdatabase>")
            }
        }
        return file
    }

    // MARK: Shared checks

    private static func number(_ text: String, _ field: String, _ range: ClosedRange<Double>) throws(ParseFailure) -> Double {
        guard let value = LensNumber.parse(text) else { throw ParseFailure(.malformed, "lensfun: bad number in \(field)") }
        guard range.contains(value) else { throw ParseFailure(.malformed, "lensfun: \(field) is out of range") }
        return value
    }

    private static func requirePlain(_ element: BoundedXMLElement, parent: String) throws(ParseFailure) {
        guard element.namespace.isEmpty else { throw ParseFailure(.malformed, "lensfun: unexpected element in <\(parent)>") }
    }

    private static func requireNoText(_ element: BoundedXMLElement, _ name: String) throws(ParseFailure) {
        guard element.hasOnlyWhitespaceText else { throw ParseFailure(.malformed, "lensfun: text inside <\(name)>") }
    }

    private static func requireNoAttributes(_ element: BoundedXMLElement, _ name: String) throws(ParseFailure) {
        guard element.attributes.isEmpty else { throw ParseFailure(.malformed, "lensfun: unknown attribute on <\(name)>") }
    }

    /// The trimmed, non-empty text of a leaf element.
    private static func leafText(_ element: BoundedXMLElement, _ name: String, _ limits: LensfunLimits) throws(ParseFailure) -> String {
        guard element.children.isEmpty else { throw ParseFailure(.malformed, "lensfun: unexpected element in <\(name)>") }
        let text = element.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ParseFailure(.malformed, "lensfun: missing \(name)") }
        guard text.utf8.count <= limits.maximumStringBytes else {
            throw ParseFailure(.limitExceeded, "lensfun: a string longer than \(limits.maximumStringBytes) bytes in <\(name)>")
        }
        return text
    }

    private static func localizedName(_ element: BoundedXMLElement, _ name: String, _ limits: LensfunLimits) throws(ParseFailure) -> LensfunLocalizedName {
        var lang: String?
        for attribute in element.attributes {
            guard attribute.namespace.isEmpty, attribute.name == "lang", attribute.value.utf8.count <= 32 else {
                throw ParseFailure(.malformed, "lensfun: unknown attribute on <\(name)>")
            }
            lang = attribute.value
        }
        return LensfunLocalizedName(lang: lang, value: try leafText(element, name, limits))
    }

    private static func append(_ name: LensfunLocalizedName, to names: inout [LensfunLocalizedName], _ limits: LensfunLimits) throws(ParseFailure) {
        guard names.count < limits.maximumNamesPerEntry else {
            throw ParseFailure(.limitExceeded, "lensfun: more than \(limits.maximumNamesPerEntry) names in one entry")
        }
        names.append(name)
    }

    private static func cropFactor(_ text: String, _ field: String) throws(ParseFailure) -> Double {
        try number(text, field, 0.01...100)
    }

    /// `<aspect-ratio>`: a number or "w:h"; at least 1 (long side ÷ short side).
    private static func aspectRatio(_ text: String, _ field: String) throws(ParseFailure) -> Double {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        let value: Double
        switch parts.count {
        case 1:
            value = try number(text, field, 0.01...100)
        case 2:
            value = try number(String(parts[0]), field, 0.01...100) / number(String(parts[1]), field, 0.01...100)
        default:
            throw ParseFailure(.malformed, "lensfun: bad number in \(field)")
        }
        guard value >= 1, value <= 100 else { throw ParseFailure(.malformed, "lensfun: \(field) is out of range") }
        return value
    }

    // MARK: Mount and camera

    private static func mount(_ element: BoundedXMLElement, _ limits: LensfunLimits) throws(ParseFailure) -> LensfunMount {
        try requireNoAttributes(element, "mount")
        try requireNoText(element, "mount")
        var mount = LensfunMount()
        for child in element.children {
            try requirePlain(child, parent: "mount")
            switch child.name {
            case "name":
                try append(try localizedName(child, "mount/name", limits), to: &mount.names, limits)
            case "compat":
                try requireNoAttributes(child, "mount/compat")
                guard mount.compatibleMounts.count < 1024 else {
                    throw ParseFailure(.limitExceeded, "lensfun: more than 1024 compatible mounts")
                }
                mount.compatibleMounts.append(try leafText(child, "mount/compat", limits))
            default:
                throw ParseFailure(.malformed, "lensfun: unexpected element in <mount>")
            }
        }
        guard !mount.names.isEmpty else { throw ParseFailure(.malformed, "lensfun: missing mount/name") }
        return mount
    }

    private static func camera(_ element: BoundedXMLElement, _ limits: LensfunLimits) throws(ParseFailure) -> LensfunCamera {
        try requireNoAttributes(element, "camera")
        try requireNoText(element, "camera")
        var camera = LensfunCamera()
        var mount: String?
        var crop: Double?
        for child in element.children {
            try requirePlain(child, parent: "camera")
            switch child.name {
            case "maker":
                try append(try localizedName(child, "camera/maker", limits), to: &camera.makers, limits)
            case "model":
                try append(try localizedName(child, "camera/model", limits), to: &camera.models, limits)
            case "variant":
                try append(try localizedName(child, "camera/variant", limits), to: &camera.variants, limits)
            case "mount":
                try requireNoAttributes(child, "camera/mount")
                // The manual allows exactly one mount per camera.
                guard mount == nil else { throw ParseFailure(.malformed, "lensfun: duplicate camera/mount") }
                mount = try leafText(child, "camera/mount", limits)
            case "cropfactor":
                try requireNoAttributes(child, "camera/cropfactor")
                crop = try cropFactor(try leafText(child, "camera/cropfactor", limits), "camera/cropfactor")
            default:
                throw ParseFailure(.malformed, "lensfun: unexpected element in <camera>")
            }
        }
        guard !camera.makers.isEmpty else { throw ParseFailure(.malformed, "lensfun: missing camera/maker") }
        guard !camera.models.isEmpty else { throw ParseFailure(.malformed, "lensfun: missing camera/model") }
        guard let mount else { throw ParseFailure(.malformed, "lensfun: missing camera/mount") }
        guard let crop else { throw ParseFailure(.malformed, "lensfun: missing camera/cropfactor") }
        camera.mount = mount
        camera.cropFactor = crop
        return camera
    }

    // MARK: Lens

    private static func lens(_ element: BoundedXMLElement, _ limits: LensfunLimits) throws(ParseFailure) -> LensfunLens {
        try requireNoAttributes(element, "lens")
        try requireNoText(element, "lens")
        var lens = LensfunLens()
        for child in element.children {
            try requirePlain(child, parent: "lens")
            switch child.name {
            case "maker":
                try append(try localizedName(child, "lens/maker", limits), to: &lens.makers, limits)
            case "model":
                try append(try localizedName(child, "lens/model", limits), to: &lens.models, limits)
            case "mount":
                try requireNoAttributes(child, "lens/mount")
                guard lens.mounts.count < limits.maximumNamesPerEntry else {
                    throw ParseFailure(.limitExceeded, "lensfun: more than \(limits.maximumNamesPerEntry) mounts on one lens")
                }
                lens.mounts.append(try leafText(child, "lens/mount", limits))
            case "cropfactor":
                try requireNoAttributes(child, "lens/cropfactor")
                lens.cropFactor = try cropFactor(try leafText(child, "lens/cropfactor", limits), "lens/cropfactor")
            case "aspect-ratio":
                try requireNoAttributes(child, "lens/aspect-ratio")
                lens.aspectRatio = try aspectRatio(try leafText(child, "lens/aspect-ratio", limits), "lens/aspect-ratio")
            case "type":
                try requireNoAttributes(child, "lens/type")
                guard let type = LensfunLensType(rawValue: try leafText(child, "lens/type", limits)) else {
                    throw ParseFailure(.unsupported, "lensfun: unknown lens type")
                }
                lens.type = type
            case "focal", "aperture":
                try focalOrApertureRange(child, into: &lens)
            case "center":
                guard child.children.isEmpty else { throw ParseFailure(.malformed, "lensfun: unexpected element in <center>") }
                for attribute in child.attributes {
                    guard attribute.namespace.isEmpty else { throw ParseFailure(.malformed, "lensfun: unknown attribute on <center>") }
                    switch attribute.name {
                    case "x": lens.centerX = try number(attribute.value, "center/x", -10...10)
                    case "y": lens.centerY = try number(attribute.value, "center/y", -10...10)
                    default: throw ParseFailure(.malformed, "lensfun: unknown attribute on <center>")
                    }
                }
            case "calibration":
                try calibration(child, into: &lens, limits)
            default:
                throw ParseFailure(.malformed, "lensfun: unexpected element in <lens>")
            }
        }
        LensfunNameGuess.complete(&lens)
        // A usable lens has a model, at least one mount and ordered ranges.
        guard !lens.models.isEmpty else { throw ParseFailure(.malformed, "lensfun: missing lens/model") }
        guard !lens.mounts.isEmpty else { throw ParseFailure(.malformed, "lensfun: missing lens/mount") }
        guard lens.minFocal <= lens.maxFocal else { throw ParseFailure(.malformed, "lensfun: lens focal range is reversed") }
        if lens.maxAperture != 0, lens.minAperture > lens.maxAperture {
            throw ParseFailure(.malformed, "lensfun: lens aperture range is reversed")
        }
        return lens
    }

    /// `<focal min max value>` and `<aperture min max value>`.
    private static func focalOrApertureRange(_ element: BoundedXMLElement, into lens: inout LensfunLens) throws(ParseFailure) {
        let isFocal = element.name == "focal"
        let name = isFocal ? "focal" : "aperture"
        guard element.children.isEmpty else { throw ParseFailure(.malformed, "lensfun: unexpected element in <\(name)>") }
        let allowed: ClosedRange<Double> = isFocal ? 0...100_000 : 0...10_000
        var low: Double?
        var high: Double?
        for attribute in element.attributes {
            guard attribute.namespace.isEmpty else { throw ParseFailure(.malformed, "lensfun: unknown attribute on <\(name)>") }
            switch attribute.name {
            case "min": low = try number(attribute.value, "\(name)/min", allowed)
            case "max": high = try number(attribute.value, "\(name)/max", allowed)
            case "value":
                let value = try number(attribute.value, "\(name)/value", allowed)
                low = value
                high = value
            default: throw ParseFailure(.malformed, "lensfun: unknown attribute on <\(name)>")
            }
        }
        if isFocal {
            if let low { lens.minFocal = low }
            if let high { lens.maxFocal = high }
        } else {
            if let low { lens.minAperture = low }
            if let high { lens.maxAperture = high }
        }
    }

    // MARK: Calibration

    private static let coefficientRange: ClosedRange<Double> = -1e4...1e4
    private static let focalRange: ClosedRange<Double> = 0...100_000

    /// Attribute name → term index for `<tca>` (linear, poly3 and acm share the slots).
    private static let tcaTerms: [String: Int] = [
        "kr": 0, "vr": 0, "alpha0": 0, "kb": 1, "vb": 1, "beta0": 1, "cr": 2, "alpha1": 2, "cb": 3, "beta1": 3,
        "br": 4, "alpha2": 4, "bb": 5, "beta2": 5, "alpha3": 6, "beta3": 7, "alpha4": 8, "beta4": 9, "alpha5": 10, "beta5": 11,
    ]

    private static func calibration(_ element: BoundedXMLElement, into lens: inout LensfunLens, _ limits: LensfunLimits) throws(ParseFailure) {
        try requireNoText(element, "calibration")
        // The reference reader accepts `cropfactor`/`aspect-ratio` on <calibration> but merges every
        // set into the lens-level values; they are validated here and otherwise unused.
        for attribute in element.attributes {
            guard attribute.namespace.isEmpty else { throw ParseFailure(.malformed, "lensfun: unknown attribute on <calibration>") }
            switch attribute.name {
            case "cropfactor": _ = try cropFactor(attribute.value, "calibration/cropfactor")
            case "aspect-ratio": _ = try aspectRatio(attribute.value, "calibration/aspect-ratio")
            default: throw ParseFailure(.malformed, "lensfun: unknown attribute on <calibration>")
            }
        }
        for child in element.children {
            try requirePlain(child, parent: "calibration")
            guard child.children.isEmpty else { throw ParseFailure(.malformed, "lensfun: unexpected element in <calibration>") }
            guard lens.distortion.count + lens.tca.count + lens.vignetting.count < limits.maximumCalibrationEntriesPerLens else {
                throw ParseFailure(.limitExceeded, "lensfun: more than \(limits.maximumCalibrationEntriesPerLens) calibration entries on one lens")
            }
            switch child.name {
            case "distortion": lens.distortion.append(try distortion(child))
            case "tca": lens.tca.append(try tca(child))
            case "vignetting": lens.vignetting.append(try vignetting(child))
            case "crop", "field_of_view":
                // Documented, absent from the pinned database and outside the correction scope:
                // the numbers are validated and the entry is not kept.
                for attribute in child.attributes {
                    guard attribute.namespace.isEmpty else { throw ParseFailure(.malformed, "lensfun: unknown attribute on <\(child.name)>") }
                    if attribute.name == "mode" {
                        guard attribute.value.utf8.count <= 32 else { throw ParseFailure(.malformed, "lensfun: bad crop mode") }
                    } else {
                        _ = try number(attribute.value, "\(child.name) attribute", -1e5...1e5)
                    }
                }
            default:
                throw ParseFailure(.malformed, "lensfun: unexpected element in <calibration>")
            }
        }
    }

    private static func distortion(_ element: BoundedXMLElement) throws(ParseFailure) -> LensfunDistortion {
        var sample = LensfunDistortion()
        for attribute in element.attributes {
            guard attribute.namespace.isEmpty else { throw ParseFailure(.malformed, "lensfun: unknown attribute on <distortion>") }
            switch attribute.name {
            case "model":
                guard let model = LensfunDistortionModel(rawValue: attribute.value) else {
                    throw ParseFailure(.unsupported, "lensfun: unknown distortion model")
                }
                sample.model = model
            case "focal": sample.focal = try number(attribute.value, "distortion/focal", focalRange)
            case "real-focal": sample.realFocal = try number(attribute.value, "distortion/real-focal", focalRange)
            case "a", "k1": sample.terms[0] = try number(attribute.value, "distortion/\(attribute.name)", coefficientRange)
            case "b", "k2": sample.terms[1] = try number(attribute.value, "distortion/\(attribute.name)", coefficientRange)
            case "c", "k3": sample.terms[2] = try number(attribute.value, "distortion/\(attribute.name)", coefficientRange)
            case "k4": sample.terms[3] = try number(attribute.value, "distortion/k4", coefficientRange)
            case "k5": sample.terms[4] = try number(attribute.value, "distortion/k5", coefficientRange)
            default: throw ParseFailure(.malformed, "lensfun: unknown attribute on <distortion>")
            }
        }
        // The real focal length: measured when given; else the Hugin models shrink the centre.
        if sample.realFocal > 0 {
            sample.realFocalMeasured = true
        } else {
            switch sample.model {
            case .ptlens: sample.realFocal = sample.focal * (1 - sample.terms[0] - sample.terms[1] - sample.terms[2])
            case .poly3: sample.realFocal = sample.focal * (1 - sample.terms[0])
            default: sample.realFocal = sample.focal
            }
        }
        guard sample.realFocal.isFinite else { throw ParseFailure(.malformed, "lensfun: distortion/real-focal is out of range") }
        return sample
    }

    private static func tca(_ element: BoundedXMLElement) throws(ParseFailure) -> LensfunTCA {
        var sample = LensfunTCA()
        for attribute in element.attributes {
            guard attribute.namespace.isEmpty else { throw ParseFailure(.malformed, "lensfun: unknown attribute on <tca>") }
            if attribute.name == "model" {
                guard let model = LensfunTCAModel(rawValue: attribute.value) else {
                    throw ParseFailure(.unsupported, "lensfun: unknown tca model")
                }
                sample.model = model
            } else if attribute.name == "focal" {
                sample.focal = try number(attribute.value, "tca/focal", focalRange)
            } else if let index = tcaTerms[attribute.name] {
                sample.terms[index] = try number(attribute.value, "tca coefficient", coefficientRange)
            } else {
                throw ParseFailure(.malformed, "lensfun: unknown attribute on <tca>")
            }
        }
        return sample
    }

    private static func vignetting(_ element: BoundedXMLElement) throws(ParseFailure) -> LensfunVignetting {
        var sample = LensfunVignetting()
        for attribute in element.attributes {
            guard attribute.namespace.isEmpty else { throw ParseFailure(.malformed, "lensfun: unknown attribute on <vignetting>") }
            switch attribute.name {
            case "model":
                guard let model = LensfunVignettingModel(rawValue: attribute.value) else {
                    throw ParseFailure(.unsupported, "lensfun: unknown vignetting model")
                }
                sample.model = model
            case "focal": sample.focal = try number(attribute.value, "vignetting/focal", focalRange)
            case "aperture": sample.aperture = try number(attribute.value, "vignetting/aperture", 0...10_000)
            case "distance": sample.distance = try number(attribute.value, "vignetting/distance", 0...1e7)
            case "k1", "alpha1": sample.terms[0] = try number(attribute.value, "vignetting/\(attribute.name)", coefficientRange)
            case "k2", "alpha2": sample.terms[1] = try number(attribute.value, "vignetting/\(attribute.name)", coefficientRange)
            case "k3", "alpha3": sample.terms[2] = try number(attribute.value, "vignetting/\(attribute.name)", coefficientRange)
            default: throw ParseFailure(.malformed, "lensfun: unknown attribute on <vignetting>")
            }
        }
        return sample
    }
}

/// Completes a lens's focal and aperture ranges from its model name and calibration samples
/// (manual page `el_lens`: "Library recognizes several ways to specify lens parameters directly
/// in lens model name … Moreover, the library finds missing min/max values … by looking at the
/// range of these parameters in the <calibration> section").
enum LensfunNameGuess {
    struct Guess: Equatable {
        var minFocal: Double?
        var maxFocal: Double?
        var minAperture: Double?
    }

    static func complete(_ lens: inout LensfunLens) {
        var minFocal = Double.greatestFiniteMagnitude
        var maxFocal = -Double.greatestFiniteMagnitude
        var minAperture = Double.greatestFiniteMagnitude
        var maxAperture = -Double.greatestFiniteMagnitude
        if lens.minAperture == 0 || lens.minFocal == 0 {
            if let guess = guess(fromName: lens.models.first?.value ?? "") {
                if let value = guess.minFocal { minFocal = value }
                if let value = guess.maxFocal { maxFocal = value }
                if let value = guess.minAperture { minAperture = value }
            }
            for sample in lens.distortion {
                minFocal = min(minFocal, sample.focal)
                maxFocal = max(maxFocal, sample.focal)
            }
            for sample in lens.tca {
                minFocal = min(minFocal, sample.focal)
                maxFocal = max(maxFocal, sample.focal)
            }
            for sample in lens.vignetting {
                minFocal = min(minFocal, sample.focal)
                maxFocal = max(maxFocal, sample.focal)
                minAperture = min(minAperture, sample.aperture)
                maxAperture = max(maxAperture, sample.aperture)
            }
        }
        if minFocal != .greatestFiniteMagnitude, lens.minFocal == 0 { lens.minFocal = minFocal }
        if maxFocal != -.greatestFiniteMagnitude, lens.maxFocal == 0 { lens.maxFocal = maxFocal }
        if minAperture != .greatestFiniteMagnitude, lens.minAperture == 0 { lens.minAperture = minAperture }
        if maxAperture != -.greatestFiniteMagnitude, lens.maxAperture == 0 { lens.maxAperture = maxAperture }
        if lens.maxFocal == 0 { lens.maxFocal = lens.minFocal }
    }

    /// The three documented name forms, tried in order. Names with a converter word or a
    /// magnification ("1.4x") carry a wrong focal length and are not scanned.
    static func guess(fromName name: String) -> Guess? {
        let bytes = Array(name.utf8)
        guard bytes.count <= 160, !bytes.contains(0x0A), !bytes.contains(0x0D), !isConverter(bytes) else { return nil }
        guard let texts = focalThenAperture(bytes) ?? apertureColonThenFocal(bytes) ?? apertureSlashFocal(bytes) else { return nil }
        func value(_ slice: ArraySlice<UInt8>?) -> Double? {
            slice.flatMap { Double(String(decoding: $0, as: UTF8.self)) }.flatMap { $0.isFinite ? $0 : nil }
        }
        return Guess(minFocal: value(texts.minFocal), maxFocal: value(texts.maxFocal), minAperture: value(texts.minAperture))
    }

    private typealias Texts = (minFocal: ArraySlice<UInt8>, maxFocal: ArraySlice<UInt8>?, minAperture: ArraySlice<UInt8>)

    private static let converterWords = ["adapter", "reducer", "booster", "extender", "converter", "magnifier"].map { Array($0.utf8) }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
    private static func isNumberByte(_ byte: UInt8) -> Bool { isDigit(byte) || byte == 0x2E }
    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) }

    /// The end of the run of digits and points starting at `index`.
    private static func runEnd(_ bytes: [UInt8], _ index: Int) -> Int {
        var end = index
        while end < bytes.count, isNumberByte(bytes[end]) { end += 1 }
        return end
    }

    private static func contains(_ bytes: [UInt8], _ word: [UInt8]) -> Bool {
        guard bytes.count >= word.count else { return false }
        for start in 0...(bytes.count - word.count) where bytes[start..<(start + word.count)].elementsEqual(word) { return true }
        return false
    }

    static func isConverter(_ bytes: [UInt8]) -> Bool {
        if converterWords.contains(where: { contains(bytes, $0) }) { return true }
        // A digit followed by "x", or by a point, some of the characters "0", "." and "9", and "x".
        for index in bytes.indices where isDigit(bytes[index]) {
            let next = index + 1
            guard next < bytes.count else { continue }
            if bytes[next] == 0x78 { return true }
            if bytes[next] == 0x2E {
                var end = next + 1
                while end < bytes.count, bytes[end] == 0x30 || bytes[end] == 0x2E || bytes[end] == 0x39 {
                    end += 1
                    if end < bytes.count, bytes[end] == 0x78 { return true }
                }
            }
        }
        return false
    }

    /// "[min focal]-[max focal]mm f/[min aperture]-[max aperture]": the focal part must be
    /// followed by "mm" and whitespace; no ":" may precede it.
    private static func focalThenAperture(_ bytes: [UInt8]) -> Texts? {
        for start in bytes.indices {
            if start > 0, bytes[start - 1] == 0x3A { return nil }
            guard isDigit(bytes[start]) else { continue }
            let firstEnd = runEnd(bytes, start)
            var cursor = firstEnd
            let hyphen = cursor < bytes.count && bytes[cursor] == 0x2D
            if hyphen { cursor += 1 }
            var second: ArraySlice<UInt8>?
            if cursor < bytes.count, isDigit(bytes[cursor]) {
                let secondEnd = runEnd(bytes, cursor)
                second = bytes[cursor..<secondEnd]
                cursor = secondEnd
            }
            if let aperture = apertureAfterMillimetres(bytes, cursor) {
                return (minFocal: bytes[start..<firstEnd], maxFocal: second, minAperture: aperture)
            }
            if hyphen, second == nil, let aperture = apertureAfterMillimetres(bytes, firstEnd) {
                return (minFocal: bytes[start..<firstEnd], maxFocal: nil, minAperture: aperture)
            }
        }
        return nil
    }

    private static func apertureAfterMillimetres(_ bytes: [UInt8], _ index: Int) -> ArraySlice<UInt8>? {
        guard index + 1 < bytes.count, bytes[index] == 0x6D, bytes[index + 1] == 0x6D else { return nil }
        var cursor = index + 2
        while cursor < bytes.count, isSpace(bytes[cursor]) { cursor += 1 }
        guard cursor > index + 2 else { return nil }
        let prefixes: [[UInt8]] = [[0x66, 0x2F], [0x66], [0x31, 0x2F], [0x31, 0x3A], []]   // "f/", "f", "1/", "1:", none
        for prefix in prefixes {
            guard cursor + prefix.count <= bytes.count, bytes[cursor..<(cursor + prefix.count)].elementsEqual(prefix) else { continue }
            let begin = cursor + prefix.count
            let end = runEnd(bytes, begin)
            if end > begin { return bytes[begin..<end] }
        }
        return nil
    }

    /// "1:[min aperture]-[max aperture] [min focal]-[max focal]".
    private static func apertureColonThenFocal(_ bytes: [UInt8]) -> Texts? {
        guard bytes.count >= 2 else { return nil }
        for start in 0..<(bytes.count - 1) where bytes[start] == 0x31 && bytes[start + 1] == 0x3A {
            var cursor = start + 2
            let apertureEnd = runEnd(bytes, cursor)
            guard apertureEnd > cursor else { continue }
            let aperture = bytes[cursor..<apertureEnd]
            cursor = apertureEnd
            if cursor < bytes.count, bytes[cursor] == 0x2D { cursor += 1 }
            cursor = runEnd(bytes, cursor)
            let afterAperture = cursor
            while cursor < bytes.count, isSpace(bytes[cursor]) { cursor += 1 }
            guard cursor > afterAperture else { continue }
            let focalEnd = runEnd(bytes, cursor)
            guard focalEnd > cursor else { continue }
            return (minFocal: bytes[cursor..<focalEnd], maxFocal: secondRun(bytes, after: focalEnd), minAperture: aperture)
        }
        return nil
    }

    /// "[min aperture]-[max aperture]/[min focal]-[max focal]".
    private static func apertureSlashFocal(_ bytes: [UInt8]) -> Texts? {
        for start in bytes.indices where isNumberByte(bytes[start]) {
            let apertureEnd = runEnd(bytes, start)
            var cursor = apertureEnd
            if cursor < bytes.count, bytes[cursor] == 0x2D { cursor += 1 }
            cursor = runEnd(bytes, cursor)
            while cursor < bytes.count, isSpace(bytes[cursor]) { cursor += 1 }
            guard cursor < bytes.count, bytes[cursor] == 0x2F else { continue }
            cursor += 1
            while cursor < bytes.count, isSpace(bytes[cursor]) { cursor += 1 }
            let focalEnd = runEnd(bytes, cursor)
            guard focalEnd > cursor else { continue }
            return (minFocal: bytes[cursor..<focalEnd], maxFocal: secondRun(bytes, after: focalEnd), minAperture: bytes[start..<apertureEnd])
        }
        return nil
    }

    /// An optional "-" and a second run of digits and points.
    private static func secondRun(_ bytes: [UInt8], after index: Int) -> ArraySlice<UInt8>? {
        var cursor = index
        if cursor < bytes.count, bytes[cursor] == 0x2D { cursor += 1 }
        let end = runEnd(bytes, cursor)
        return end > cursor ? bytes[cursor..<end] : nil
    }
}

/// A loaded multi-file database.
public struct LensfunDatabase: Sendable, Hashable {
    public private(set) var mounts: [LensfunMount] = []
    public private(set) var cameras: [LensfunCamera] = []
    public private(set) var lenses: [LensfunLens] = []
    public private(set) var fileCount = 0

    public init() {}

    public init(files: [LensfunFile]) {
        for file in files { add(file) }
    }

    public mutating func add(_ file: LensfunFile) {
        mounts += file.mounts
        cameras += file.cameras
        lenses += file.lenses
        fileCount += 1
    }

    /// Mounts whose lenses fit `mount` through a declared adapter (`<compat>`).
    public func compatibleMounts(of mount: String) -> Set<String> {
        var result: Set<String> = []
        for entry in mounts where entry.names.contains(where: { $0.value == mount }) {
            result.formUnion(entry.compatibleMounts)
        }
        return result
    }
}
