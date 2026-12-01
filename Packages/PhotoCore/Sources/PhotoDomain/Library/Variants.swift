import Foundation

// Virtual copies (S20c; S20 brief section 4; ADR-051 / U20-1, U20-3, U20-7). A virtual copy is a
// new variant of the same asset: same original, its own head, history, flag, rating and label.
// Creating copies is one `library_ops` command (`variant.create`, command kind
// `variant.createCopy`) on the one Library undo list; its undo is a Remove from Catalog tombstone
// of the copy (kept and reported when the copy was edited since).
//
// What a new copy starts with (U20-3, binding): the source's Saved develop settings (recipe bytes
// and accepted artifacts, shared by hash), rating, color label, keywords and title/caption (the
// descriptive set, through ``DescriptiveInheritance`` in PhotoCatalog: a no-op until S19c's
// descriptive sets exist in the catalog); the flag starts unflagged. It joins the source's stack
// (a new expanded stack when the source is not stacked) right after the source, and the
// collection being viewed when that is a collection or the quick collection.

/// Names of virtual copies (`variants.label`). A master's label is empty; copies are "Copy 1",
/// "Copy 2", … (the smallest unused number for that asset, counting every variant ever made of it,
/// removed ones included, because `variants_label` is unique per asset) until renamed.
public enum VirtualCopyNames {
    public static let prefix = "Copy "
    public static let maximumScalars = 256

    /// The first "Copy N" (N ≥ 1) that no variant of the asset uses.
    public static func next(used: Set<String>) -> String {
        var number = 1
        while used.contains(prefix + String(number)) { number += 1 }
        return prefix + String(number)
    }

    /// The stored spelling of a typed copy name (surrounding white space removed, NFC), or nil when
    /// it is empty, longer than 256 scalars or holds a control character.
    public static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        var count = 0
        for scalar in trimmed.unicodeScalars {
            count += 1
            if count > maximumScalars || scalar.value < 0x20 || scalar.value == 0x7F { return nil }
        }
        return count >= 1 ? trimmed : nil
    }
}

/// Labels of virtual copy commands and of the copy's first history step.
public enum VirtualCopyLabels {
    /// The copy's first history event: "Virtual Copy of IMG_0042.CR3".
    public static func history(fileName: String) -> String {
        LibraryOpLabels.bounded("Virtual Copy of \(fileName.isEmpty ? "Photo" : fileName)")
    }

    /// "Create Virtual Copy" for one photo, "Create Virtual Copies (12 Photos)" for several.
    public static func create(count: Int) -> String {
        count == 1 ? "Create Virtual Copy" : "Create Virtual Copies (\(MetadataLabels.photos(count)))"
    }

    public static func rename(from: String, to: String) -> String {
        LibraryOpLabels.bounded("Rename Virtual Copy \(LibraryOpLabels.quoted(from)) to \(LibraryOpLabels.quoted(to))")
    }

    /// The Remove from Catalog dialog when masters with copies are among the photos (U20-7).
    public static func removalQuestion(fileName: String?, photos: Int, copies: Int) -> String {
        if copies == 0 {
            return photos == 1 ? "Remove 1 photo from the catalog?" : "Remove \(photos) photos from the catalog?"
        }
        let copyText = copies == 1 ? "its virtual copy" : "its \(copies) virtual copies"
        if photos == 1, let fileName {
            return "Remove \(fileName) and \(copyText) from the catalog?"
        }
        let theirs = copies == 1 ? "1 virtual copy" : "\(copies) virtual copies"
        return "Remove \(photos == 1 ? "1 photo" : "\(photos) photos") and \(theirs) from the catalog?"
    }
}

/// What one new copy needs, chosen by the application when the command is planned (so a retry
/// carries the same IDs): the source variant, the copy's first revision and history event, and the
/// stack it creates when the source is not stacked (unused otherwise).
public struct VariantCopyRequest: Sendable, Hashable, Codable {
    public let source: VariantID
    public let revision: RevisionID
    public let event: HistoryEventID
    public let stack: StackID

    public init(source: VariantID, revision: RevisionID = RevisionID(), event: HistoryEventID = HistoryEventID(), stack: StackID = StackID()) {
        self.source = source
        self.revision = revision
        self.event = event
        self.stack = stack
    }
}

/// What the catalog recorded for one new copy (`commands.result` of its chunk; V104/V105 read it).
public struct CreatedCopy: Sendable, Hashable, Codable {
    public let itemIndex: Int
    public let variant: VariantID
    public let source: VariantID
    /// The source's Saved head that was copied (`variants.copy_of_revision`).
    public let sourceRevision: RevisionID
    public let revision: RevisionID
    public let label: String
    /// The stack the copy joined (the source's, or a new one) and its position there.
    public let stack: StackID
    public let stackPosition: Int
    /// True when the copy joined the op's collection.
    public let joinedCollection: Bool
    /// True when the descriptive set (keywords, title, caption) was copied too (S19c catalogs).
    public let descriptiveCopied: Bool

    public init(
        itemIndex: Int, variant: VariantID, source: VariantID, sourceRevision: RevisionID, revision: RevisionID, label: String, stack: StackID,
        stackPosition: Int, joinedCollection: Bool, descriptiveCopied: Bool
    ) {
        self.itemIndex = itemIndex
        self.variant = variant
        self.source = source
        self.sourceRevision = sourceRevision
        self.revision = revision
        self.label = label
        self.stack = stack
        self.stackPosition = stackPosition
        self.joinedCollection = joinedCollection
        self.descriptiveCopied = descriptiveCopied
    }
}

/// One variant as the commands of this slice read it (rename, removal of masters with copies).
public struct VariantRecord: Sendable, Hashable {
    public let variantID: VariantID
    public let assetID: AssetID
    /// "" for a master.
    public let label: String
    public let copyOf: VariantID?
    public let removed: Bool
    public let fileName: String

    public init(variantID: VariantID, assetID: AssetID, label: String, copyOf: VariantID?, removed: Bool, fileName: String) {
        self.variantID = variantID
        self.assetID = assetID
        self.label = label
        self.copyOf = copyOf
        self.removed = removed
        self.fileName = fileName
    }

    public var isVirtualCopy: Bool { copyOf != nil }
}

/// The grid and filmstrip badges of virtual copies and stacks (S20 brief sections 4.3 and 5.2):
/// a glyph and text, never color only, and the same words in the accessibility value.
public enum VariantBadges {
    public struct Badge: Sendable, Hashable {
        public let text: String
        public let accessibility: String
    }

    /// - A copy: "⧉ Copy 1" ("virtual copy Copy 1"). A master with copies: "⧉ 1/3" ("master of
    ///   3 variants").
    /// - An active stack: collapsed top "▤ 3" ("stack of 3, collapsed"); expanded "▤ 1 of 3"
    ///   ("stack 1 of 3"); `flat` (a filter is active, or a collection is shown) "▤ 2/5"
    ///   ("stack member 2 of 5").
    public static func badge(label: String, isCopy: Bool, variantCount: Int, stack: StackMembership?, flat: Bool) -> Badge? {
        var texts: [String] = []
        var spoken: [String] = []
        if isCopy {
            let name = label.isEmpty ? "Copy" : label
            texts.append("⧉ \(name)")
            spoken.append("virtual copy \(name)")
        } else if variantCount > 1 {
            texts.append("⧉ 1/\(variantCount)")
            spoken.append("master of \(variantCount) variants")
        }
        if let stack, stack.isActive {
            let position = stack.liveIndex + 1
            if flat {
                texts.append("▤ \(position)/\(stack.liveCount)")
                spoken.append("stack member \(position) of \(stack.liveCount)")
            } else if stack.collapsed {
                texts.append("▤ \(stack.liveCount)")
                spoken.append("stack of \(stack.liveCount), collapsed")
            } else {
                texts.append("▤ \(position) of \(stack.liveCount)")
                spoken.append("stack \(position) of \(stack.liveCount)")
            }
        }
        guard !texts.isEmpty else { return nil }
        return Badge(text: texts.joined(separator: " "), accessibility: spoken.joined(separator: ", "))
    }
}
