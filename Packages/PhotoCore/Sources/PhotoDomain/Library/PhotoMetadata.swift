import Foundation

// Flags, ratings and color labels (S05a brief sections 2.1–2.3; ADR-041). They are per
// variant and stored on immutable revisions (`revisions.pick/rating/color_label`, migration
// v4): a change is a new revision that copies the base revision's recipe bytes verbatim, so
// render, preview and job keys (recipe and artifact hashes, document 17) never change.

/// `revisions.pick`: −1 rejected, 0 unflagged, 1 picked (Lightroom's encoding as recalled;
/// Q12 verifies `Adobe_images.pick`).
public enum Pick: Int, Sendable, Hashable, CaseIterable, Codable {
    case rejected = -1
    case unflagged = 0
    case picked = 1

    /// The value stored in batches and intents: "picked", "unflagged", "rejected".
    public var storedValue: String {
        switch self {
        case .rejected: "rejected"
        case .unflagged: "unflagged"
        case .picked: "picked"
        }
    }

    public init?(storedValue: String) {
        guard let match = Self.allCases.first(where: { $0.storedValue == storedValue }) else { return nil }
        self = match
    }

    /// Menu and accessibility wording (Photo ▸ Set Flag ▸ Flagged / Unflagged / Rejected).
    public var displayName: String {
        switch self {
        case .rejected: "Rejected"
        case .unflagged: "Unflagged"
        case .picked: "Picked"
        }
    }
}

/// `revisions.rating`: 0 (no rating) … 5 stars.
public struct Rating: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public static let range = 0...5
    public static let none = Rating(unchecked: 0)

    public let stars: Int

    public init(_ stars: Int) throws(PhotoError) {
        guard Self.range.contains(stars) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "rating must be 0...5, got \(stars)")
        }
        self.stars = stars
    }

    private init(unchecked stars: Int) {
        self.stars = stars
    }

    /// Every rating 0…5.
    public static let all: [Rating] = Rating.range.map { Rating(unchecked: $0) }

    public static func < (lhs: Rating, rhs: Rating) -> Bool { lhs.stars < rhs.stars }
    public var description: String { String(stars) }

    /// "★★★" (empty at 0).
    public var starText: String { String(repeating: "★", count: stars) }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(Int.self)
        guard Self.range.contains(value) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "rating out of range"))
        }
        stars = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(stars)
    }
}

/// `revisions.color_label`: one of five slots. Slots, not names, are stored; display names
/// come from the label set (S05a ships Lightroom Classic's default names; C5a-13).
public enum ColorLabel: String, Sendable, Hashable, CaseIterable, Codable {
    case none
    case red
    case yellow
    case green
    case blue
    case purple

    /// "Red" … "Purple"; "None" for no label.
    public var displayName: String {
        switch self {
        case .none: "None"
        case .red: "Red"
        case .yellow: "Yellow"
        case .green: "Green"
        case .blue: "Blue"
        case .purple: "Purple"
        }
    }

    /// The letter on the grid chip, so a label is never shown by color alone (R/Y/G/B/P).
    public var initial: String {
        self == .none ? "" : String(displayName.prefix(1))
    }

    /// Keys 6/7/8/9 → Red/Yellow/Green/Blue; Purple has no key (document 02).
    public static func forDigit(_ digit: Int) -> ColorLabel? {
        switch digit {
        case 6: .red
        case 7: .yellow
        case 8: .green
        case 9: .blue
        default: nil
        }
    }
}

/// A variant's flag, rating and color label at one revision.
public struct PhotoMetadata: Sendable, Hashable, Codable {
    public var pick: Pick
    public var rating: Rating
    public var colorLabel: ColorLabel

    public init(pick: Pick = .unflagged, rating: Rating = .none, colorLabel: ColorLabel = .none) {
        self.pick = pick
        self.rating = rating
        self.colorLabel = colorLabel
    }

    /// The import default: unflagged, no rating, no label.
    public static let unmarked = PhotoMetadata()

    /// Accessibility wording, never color-only: "picked, 3 of 5 stars, red label".
    public var accessibilityText: String {
        var parts: [String] = []
        switch pick {
        case .picked: parts.append("picked")
        case .rejected: parts.append("rejected")
        case .unflagged: break
        }
        if rating.stars > 0 { parts.append("\(rating.stars) of 5 stars") }
        if colorLabel != .none { parts.append("\(colorLabel.displayName.lowercased()) label") }
        return parts.joined(separator: ", ")
    }
}

/// The three metadata fields a batch can set.
public enum MetadataField: String, Sendable, Hashable, CaseIterable, Codable {
    case pick
    case rating
    case colorLabel
}

/// One value to set: the payload of a `metadata.set` batch.
public enum MetadataValue: Sendable, Hashable {
    case pick(Pick)
    case rating(Rating)
    case colorLabel(ColorLabel)

    public var field: MetadataField {
        switch self {
        case .pick: .pick
        case .rating: .rating
        case .colorLabel: .colorLabel
        }
    }

    /// The canonical stored text: "picked" / "3" / "red".
    public var storedValue: String {
        switch self {
        case .pick(let pick): pick.storedValue
        case .rating(let rating): String(rating.stars)
        case .colorLabel(let label): label.rawValue
        }
    }

    /// Parses `field` + `storedValue` (batches, intents, the verifier's mirror).
    public init(field: MetadataField, storedValue: String) throws(PhotoError) {
        switch field {
        case .pick:
            guard let pick = Pick(storedValue: storedValue) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "unknown flag value")
            }
            self = .pick(pick)
        case .rating:
            guard storedValue.count == 1, let stars = Int(storedValue) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "unknown rating value")
            }
            self = .rating(try Rating(stars))
        case .colorLabel:
            guard let label = ColorLabel(rawValue: storedValue) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "unknown color label value")
            }
            self = .colorLabel(label)
        }
    }

    /// The metadata after setting this value.
    public func applied(to metadata: PhotoMetadata) -> PhotoMetadata {
        var result = metadata
        switch self {
        case .pick(let pick): result.pick = pick
        case .rating(let rating): result.rating = rating
        case .colorLabel(let label): result.colorLabel = label
        }
        return result
    }

    /// True when `metadata` already has this value (the item is `unchanged`).
    public func holds(in metadata: PhotoMetadata) -> Bool {
        applied(to: metadata) == metadata
    }

    /// The step's name: "Flag Picked", "Rating 3 Stars", "Color Label Red", "Rating Cleared".
    public var label: String {
        switch self {
        case .pick(.picked): "Flag Picked"
        case .pick(.rejected): "Flag Rejected"
        case .pick(.unflagged): "Flag Cleared"
        case .rating(let rating) where rating.stars == 0: "Rating Cleared"
        case .rating(let rating): "Rating \(rating.stars) Star\(rating.stars == 1 ? "" : "s")"
        case .colorLabel(.none): "Color Label Cleared"
        case .colorLabel(let label): "Color Label \(label.displayName)"
        }
    }
}

extension MetadataValue: Codable {
    enum CodingKeys: String, CodingKey {
        case field
        case value
    }

    /// `{"field":"rating","value":"3"}` inside a command intent.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(field, forKey: .field)
        try container.encode(storedValue, forKey: .value)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let field = try container.decode(MetadataField.self, forKey: .field)
        let value = try container.decode(String.self, forKey: .value)
        do {
            self = try MetadataValue(field: field, storedValue: value)
        } catch {
            throw DecodingError.dataCorruptedError(forKey: .value, in: container, debugDescription: "invalid metadata value")
        }
    }
}

/// What a batch acts on (`batches.scope`): the frozen Library selection, or Develop's active
/// photo (U5a-2: Develop keys affect only the active photo).
public enum BatchScope: String, Sendable, Hashable, CaseIterable, Codable {
    case selection
    case active
}

/// `batches.role`: a batch applies a change, or undoes/redoes an applied batch as one unit
/// from the Library undo list (ADR-041 item 1; ADR-048: one generic Library undo list).
public enum BatchRole: String, Sendable, Hashable, CaseIterable, Codable {
    case apply
    case undo
    case redo
}

/// `batch_items.status` (S05a brief section 2.4).
public enum BatchItemStatus: String, Sendable, Hashable, CaseIterable, Codable {
    /// A new revision with the value (apply).
    case applied
    /// The value already held: no revision, no history event (apply).
    case unchanged
    /// The head moved back to the item's `before` (an undo event; Library ⌘Z).
    case reverted
    /// The head moved forward to the item's `after` again (a redo event; Library ⇧⌘Z).
    case reapplied
    /// Already in the requested state (for example undone in Develop): nothing changed.
    case skipped
    /// The photo changed since the batch: left unchanged and reported, never overwritten.
    case conflict

    /// Statuses that moved the head (`before_revision <> after_revision`).
    public var movesHead: Bool {
        switch self {
        case .applied, .reverted, .reapplied: true
        case .unchanged, .skipped, .conflict: false
        }
    }
}

/// `batches.kind` values. The column is an open, bounded token (S19 prep C19-1: later slices
/// add kinds such as descriptive metadata without a table rebuild); S05a writes only these.
public enum BatchKindName {
    public static let metadataSet = "metadata.set"
    /// S04b: a decoder upgrade (each target re-pinned to its file's current default decoder).
    public static let decoderUpgrade = "decoder.upgrade"

    /// S04b: kinds whose items create revisions with new recipe bytes (a Library undo/redo of one
    /// moves heads to revisions with other recipes; predictions must reload them).
    public static func changesRecipe(_ kind: String) -> Bool {
        kind == decoderUpgrade
    }
}

/// Labels that state a batch's scope with immutable counts (document 02; document 15).
public enum MetadataLabels {
    /// "Rating 3 Stars (50 Photos)": the batch and Edit ▸ Undo titles.
    public static func batch(_ value: MetadataValue, count: Int) -> String {
        "\(value.label) (\(photos(count)))"
    }

    /// The history event of each item: "Rating 3 Stars", or "Rating 3 Stars (batch of 50)".
    public static func event(_ value: MetadataValue, count: Int) -> String {
        count == 1 ? value.label : "\(value.label) (batch of \(count))"
    }

    /// "1 Photo" / "50 Photos".
    public static func photos(_ count: Int) -> String {
        count == 1 ? "1 Photo" : "\(count) Photos"
    }

    /// The 2 s footer feedback: "Rated 50 photos: 3 stars", "Flagged 1 photo as picked".
    public static func feedback(_ value: MetadataValue, count: Int) -> String {
        let noun = count == 1 ? "1 photo" : "\(count) photos"
        switch value {
        case .pick(.picked): return "Flagged \(noun) as picked"
        case .pick(.rejected): return "Flagged \(noun) as rejected"
        case .pick(.unflagged): return "Removed the flag from \(noun)"
        case .rating(let rating) where rating.stars == 0: return "Removed the rating from \(noun)"
        case .rating(let rating): return "Rated \(noun): \(rating.stars) star\(rating.stars == 1 ? "" : "s")"
        case .colorLabel(.none): return "Removed the color label from \(noun)"
        case .colorLabel(let label): return "Labeled \(noun) \(label.displayName.lowercased())"
        }
    }

    /// "Undo Rating 3 Stars (50 Photos)" / "Redo …" history labels of Library undo/redo batches.
    public static func undo(_ batchLabel: String) -> String { "Undo \(batchLabel)" }
    public static func redo(_ batchLabel: String) -> String { "Redo \(batchLabel)" }
}
