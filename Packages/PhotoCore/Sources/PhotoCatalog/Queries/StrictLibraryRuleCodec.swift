import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The production ``LibraryRuleCodec``: PhotoParsers' strict rule decoder and canonical writer
/// mapped to Domain values (S19a; the same arrangement as ``StrictRecipeCodec``). PhotoParsers
/// depends on no project module, so the mapping lives here.
///
/// Errors: at write every rejection is `invalidInput` (nothing is stored). At read a rule this
/// build cannot evaluate (a newer version, field, operator or scope) is `unsupportedOperation`:
/// the caller shows "needs a newer TruongRoom" and no photos, never a partial evaluation; any
/// other rejection is `integrityFailure`.
public struct StrictLibraryRuleCodec: LibraryRuleCodec {
    public init() {}

    public func encode(_ rule: LibraryRule) throws(PhotoError) -> Data {
        try rule.validate()
        let bytes = LibraryRuleWriter.encode(Self.parsed(rule))
        guard bytes.count <= LibraryRule.maximumByteCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "filter rule is \(bytes.count) bytes; at most \(LibraryRule.maximumByteCount) allowed")
        }
        // The write-time self-consistency gate: the strict decoder must return the same rule.
        let data = Data(bytes)
        let decoded = try decode(data, context: .write)
        guard decoded == rule else {
            throw PhotoError(.invalidInput, safeDiagnostic: "filter rule does not survive a strict decode")
        }
        return data
    }

    public func decode(_ bytes: Data, context: LibraryRuleDecodeContext) throws(PhotoError) -> LibraryRule {
        let parsed: ParsedLibraryRule
        do {
            parsed = try LibraryRuleDecoder.decode([UInt8](bytes))
        } catch {
            throw Self.map((error as Any) as? ParseFailure, context: context)
        }
        let rule = try Self.rule(parsed)
        // The decoder enforces the same bounds; a disagreement is this build's defect, reported
        // as a rejection instead of a rule that later fails to compile.
        do {
            try rule.validate()
        } catch {
            throw PhotoError(context == .write ? .invalidInput : .integrityFailure, safeDiagnostic: "filter rule is outside the version 1 bounds")
        }
        return rule
    }

    static func map(_ failure: ParseFailure?, context: LibraryRuleDecodeContext) -> PhotoError {
        let reason = failure?.description ?? "unknown parser failure"
        switch context {
        case .write:
            return PhotoError(.invalidInput, safeDiagnostic: "filter rule rejected by the strict decoder: \(reason)")
        case .read:
            if failure?.kind == .unsupported {
                return PhotoError(.unsupportedOperation, safeDiagnostic: "filter rule needs a newer build: \(reason)")
            }
            return PhotoError(.integrityFailure, safeDiagnostic: "stored filter rule rejected by the strict decoder: \(reason)")
        }
    }

    // MARK: Domain → parsed

    static func parsed(_ rule: LibraryRule) -> ParsedLibraryRule {
        var nodes: [ParsedLibraryRuleNode] = []
        for node in rule.rules {
            switch node {
            case .group(let nested): nodes.append(.group(parsed(nested)))
            case .condition(let condition): nodes.append(.condition(parsed(condition)))
            }
        }
        return ParsedLibraryRule(match: rule.match.rawValue, rules: nodes)
    }

    static func parsed(_ condition: LibraryCondition) -> ParsedLibraryCondition {
        switch condition {
        case .pick(let pick): .pick(pick.storedValue)
        case .rating(let comparison, let rating): .rating(op: comparison.rawValue, stars: rating.stars)
        case .colorLabel(let labels): .colorLabel(labels.map(\.rawValue))
        case .edited(let edited): .edited(edited)
        case .availability(let values): .availability(values.map(\.rawValue))
        case .fileType(let types): .fileType(types.map(\.rawValue))
        case .camera(let name): .name(field: "camera", parsed(name))
        case .lens(let name): .name(field: "lens", parsed(name))
        case .iso(let lower, let upper): .iso(lower: lower, upper: upper)
        case .focalLength(let lower, let upper): .focalLength(lower: lower, upper: upper)
        case .captureTime(let lower, let upper): .captureTime(lower: lower, upper: upper)
        case .text(let match, let text, let scope): .text(op: match.rawValue, text: text, scope: scope.map(\.rawValue))
        case .keyword(.anyOf(let ids)): .keyword(op: "anyOf", ids: ids.map(\.description))
        case .keyword(.allOf(let ids)): .keyword(op: "allOf", ids: ids.map(\.description))
        case .keyword(.noneOf(let ids)): .keyword(op: "noneOf", ids: ids.map(\.description))
        case .keyword(.empty(let empty)): .keywordEmpty(empty)
        case .virtualCopy(let copy): .virtualCopy(copy)
        }
    }

    static func parsed(_ name: LibraryNameCondition) -> ParsedLibraryName {
        switch name {
        case .equals(let text): .equals(text)
        case .anyOf(let texts): .anyOf(Array(texts))
        case .empty(let empty): .empty(empty)
        }
    }

    // MARK: Parsed → Domain

    static func rule(_ parsed: ParsedLibraryRule) throws(PhotoError) -> LibraryRule {
        guard let match = LibraryRuleMatch(rawValue: parsed.match) else { throw unmapped("match") }
        var nodes: [LibraryRuleNode] = []
        for node in parsed.rules {
            switch node {
            case .group(let nested): nodes.append(.group(try rule(nested)))
            case .condition(let condition): nodes.append(.condition(try self.condition(condition)))
            }
        }
        return LibraryRule(match: match, rules: nodes)
    }

    static func condition(_ parsed: ParsedLibraryCondition) throws(PhotoError) -> LibraryCondition {
        switch parsed {
        case .pick(let value):
            guard let pick = Pick(storedValue: value) else { throw unmapped("pick") }
            return .pick(pick)
        case .rating(let op, let stars):
            guard let comparison = LibraryRatingComparison(rawValue: op) else { throw unmapped("rating operator") }
            return .rating(comparison, try Rating(stars))
        case .colorLabel(let values):
            var labels = Set<ColorLabel>()
            for value in values {
                guard let label = ColorLabel(rawValue: value) else { throw unmapped("color label") }
                labels.insert(label)
            }
            return .colorLabel(labels)
        case .edited(let edited):
            return .edited(edited)
        case .virtualCopy(let copy):
            return .virtualCopy(copy)
        case .availability(let values):
            var result = Set<LocationAvailability>()
            for value in values {
                guard let availability = LocationAvailability(rawValue: value) else { throw unmapped("availability") }
                result.insert(availability)
            }
            return .availability(result)
        case .fileType(let values):
            var types = Set<LibraryFileType>()
            for value in values {
                guard let type = LibraryFileType(rawValue: value) else { throw unmapped("file type") }
                types.insert(type)
            }
            return .fileType(types)
        case .name(let field, let name):
            let mapped: LibraryNameCondition = switch name {
            case .equals(let text): .equals(text)
            case .anyOf(let texts): .anyOf(Set(texts))
            case .empty(let empty): .empty(empty)
            }
            switch field {
            case "camera": return .camera(mapped)
            case "lens": return .lens(mapped)
            default: throw unmapped("name field")
            }
        case .iso(let lower, let upper):
            return .iso(lower: lower, upper: upper)
        case .focalLength(let lower, let upper):
            return .focalLength(lower: lower, upper: upper)
        case .captureTime(let lower, let upper):
            return .captureTime(lower: lower, upper: upper)
        case .text(let op, let text, let scope):
            guard let match = LibraryTextMatch(rawValue: op) else { throw unmapped("text operator") }
            var scopes = Set<LibraryTextScope>()
            for value in scope {
                guard let mapped = LibraryTextScope(rawValue: value) else { throw unmapped("text scope") }
                scopes.insert(mapped)
            }
            return .text(match, text, scope: scopes)
        case .keyword(let op, let texts):
            var ids = Set<KeywordID>()
            for text in texts {
                do {
                    ids.insert(try KeywordID(string: text))
                } catch {
                    throw unmapped("keyword ID")
                }
            }
            switch op {
            case "anyOf": return .keyword(.anyOf(ids))
            case "allOf": return .keyword(.allOf(ids))
            case "noneOf": return .keyword(.noneOf(ids))
            default: throw unmapped("keyword operator")
            }
        case .keywordEmpty(let empty):
            return .keyword(.empty(empty))
        }
    }

    /// The decoder validated every token against the same lists, so this means the two modules
    /// disagree (a defect of this build), never a property of the bytes.
    private static func unmapped(_ what: String) -> PhotoError {
        PhotoError(.integrityFailure, safeDiagnostic: "filter rule \(what) has no domain value in this build")
    }
}
