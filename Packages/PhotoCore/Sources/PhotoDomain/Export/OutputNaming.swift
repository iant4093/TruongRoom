import Foundation

/// Output file names (S06 brief section 4.2; ADR-045 item 1; document 32):
///
/// - template `{originalStem}` (+ `-{variantLabel}` for non-main variants, S20) + `.jpg`/`.tif`;
/// - sanitizing: Unicode NFC; `/`, `:`, NUL and control characters become `_`; leading dots are
///   stripped; the whole name is capped at 255 UTF-8 bytes by truncating the stem on a grapheme
///   boundary (before the suffix and the extension); an empty stem becomes `photo`;
/// - collision key: NFC plus case folding, because APFS is case- and normalization-insensitive
///   by default (`IMG_0001.JPG` next to a CR3 collides with `IMG_0001.jpg`);
/// - Create Unique: `IMG_0001-2.jpg`, `-3`, … (Lightroom style, ADR-045); the suffix is captured
///   once and stays stable across retries; existing files are never overwritten.
///
/// The only temporary name the export code creates in a destination is
/// `.truongroom-export-<item token>-a<attempt>.partial`, and the only files it ever removes
/// there are its own items' temporaries.
public enum OutputNaming {
    public static let maximumNameBytes = 255
    public static let partialPrefix = ".truongroom-export-"
    public static let partialSuffix = ".partial"
    public static let emptyStemReplacement = "photo"

    /// The stem of an original's file name: the last path component without its extension.
    public static func originalStem(ofRelativePath path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty ? name : stem
    }

    /// The stem of a variant's output (S20c; document 32): the original's stem for a master,
    /// `{originalStem}-{variantLabel}` for a virtual copy ("IMG_0042-Copy 1", "IMG_0042-B&W").
    /// Sanitizing and the 255-byte cap apply to the whole stem afterwards.
    public static func variantStem(originalStem: String, variantLabel: String) -> String {
        variantLabel.isEmpty ? originalStem : "\(originalStem)-\(variantLabel)"
    }

    /// NFC, illegal characters replaced, leading dots stripped; never empty.
    public static func sanitizedStem(_ stem: String) -> String {
        let normalized = stem.precomposedStringWithCanonicalMapping
        var output = ""
        for scalar in normalized.unicodeScalars {
            let value = scalar.value
            if scalar == "/" || scalar == ":" || value == 0 || value < 0x20 || value == 0x7F
                || (0x80...0x9F).contains(value) || value == 0x2028 || value == 0x2029 {
                output.unicodeScalars.append("_")
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        // Trim and strip leading dots until neither applies (" .x" must not become ".x", which
        // every candidate would then refuse as a hidden final name).
        output = output.trimmingCharacters(in: .whitespaces)
        while output.hasPrefix(".") {
            output.removeFirst()
            output = output.trimmingCharacters(in: .whitespaces)
        }
        return output.isEmpty ? emptyStemReplacement : output
    }

    /// The `n`-th candidate (`n == 1` is the plain name, then `-2`, `-3`, …), capped at 255 UTF-8
    /// bytes by truncating the stem on a grapheme boundary.
    public static func candidate(stem: String, suffix n: Int, fileExtension: String) -> String {
        let clean = sanitizedStem(stem)
        let tail = (n > 1 ? "-\(n)" : "") + "." + fileExtension
        let budget = maximumNameBytes - tail.utf8.count
        var kept = ""
        var used = 0
        for character in clean {
            let size = String(character).utf8.count
            if used + size > budget { break }
            kept.append(character)
            used += size
        }
        if kept.isEmpty { kept = emptyStemReplacement }
        return kept + tail
    }

    /// The uniqueness key of a name in one destination folder: NFC plus case folding.
    public static func collisionKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    /// The key of a name below an optional relative subfolder (S21 "subfolder"/"same folder as
    /// original"; nil in S06): `<subpath>/<name>` keyed as one string.
    public static func collisionKey(_ name: String, subpath: String?) -> String {
        guard let subpath, !subpath.isEmpty else { return collisionKey(name) }
        return collisionKey(subpath + "/" + name)
    }

    /// The temporary name of one item attempt.
    public static func partialName(itemToken: UUID, attempt: Int) -> String {
        "\(partialPrefix)\(itemToken.uuidString.lowercased())-a\(attempt)\(partialSuffix)"
    }

    /// True for exactly the export temporary pattern (any token and attempt).
    public static func isOwnPartialName(_ name: String) -> Bool {
        partialToken(name) != nil
    }

    /// The item token and attempt of an export temporary name, or nil.
    public static func partialToken(_ name: String) -> (token: UUID, attempt: Int)? {
        guard name.hasPrefix(partialPrefix), name.hasSuffix(partialSuffix) else { return nil }
        let middle = name.dropFirst(partialPrefix.count).dropLast(partialSuffix.count)
        // <36-char uuid>-a<digits>
        guard middle.count >= 39 else { return nil }
        let uuidText = String(middle.prefix(36))
        let rest = middle.dropFirst(36)
        guard rest.hasPrefix("-a"), let attempt = Int(rest.dropFirst(2)), attempt >= 0,
              String(attempt) == String(rest.dropFirst(2)), let token = UUID(uuidString: uuidText),
              uuidText == uuidText.lowercased()
        else { return nil }
        return (token, attempt)
    }

    /// A final name the export code may never use: its own temporary pattern, an empty or
    /// dot-leading name, a path, or more than 255 UTF-8 bytes.
    public static func isRefusedFinalName(_ name: String) -> Bool {
        name.isEmpty || name.hasPrefix(".") || name.contains("/") || name.contains("\0")
            || name.utf8.count > maximumNameBytes || isOwnPartialName(name)
    }

    /// Allocates the first free candidate: `1` (no suffix), then `2`, `3`, … up to `limit`.
    /// `isTaken` receives the collision key. Returns the name and its suffix (nil for none).
    public static func allocate(
        stem: String, fileExtension: String, limit: Int = 10_000, isTaken: (String) throws -> Bool
    ) rethrows -> (name: String, suffix: Int?)? {
        for n in 1...max(1, limit) {
            let name = candidate(stem: stem, suffix: n, fileExtension: fileExtension)
            if try !isTaken(collisionKey(name)) { return (name, n > 1 ? n : nil) }
        }
        return nil
    }
}
