import Foundation

// S23c, batch B1-I follow-up round 2 (orchestrator decision 1): what proves that a file found on this
// Mac is the original of an offline Lightroom photo. A relink is permanent (it is not an undo step), and
// with one camera every photo has the same pixel size, so name and size alone do not identify a file.
//
// THE RULE. A found file is bound without asking only when all of these hold:
//   1. name: its file name equals the offline original's (NFC, case-insensitive). A folder relink looks the
//      file up by the original's path under the located folder, so the name is that path's last component;
//   2. pixel size: its declared width × height equal Lightroom's, in either order of the sides;
//   3. capture time: both sides have one and they are equal **to the second**;
//   4. camera model: equal (trimmed, case-insensitive) when both sides have one. When either side has none
//      the fact is "not compared" and does not block. The Lightroom import of this build records no camera
//      model for an offline original, so today this fact is never compared for an offline photo.
// Anything else needs the user's confirmation and is unticked by default: a size that differs or cannot be
// read, a capture time that differs or is missing on either side, a camera model that differs.
//
// CAPTURE TIME, PRECISELY. Both sides are **floating local** milliseconds (orchestrator decision C-9): the
// camera's wall clock read as if it were UTC. The catalog side is `assets.capture_time`, which the import
// took from Lightroom's `Adobe_images.captureTime` text with any UTC offset in the text ignored
// (`LightroomCaptureTime`). The file side is `SourceImageMetadata.captureTime`: EXIF `DateTimeOriginal`
// (+ `SubSecTimeOriginal`), `OffsetTimeOriginal` not applied (`FloatingCaptureTime`). Neither side is shifted
// by a time zone. Each is rounded down to a whole second and the two seconds must be equal: the tolerance
// is zero seconds. A difference of a whole number of hours (up to 26, the widest gap between two time
// zones) is the usual sign of a time-zone or camera-clock correction made in Lightroom or on the file; it
// is shown with its own wording and is **not** accepted automatically.

/// The facts of a found file that the identity rule reads (from the file's own metadata).
public struct LightroomRelinkFoundFacts: Sendable, Hashable {
    /// Under the located folder (`/`-separated); its last component is the file's name.
    public let relativePath: String
    /// Declared pixel size, when the metadata could be read.
    public let width: Int?
    public let height: Int?
    /// Floating-local milliseconds (`SourceImageMetadata.captureTime`), when the file records one.
    public let captureTime: Int64?
    public let cameraModel: String?

    public init(relativePath: String, width: Int?, height: Int?, captureTime: Int64?, cameraModel: String?) {
        self.relativePath = relativePath
        self.width = width
        self.height = height
        self.captureTime = captureTime
        self.cameraModel = cameraModel
    }
}

public enum LightroomRelinkNameFact: String, Sendable, Hashable, Codable, CaseIterable {
    case match
    case differs
}

public enum LightroomRelinkDimensionsFact: String, Sendable, Hashable, Codable, CaseIterable {
    case match
    case differs
    /// The file's size could not be read.
    case unknown
}

public enum LightroomRelinkCaptureTimeFact: String, Sendable, Hashable, Codable, CaseIterable {
    /// Both sides have a capture time and they are equal to the second.
    case match
    /// Both sides have one and the seconds differ (by any amount, whole hours included).
    case differs
    /// Lightroom recorded none for the photo; the file has one.
    case missingInCatalog
    /// The file records none; Lightroom has one.
    case missingInFile
    case missingInBoth
}

public enum LightroomRelinkCameraFact: String, Sendable, Hashable, Codable, CaseIterable {
    case match
    case differs
    /// One side (or both) has no camera model: not part of the proof, and no obstacle.
    case notCompared
}

/// How a binding was decided (stored with the relink; verifier check V-L17).
public enum LightroomRelinkDecidedBy: String, Sendable, Hashable, Codable, CaseIterable {
    /// Every fact matched (the camera model where both sides have one): bound without asking.
    case automatic
    /// At least one fact differed or was missing, and the user ticked the file in the review.
    case user
    /// At least one fact differed or was missing, and nobody confirmed: not bound (the item is skipped).
    case notConfirmed
}

/// Each fact of the identity rule for one offline original and one found file.
public struct LightroomRelinkEvidence: Sendable, Hashable {
    public let name: LightroomRelinkNameFact
    public let dimensions: LightroomRelinkDimensionsFact
    public let captureTime: LightroomRelinkCaptureTimeFact
    public let camera: LightroomRelinkCameraFact
    /// The two capture times as compared (floating-local milliseconds), for the review and the record.
    public let catalogCaptureTime: Int64?
    public let fileCaptureTime: Int64?

    public init(
        name: LightroomRelinkNameFact, dimensions: LightroomRelinkDimensionsFact, captureTime: LightroomRelinkCaptureTimeFact,
        camera: LightroomRelinkCameraFact, catalogCaptureTime: Int64?, fileCaptureTime: Int64?
    ) {
        self.name = name
        self.dimensions = dimensions
        self.captureTime = captureTime
        self.camera = camera
        self.catalogCaptureTime = catalogCaptureTime
        self.fileCaptureTime = fileCaptureTime
    }

    /// The file is this photo's original by every fact both sides hold: it may be bound without asking.
    public var isProven: Bool {
        name == .match && dimensions == .match && captureTime == .match && camera != .differs
    }

    /// File seconds minus Lightroom's seconds, when both sides have a capture time.
    public var captureDifferenceSeconds: Int64? {
        guard let catalogCaptureTime, let fileCaptureTime else { return nil }
        return LightroomRelinkIdentity.wholeSeconds(fileCaptureTime) - LightroomRelinkIdentity.wholeSeconds(catalogCaptureTime)
    }

    /// The signed number of hours when the two times differ by a whole number of hours (1…26): the usual
    /// trace of a time-zone or camera-clock change. Shown with its own wording; never accepted by itself.
    public var wholeHourShift: Int? {
        guard let difference = captureDifferenceSeconds, difference != 0, difference % 3600 == 0 else { return nil }
        let hours = difference / 3600
        return abs(hours) <= Int64(LightroomRelinkIdentity.maximumWholeHourShift) ? Int(hours) : nil
    }

    /// The one check the review counts the candidate under: the first fact that is not proven, in the
    /// order name, pixel size, capture time, camera.
    public var check: LightroomRelinkCheck {
        if name == .differs { return .nameDiffers }
        switch dimensions {
        case .differs: return .dimensionsDiffer
        case .unknown: return .dimensionsUnknown
        case .match: break
        }
        switch captureTime {
        case .differs: return .captureTimeDiffers
        case .missingInCatalog, .missingInFile, .missingInBoth: return .captureTimeUnknown
        case .match: break
        }
        return camera == .differs ? .cameraDiffers : .matches
    }
}

public enum LightroomRelinkIdentity {
    /// The widest gap between two time zones (UTC−12 … UTC+14), in hours.
    public static let maximumWholeHourShift = 26

    /// A floating-local millisecond value rounded down to its whole second.
    public static func wholeSeconds(_ milliseconds: Int64) -> Int64 {
        let quotient = milliseconds / 1000
        return milliseconds % 1000 < 0 ? quotient - 1 : quotient
    }

    public static func normalizedName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// The last `/`-separated component of a relative path.
    public static func fileName(ofRelativePath path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? path
    }

    static func normalizedCamera(_ model: String?) -> String? {
        guard let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// The rule above, fact by fact. Pure: the relink check (PhotoApplication) and the relink transaction
    /// (PhotoCatalog, from the catalog's own rows) both call it, so what the user reviewed and what is
    /// written are decided by the same code.
    public static func evidence(for original: LightroomOfflineOriginal, found: LightroomRelinkFoundFacts) -> LightroomRelinkEvidence {
        let name: LightroomRelinkNameFact =
            normalizedName(fileName(ofRelativePath: found.relativePath)) == normalizedName(original.fileName) ? .match : .differs
        let dimensions: LightroomRelinkDimensionsFact
        if let width = found.width, let height = found.height, width > 0, height > 0 {
            let same = (width == original.width && height == original.height) || (width == original.height && height == original.width)
            dimensions = same ? .match : .differs
        } else {
            dimensions = .unknown
        }
        let captureTime: LightroomRelinkCaptureTimeFact
        switch (original.captureTime, found.captureTime) {
        case (let catalog?, let file?): captureTime = wholeSeconds(catalog) == wholeSeconds(file) ? .match : .differs
        case (nil, .some): captureTime = .missingInCatalog
        case (.some, nil): captureTime = .missingInFile
        case (nil, nil): captureTime = .missingInBoth
        }
        let camera: LightroomRelinkCameraFact
        if let catalog = normalizedCamera(original.cameraModel), let file = normalizedCamera(found.cameraModel) {
            camera = catalog == file ? .match : .differs
        } else {
            camera = .notCompared
        }
        return LightroomRelinkEvidence(name: name, dimensions: dimensions, captureTime: captureTime, camera: camera,
                                       catalogCaptureTime: original.captureTime, fileCaptureTime: found.captureTime)
    }

    /// Who decides: every fact proven → automatic; otherwise the user, and only with a tick.
    public static func decidedBy(_ evidence: LightroomRelinkEvidence, confirmedByUser: Bool) -> LightroomRelinkDecidedBy {
        evidence.isProven ? .automatic : (confirmedByUser ? .user : .notConfirmed)
    }
}

/// The words of the relink review and of the relink report (the sheet shows them; tests read them).
public enum LightroomRelinkText {
    /// The rule as the sheet states it above the candidates.
    public static let rule = "A file is relinked without asking only when its name, its pixel size and its capture time (to the second) "
        + "all equal what Lightroom recorded, and its camera model too where both are known. Anything else is listed for your "
        + "confirmation and is not relinked unless you tick it. A relink cannot be undone."

    public static let confirmationHeading = "Needs your confirmation: these files have the expected name, but another fact differs from "
        + "what Lightroom recorded or is missing. None is ticked. A difference of whole hours in the capture time is usually a time-zone "
        + "or camera-clock change; it is shown, never accepted by itself."

    /// "2026-01-02 03:04:05" (the camera's wall clock, no zone), or "none".
    public static func time(_ milliseconds: Int64?) -> String {
        milliseconds.flatMap { FloatingCaptureTime.display(milliseconds: $0) } ?? "none"
    }

    /// "2 hours", "1 hour 5 minutes 3 seconds", "37 seconds".
    public static func duration(seconds: Int64) -> String {
        let total = abs(seconds)
        func unit(_ value: Int64, _ name: String) -> String? { value == 0 ? nil : "\(value) \(name)\(value == 1 ? "" : "s")" }
        let parts = [unit(total / 86_400, "day"), unit(total % 86_400 / 3600, "hour"), unit(total % 3600 / 60, "minute"), unit(total % 60, "second")]
            .compactMap { $0 }
        return parts.isEmpty ? "0 seconds" : parts.joined(separator: " ")
    }

    /// The capture-time line of a candidate that is not proven by its capture time; nil when it matches.
    public static func captureTimeLine(_ evidence: LightroomRelinkEvidence) -> String? {
        let lightroom = time(evidence.catalogCaptureTime)
        let file = time(evidence.fileCaptureTime)
        switch evidence.captureTime {
        case .match:
            return nil
        case .differs:
            let difference = evidence.captureDifferenceSeconds ?? 0
            let direction = difference > 0 ? "later" : "earlier"
            if let hours = evidence.wholeHourShift {
                let count = abs(hours)
                return "Capture time: Lightroom \(lightroom); this file \(file), exactly \(count) hour\(count == 1 ? "" : "s") \(direction) "
                    + "(usually a time-zone or camera-clock change)."
            }
            return "Capture time: Lightroom \(lightroom); this file \(file), \(duration(seconds: difference)) \(direction)."
        case .missingInFile:
            return "Capture time: Lightroom \(lightroom); this file records none."
        case .missingInCatalog:
            return "Capture time: Lightroom recorded none; this file \(file)."
        case .missingInBoth:
            return "Capture time: neither Lightroom nor this file records one."
        }
    }

    /// Every fact of `candidate` that is not proven, one line each, in the rule's order.
    public static func confirmationLines(_ candidate: LightroomRelinkCandidate) -> [String] {
        guard let evidence = candidate.evidence else { return [] }
        var lines: [String] = []
        if evidence.name == .differs { lines.append("Name: the file has another name than “\(candidate.original.fileName)”.") }
        let lightroomSize = "Lightroom \(candidate.original.width) × \(candidate.original.height)"
        switch evidence.dimensions {
        case .match: break
        case .differs: lines.append("Pixel size: \(lightroomSize); this file \(candidate.foundWidth ?? 0) × \(candidate.foundHeight ?? 0).")
        case .unknown: lines.append("Pixel size: \(lightroomSize); this file's size cannot be read.")
        }
        if let line = captureTimeLine(evidence) { lines.append(line) }
        if evidence.camera == .differs { lines.append("Camera: the file was made by another camera model than Lightroom recorded.") }
        return lines
    }

    /// The facts that were not proven, as the report names them ("capture time differs", …).
    public static func unprovenFacts(_ evidence: LightroomRelinkEvidence) -> [String] {
        var facts: [String] = []
        if evidence.name == .differs { facts.append("name differs") }
        switch evidence.dimensions {
        case .match: break
        case .differs: facts.append("pixel size differs")
        case .unknown: facts.append("pixel size unreadable")
        }
        switch evidence.captureTime {
        case .match: break
        case .differs:
            if let hours = evidence.wholeHourShift {
                facts.append("capture time differs by exactly \(abs(hours)) hour\(abs(hours) == 1 ? "" : "s")")
            } else {
                facts.append("capture time differs by \(duration(seconds: evidence.captureDifferenceSeconds ?? 0))")
            }
        case .missingInFile: facts.append("no capture time in the file")
        case .missingInCatalog: facts.append("no capture time in Lightroom")
        case .missingInBoth: facts.append("no capture time on either side")
        }
        if evidence.camera == .differs { facts.append("camera model differs") }
        return facts
    }

    /// How one binding was decided, for its line of the relink report.
    public static func decision(_ decidedBy: LightroomRelinkDecidedBy, evidence: LightroomRelinkEvidence) -> String {
        switch decidedBy {
        case .automatic:
            return evidence.camera == .match
                ? "matched automatically: name, pixel size, capture time and camera model"
                : "matched automatically: name, pixel size and capture time (camera model not compared)"
        case .user:
            return "confirmed by you: " + unprovenFacts(evidence).joined(separator: "; ")
        case .notConfirmed:
            return "not confirmed: " + unprovenFacts(evidence).joined(separator: "; ")
        }
    }

    /// The whole line of the relink report for one photo.
    public static func reportLine(_ line: LightroomRelinkReportLine) -> String {
        var parts: [String] = []
        switch line.outcome {
        case .relinked: parts.append("relinked")
        case .merged: parts.append(line.mergedIntoFileName.map { "added as a new version of \($0)" } ?? "added as a new version of a photo already in the catalog")
        case .skipped: parts.append("not relinked (no longer offline, not confirmed, or the file is another photo's changed original)")
        case .changedSinceCheck: parts.append("not relinked: the file changed after it was checked")
        case .notApplied: parts.append("left offline")
        }
        if let evidence = line.evidence, let decidedBy = line.decidedBy { parts.append(decision(decidedBy, evidence: evidence)) }
        if line.outcome == .merged {
            // Orchestrator decision 2: a merge keeps the head edit, not the steps that led to it.
            let steps = line.historySteps
            if line.editsKept, steps > 1 {
                parts.append("its \(steps) history steps made before the relink are collapsed into one step, “\(LightroomRelinkLabels.mergedEdits)”")
            } else if line.editsKept {
                parts.append("its edit made before the relink is kept as the step “\(LightroomRelinkLabels.mergedEdits)”")
            } else if steps > 0 {
                parts.append("its \(steps) history step\(steps == 1 ? "" : "s") made before the relink \(steps == 1 ? "is" : "are") not listed again "
                    + "(the photo was back at its imported settings)")
            }
            if line.stackNotKept > 0 { parts.append("its stack is full (\(StackLimits.maximumMembers) photos), so the new version is not stacked") }
        }
        return parts.joined(separator: " · ")
    }
}
