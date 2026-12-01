import Foundation

// Metadata templates (S19c; S19 brief sections 2.4 and 4): a named set of field values and
// keywords that is applied to the frozen selection as one descriptive batch. Canonical body
// bytes, version 1 (written and strictly decoded by PhotoParsers):
//
//     {"fields":{"copyright":{"value":"© …"}},"keywords":["<uuid>",…],"v":1}
//
// A field in the body is set on every target (an empty value sets it explicitly empty); a field
// that is not in the body is left alone. Keywords are added, never removed.

public enum MetadataTemplateEntityKind: EntityKind { public static let kindName = "metadata template" }
public typealias MetadataTemplateID = EntityID<MetadataTemplateEntityKind>

/// What a template sets.
public struct MetadataTemplateBody: Sendable, Hashable {
    public static let formatVersion = 1
    public static let maximumByteCount = 65536

    public let fields: [DescriptiveField: String]
    public let keywords: [KeywordID]

    public init(fields: [DescriptiveField: String] = [:], keywords: [KeywordID] = []) throws(PhotoError) {
        // The same bounds as a descriptive set: a template is a set to merge into each photo's.
        let checked = try DescriptiveSet(fields: fields, keywords: keywords)
        self.fields = checked.fields
        self.keywords = checked.keywords
    }

    public var isEmpty: Bool { fields.isEmpty && keywords.isEmpty }

    /// The change applying the template makes (nil for an empty template: nothing to apply).
    public func patch() throws(PhotoError) -> DescriptivePatch? {
        guard !isEmpty else { return nil }
        return try DescriptivePatch(set: fields, addKeywords: keywords)
    }
}

/// `metadata_templates` row.
public struct MetadataTemplate: Sendable, Hashable, Identifiable {
    /// `metadata_templates.name`: 1…256 characters, unique among live templates by lookup key.
    public static let maximumNameScalars = 256

    public let id: MetadataTemplateID
    public let name: String
    /// Starts at 1 and increases with every saved change of the body or the name.
    public let version: Int
    public let body: MetadataTemplateBody
    public let bodyHash: SHA256Digest

    public init(id: MetadataTemplateID, name: String, version: Int, body: MetadataTemplateBody, bodyHash: SHA256Digest) {
        self.id = id
        self.name = name
        self.version = version
        self.body = body
        self.bodyHash = bodyHash
    }

    /// The stored spelling of a typed template name (the keyword-name rule).
    public static func normalizedName(_ text: String) -> String? {
        KeywordName.normalized(text)
    }

    public static func nameKey(_ name: String) -> String {
        KeywordName.lookup(name)
    }
}
