/// Canonical lens-name words for exact-identity matching (S17a brief section 3; document 11
/// "Lens sources after Q15 and Q15b").
///
/// The word split is the one the Lensfun manual documents (page `el_lens`): three character
/// classes — digits, punctuation and everything else; a word is a run of one class. Digits
/// absorb "."; a trailing ".0" is dropped ("2.0" is "2"). A word that is a single punctuation
/// character, or a lone "f", is ignored; "+" and "*" are kept. Case is ignored.
///
/// Unlike Lensfun's own fuzzy matcher, this project compares the **ordered** word lists for
/// **equality**. The only allowed difference is a leading maker name: Canon writes
/// "RF100-400mm F5.6-8 IS USM" where the database stores "Canon RF 100-400mm F5.6-8 IS USM".
/// There is no subset, reordering or similarity score, so "YN33mm F/1.4R DA DSM" never equals
/// the different "…F/1.4S…" model. Canon's numeric LensType is never an input.
public enum LensIdentityTokens {
    /// Names longer than this are not tokenized (no identity): EXIF text is untrusted input.
    public static let maximumNameBytes = 256

    /// The canonical ordered word list; empty for an empty or over-long name.
    public static func words(_ name: String) -> [String] {
        let bytes = Array(name.utf8)
        guard bytes.count <= maximumNameBytes else { return [] }
        var words: [String] = []
        var index = 0
        while index < bytes.count {
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
            guard index < bytes.count else { break }
            let start = index
            var end: Int
            index += 1
            if isDigit(bytes[start]) {
                while index < bytes.count, isDigit(bytes[index]) || bytes[index] == 0x2E { index += 1 }
                end = index
                if end - start >= 2, bytes[end - 2] == 0x2E, bytes[end - 1] == 0x30 { end -= 2 }
            } else if isPunctuation(bytes[start]) {
                while index < bytes.count, isPunctuation(bytes[index]) { index += 1 }
                end = index
            } else {
                while index < bytes.count, !isSpace(bytes[index]), !isDigit(bytes[index]), !isPunctuation(bytes[index]) { index += 1 }
                end = index
            }
            if index - start == 1 {
                let byte = bytes[start]
                let lonePunctuation = isPunctuation(byte) && byte != 0x2A && byte != 0x2B   // "*" and "+" stay
                if lonePunctuation || byte == 0x46 || byte == 0x66 { continue }           // a lone "F" or "f"
            }
            words.append(String(decoding: bytes[start..<end], as: UTF8.self).lowercased())
        }
        return words
    }

    /// Whether an EXIF lens name and a database (or profile) lens name are the same model:
    /// equal word lists, or equal after removing one leading maker name from either side.
    public static func sameModel(_ exifName: String, _ profileName: String, makers: [String]) -> Bool {
        let exif = words(exifName)
        let profile = words(profileName)
        guard !exif.isEmpty, !profile.isEmpty else { return false }
        if exif == profile { return true }
        for maker in makers {
            let makerWords = words(maker)
            guard !makerWords.isEmpty else { continue }
            let profileRest = profile.starts(with: makerWords) ? Array(profile.dropFirst(makerWords.count)) : profile
            let exifRest = exif.starts(with: makerWords) ? Array(exif.dropFirst(makerWords.count)) : exif
            if !profileRest.isEmpty, profileRest == exifRest { return true }
        }
        return false
    }

    /// Case-insensitive, whitespace-collapsed text for camera maker and model equality.
    public static func normalizedCameraText(_ text: String) -> String {
        text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).joined(separator: " ").lowercased()
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) }
    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
    private static func isPunctuation(_ byte: UInt8) -> Bool {
        (byte >= 0x21 && byte <= 0x2F) || (byte >= 0x3A && byte <= 0x40) || (byte >= 0x5B && byte <= 0x60) || (byte >= 0x7B && byte <= 0x7E)
    }
}
