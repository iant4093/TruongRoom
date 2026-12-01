import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// S19a: the whitelisted rule compiler (S19 brief sections 2.6, 3.2 and 6.1): SQL only from
/// constant fragments, values only as bound arguments, the S20 seams, and equal SQL for equal
/// rules. These tests read no database.
@Suite("S19a rule compiler: whitelist, bound arguments, seams")
struct S19aRuleCompilerTests {
    static let schema = LibraryQuerySchema()

    static func compile(
        _ rule: LibraryRule?, sort: LibrarySort = .standard, schema: LibraryQuerySchema = schema
    ) throws -> CompiledLibraryQuery {
        try LibraryRuleCompiler.compile(LibraryQueryRequest(rule: rule, sort: sort), schema: schema)
    }

    static func condition(_ condition: LibraryCondition) -> LibraryRule {
        LibraryRule(match: .all, rules: [.condition(condition)])
    }

    /// Every identifier and keyword the compiler may emit. Anything else in a statement is a
    /// defect (or text that should have been a bound argument).
    static let allowedWords: Set<String> = [
        "SELECT", "FROM", "CROSS", "LEFT", "JOIN", "ON", "AND", "OR", "NOT", "WHERE", "ORDER", "BY", "IN", "BETWEEN", "IS", "NULL", "DESC",
        "COLLATE", "NOCASE", "CASE", "WHEN", "THEN", "ELSE", "END", "CAST", "AS", "TEXT", "LIMIT",
        "ifnull", "coalesce", "json_valid", "json_extract", "substr", "length", "rtrim", "replace", "instr", "lower",
        "assets", "a", "variants", "v", "asset_locations", "l", "revisions", "r", "b",
        "v.variant_id", "v.asset_id", "v.head_revision", "v.baseline_revision", "v.created_sequence",
        "a.asset_id", "a.metadata", "a.capture_time", "l.asset_id", "l.is_primary", "l.relative_path", "l.availability",
        "r.revision_id", "r.variant_id", "r.pick", "r.rating", "r.color_label", "r.recipe_hash", "r.sequence",
        "b.recipe_hash", "b.variant_id", "b.sequence", "b.revision_id",
    ]
    /// Every string literal the compiler may emit (JSON paths, type identifiers, tokens).
    static let allowedLiterals: Set<String> = [
        "$.model", "$.make", "$.lensModel", "$.iso", "$.focalLength", "$.typeIdentifier", "com.adobe.raw-image", "public.jpeg", "public.heic",
        "public.heif", "public.tiff", "public.png", "DNG", "JPEG", "HEIF", "TIFF", "PNG", "RAW", "/", "", "none", "red", "yellow", "green",
        "blue", "purple",
        // S19c (batch B1-E): text conditions fall back to the file's embedded title and caption.
        "$.title", "$.caption",
    ]

    /// The statement's string literals and its remaining identifier/keyword tokens.
    static func tokens(_ sql: String) throws -> (literals: [String], words: [String], rest: String) {
        let literal = try NSRegularExpression(pattern: "'([^']*)'")
        let range = NSRange(sql.startIndex..., in: sql)
        let literals = literal.matches(in: sql, range: range).compactMap { Range($0.range(at: 1), in: sql).map { String(sql[$0]) } }
        let stripped = literal.stringByReplacingMatches(in: sql, range: range, withTemplate: "''")
        let word = try NSRegularExpression(pattern: "[A-Za-z_$][A-Za-z0-9_.$]*")
        let strippedRange = NSRange(stripped.startIndex..., in: stripped)
        let words = word.matches(in: stripped, range: strippedRange).compactMap { Range($0.range, in: stripped).map { String(stripped[$0]) } }
        let rest = word.stringByReplacingMatches(in: stripped, range: strippedRange, withTemplate: "")
        return (literals, words, rest)
    }

    static func expectWhitelisted(_ query: CompiledLibraryQuery, _ comment: Comment) throws {
        let parts = try tokens(query.sql)
        for literal in parts.literals { #expect(allowedLiterals.contains(literal), "literal '\(literal)': \(comment)") }
        for word in parts.words { #expect(allowedWords.contains(word), "word \(word): \(comment)") }
        // What is left is punctuation, placeholders and the digits of constant fragments only.
        #expect(parts.rest.allSatisfy { " ?(),=<>+'0123456789".contains($0) }, "leftover: \(parts.rest): \(comment)")
        #expect(query.sql.filter { $0 == "?" }.count == query.arguments.count, "one placeholder per argument: \(comment)")
        #expect(!query.sql.contains(";") && !query.sql.contains("--") && !query.sql.contains("/*"), "\(comment)")
    }

    @Test("The default request is exactly the S03 order query, with no arguments")
    func defaultRequest() throws {
        let query = try Self.compile(nil)
        #expect(query.sql == "SELECT v.variant_id FROM assets a CROSS JOIN variants v ON v.asset_id = a.asset_id ORDER BY a.capture_time, a.asset_id, v.variant_id")
        #expect(query.arguments.isEmpty)
        #expect(try LibraryRuleCompiler.compileTotal(.all).sql == "SELECT count(*) FROM variants")
    }

    @Test("Rule texts, names and numbers are bound arguments; hostile text never reaches the statement")
    func valuesAreBound() throws {
        let hostile = "x' OR 1=1; DROP TABLE assets; --"
        let rule = LibraryRule(match: .all, rules: [
            .condition(.text(.contains, hostile, scope: [.camera, .filename, .lens])),
            .condition(.camera(.equals(hostile))),
            .condition(.lens(.anyOf([hostile, "%_\\"]))),
            .condition(.rating(.atLeast, try Rating(3))),
            .condition(.iso(lower: 100, upper: 6400)),
            .condition(.focalLength(lower: 35.5, upper: 100)),
            .condition(.captureTime(lower: 1, upper: 2)),
        ])
        let query = try Self.compile(rule)
        #expect(!query.sql.contains("DROP") && !query.sql.contains("1=1") && !query.sql.contains("%_"))
        try Self.expectWhitelisted(query, "hostile text")
        // Each text is bound twice (its NFC and NFD forms; equal bytes for ASCII): three text
        // scopes, the camera, then the lens list in byte order of the NFC forms.
        #expect(query.arguments == [LibrarySQLArgument](repeating: .text(hostile), count: 8) + [
            .text("%_\\"), .text("%_\\"), .text(hostile), .text(hostile), .integer(3), .integer(100),
            .integer(6400), .real(35.5), .real(100), .integer(1), .integer(2),
        ])
    }

    @Test("Canonically equivalent spellings: every user text is bound as its NFC and its NFD form, in that order")
    func canonicalForms() throws {
        let nfc = "Caf\u{E9} Lumi\u{E8}re"
        let nfd = "Cafe\u{301} Lumie\u{300}re"
        #expect(nfc == nfd && Array(nfc.utf8) != Array(nfd.utf8), "the fixture really holds two spellings")
        for text in [nfc, nfd] {
            let query = try Self.compile(Self.condition(.text(.contains, text, scope: [.filename])))
            #expect(query.arguments == [.text(nfc), .text(nfd)], "either spelling binds both forms")
            #expect(query.sql.contains("instr(lower(\(LibraryRuleCompiler.fileNameValue)), lower(?)) > 0 OR instr("))
            let name = try Self.compile(Self.condition(.lens(.equals(text))))
            #expect(name.sql.contains("\(LibraryRuleCompiler.lensValue) IN (?,?)") && name.arguments == [.text(nfc), .text(nfd)])
        }
        // A list of names: each name's two forms, names in the byte order of their NFC forms.
        let list = try Self.compile(Self.condition(.camera(.anyOf([nfd, "Canon"]))))
        #expect(list.arguments == [.text(nfc), .text(nfd), .text("Canon"), .text("Canon")], "\"Caf…\" sorts before \"Can…\"")
        #expect(LibraryRuleCompiler.forms("IMG_0001") == ["IMG_0001", "IMG_0001"])
    }

    @Test("Each condition compiles to its documented fragment, wrapped as a 0/1 value")
    func fragments() throws {
        func sql(_ condition: LibraryCondition) throws -> String {
            let query = try Self.compile(Self.condition(condition))
            let whereClause = try #require(query.sql.range(of: " WHERE "))
            // The last ORDER BY is the statement's (Edited holds one inside its subquery).
            let order = try #require(query.sql.range(of: " ORDER BY ", options: .backwards))
            return String(query.sql[whereClause.upperBound..<order.lowerBound])
        }
        #expect(try sql(.pick(.rejected)) == "(ifnull(r.pick = ?, 0))")
        #expect(try Self.compile(Self.condition(.pick(.rejected))).arguments == [.integer(-1)])
        #expect(try sql(.rating(.atMost, try Rating(2))) == "(ifnull(r.rating <= ?, 0))")
        #expect(try sql(.rating(.equal, .none)) == "(ifnull(r.rating = ?, 0))")
        #expect(try sql(.colorLabel([.red, .blue])) == "(ifnull(r.color_label IN (?,?), 0))")
        #expect(try Self.compile(Self.condition(.colorLabel([.red, .blue]))).arguments == [.text("blue"), .text("red")])
        #expect(try sql(.edited(true)) == "(ifnull(r.recipe_hash <> \(LibraryRuleCompiler.firstRevisionHash), 0))")
        #expect(try sql(.edited(false)) == "(ifnull(r.recipe_hash = \(LibraryRuleCompiler.firstRevisionHash), 0))")
        #expect(try sql(.availability([.offline])) == "(ifnull(l.availability IN (?), 0))")
        #expect(try sql(.lens(.empty(true))) == "(ifnull(\(LibraryRuleCompiler.lensValue) IS NULL, 0))")
        #expect(try sql(.camera(.empty(false))) == "(ifnull(\(LibraryRuleCompiler.cameraValue) IS NOT NULL, 0))")
        #expect(try sql(.captureTime(lower: 5, upper: 9)) == "(ifnull(a.capture_time BETWEEN ? AND ?, 0))")
        #expect(try sql(.text(.startsWith, "IMG", scope: [.filename]))
            == "(ifnull((instr(lower(\(LibraryRuleCompiler.fileNameValue)), lower(?)) = 1 OR instr(lower(\(LibraryRuleCompiler.fileNameValue)), lower(?)) = 1), 0))")
        #expect(try sql(.camera(.equals("Canon"))) == "(ifnull(\(LibraryRuleCompiler.cameraValue) IN (?,?), 0))")
        // Joins only when read: the head for flags/ratings/labels/edited, the location for
        // availability and file names; neither for metadata-only rules.
        #expect(try Self.compile(Self.condition(.pick(.picked))).sql.contains(LibraryRuleCompiler.joinHead))
        #expect(!(try Self.compile(Self.condition(.pick(.picked))).sql.contains(LibraryRuleCompiler.joinLocation)))
        #expect(try Self.compile(Self.condition(.availability([.offline]))).sql.contains(LibraryRuleCompiler.joinLocation))
        let metadataOnly = try Self.compile(Self.condition(.fileType([.dng])))
        #expect(!metadataOnly.sql.contains(" LEFT JOIN "))
    }

    @Test("Groups: all/any/none, nesting and empty groups")
    func groups() throws {
        let picked = LibraryRuleNode.condition(.pick(.picked))
        let red = LibraryRuleNode.condition(.colorLabel([.red]))
        func predicate(_ rule: LibraryRule) throws -> String {
            let query = try Self.compile(rule)
            let whereClause = try #require(query.sql.range(of: " WHERE "))
            // The last ORDER BY is the statement's (Edited holds one inside its subquery).
            let order = try #require(query.sql.range(of: " ORDER BY ", options: .backwards))
            return String(query.sql[whereClause.upperBound..<order.lowerBound])
        }
        let p = "ifnull(r.pick = ?, 0)"
        let l = "ifnull(r.color_label IN (?), 0)"
        #expect(try predicate(LibraryRule(match: .all, rules: [picked, red])) == "(\(p) AND \(l))")
        #expect(try predicate(LibraryRule(match: .any, rules: [picked, red])) == "(\(p) OR \(l))")
        #expect(try predicate(LibraryRule(match: .none, rules: [picked, red])) == "NOT (\(p) OR \(l))")
        #expect(try predicate(LibraryRule(match: .all, rules: [picked, .group(LibraryRule(match: .none, rules: [red]))])) == "(\(p) AND NOT (\(l)))")
        #expect(try predicate(LibraryRule(match: .all, rules: [])) == "1")
        #expect(try predicate(LibraryRule(match: .any, rules: [])) == "0")
        #expect(try predicate(LibraryRule(match: .none, rules: [])) == "1")
    }

    @Test("Sort orders: key, capture time, asset, variant; descending reverses every term; no constant is ever an ORDER BY term")
    func sorts() throws {
        func order(_ sort: LibrarySort, schema: LibraryQuerySchema = Self.schema) throws -> String {
            let query = try Self.compile(nil, sort: sort, schema: schema)
            let order = try #require(query.sql.range(of: " ORDER BY "))
            return String(query.sql[order.upperBound...])
        }
        let tie = "a.capture_time, a.asset_id, v.variant_id"
        #expect(try order(LibrarySort(key: .captureTime, ascending: false)) == "a.capture_time DESC, a.asset_id DESC, v.variant_id DESC")
        #expect(try order(LibrarySort(key: .rating)) == "r.rating, \(tie)")
        #expect(try order(LibrarySort(key: .pick)) == "r.pick, \(tie)")
        #expect(try order(LibrarySort(key: .colorLabel)) == "\(LibraryRuleCompiler.labelRank), \(tie)")
        #expect(try order(LibrarySort(key: .editOrder)) == "r.sequence, \(tie)")
        #expect(try order(LibrarySort(key: .addedOrder)) == "\(LibraryRuleCompiler.firstRevisionSequence), \(tie)")
        #expect(try order(LibrarySort(key: .fileType)) == "\(LibraryRuleCompiler.fileTypeValue), \(tie)")
        #expect(try order(LibrarySort(key: .fileName))
            == "\(LibraryRuleCompiler.fileNameValue) COLLATE NOCASE, \(LibraryRuleCompiler.fileNameValue), \(tie)")
        #expect(try order(LibrarySort(key: .fileName, ascending: false)).hasPrefix("\(LibraryRuleCompiler.fileNameValue) COLLATE NOCASE DESC, "))
        // Schema 2–3: no metadata columns, so these sorts are the tie-break alone.
        let old = LibraryQuerySchema(hasMetadataColumns: false)
        for key in [LibrarySortKey.rating, .pick, .colorLabel] {
            #expect(try order(LibrarySort(key: key), schema: old) == tie)
        }
        for key in LibrarySortKey.allCases {
            for ascending in [true, false] {
                let terms = try order(LibrarySort(key: key, ascending: ascending)).components(separatedBy: ", ")
                #expect(!terms.contains { Int($0.replacingOccurrences(of: " DESC", with: "")) != nil }, "\(key) \(ascending)")
            }
        }
    }

    @Test("S20 seams: baseline_revision for Edited and created_sequence for the order, when the columns exist")
    func seams() throws {
        let later = LibraryQuerySchema(hasMetadataColumns: true, hasBaselineRevision: true, hasCreatedSequence: true)
        let edited = try Self.compile(Self.condition(.edited(true)), schema: later)
        #expect(edited.sql.contains("r.recipe_hash <> (SELECT b.recipe_hash FROM revisions b WHERE b.revision_id = v.baseline_revision)"))
        #expect(edited.sql.hasSuffix("ORDER BY a.capture_time, a.asset_id, v.created_sequence, v.variant_id"))
        let added = try Self.compile(nil, sort: LibrarySort(key: .addedOrder), schema: later)
        #expect(added.sql.hasSuffix("ORDER BY v.created_sequence, a.capture_time, a.asset_id, v.created_sequence, v.variant_id"))
        try Self.expectWhitelisted(edited, "S20 seam")
        // Without the metadata columns a flag, rating or label rule compares the import defaults.
        let old = LibraryQuerySchema(hasMetadataColumns: false)
        let rated = try Self.compile(Self.condition(.rating(.atLeast, try Rating(1))), schema: old)
        #expect(rated.sql.contains("WHERE (ifnull(0 >= ?, 0))") && !rated.sql.contains(" LEFT JOIN "))
        let labeled = try Self.compile(Self.condition(.colorLabel([.none])), schema: old)
        #expect(labeled.sql.contains("ifnull('none' IN (?), 0)"))
    }

    @Test("500 seeded random rules and sorts: only whitelisted words and literals, one placeholder per argument, equal rules give equal SQL")
    func randomRulesAreWhitelisted() throws {
        var rng = SeededGenerator(seed: 0x19A0_0001)
        for iteration in 0..<500 {
            let rule = S19a.randomRule(&rng)
            let sort = LibrarySort(key: LibrarySortKey.allCases[Int(rng.next() % UInt64(LibrarySortKey.allCases.count))], ascending: rng.next() % 2 == 0)
            let schema = LibraryQuerySchema(
                hasMetadataColumns: rng.next() % 8 != 0, hasBaselineRevision: rng.next() % 2 == 0, hasCreatedSequence: rng.next() % 2 == 0
            )
            let query = try Self.compile(rule, sort: sort, schema: schema)
            try Self.expectWhitelisted(query, "iteration \(iteration)")
            #expect(try Self.compile(rule, sort: sort, schema: schema) == query, "deterministic: iteration \(iteration)")
        }
    }

    @Test("A rule outside the version 1 bounds is invalidInput and compiles nothing")
    func invalidRules() throws {
        func refused(_ rule: LibraryRule) -> Bool {
            caughtPhotoError { _ = try Self.compile(rule) }?.code == .invalidInput
        }
        var deep = LibraryRule(match: .all, rules: [])
        for _ in 0..<4 { deep = LibraryRule(match: .all, rules: [.group(deep)]) }
        #expect(refused(deep), "depth 5")
        #expect(refused(LibraryRule(match: .all, rules: Array(repeating: .condition(.edited(true)), count: 65))), "65 rules")
        #expect(refused(Self.condition(.colorLabel([]))))
        #expect(refused(Self.condition(.camera(.equals("")))))
        #expect(refused(Self.condition(.text(.contains, "a\u{0}b", scope: [.lens]))))
        #expect(refused(Self.condition(.text(.contains, "x", scope: []))))
        #expect(refused(Self.condition(.text(.contains, String(repeating: "x", count: 257), scope: [.lens]))))
        #expect(refused(Self.condition(.iso(lower: 200, upper: 100))))
        #expect(refused(Self.condition(.focalLength(lower: 0, upper: .infinity))))
        #expect(refused(Self.condition(.captureTime(lower: 2, upper: 1))))
        #expect(!refused(LibraryRule(match: .all, rules: Array(repeating: .condition(.edited(true)), count: 64))))
    }
}

/// S19a: the production rule codec (strict decoder + canonical writer mapped to Domain values).
@Suite("S19a rule codec: canonical bytes, round trip, error mapping")
struct S19aRuleCodecTests {
    let codec = StrictLibraryRuleCodec()

    @Test("A filter-bar rule encodes to its canonical bytes and decodes back to the same rule")
    func canonicalBytes() throws {
        let rule = LibraryRule(match: .all, rules: [
            .condition(.text(.contains, "0042", scope: [.lens, .camera, .filename])),
            .group(LibraryRule(match: .any, rules: [.condition(.pick(.rejected)), .condition(.pick(.picked))])),
            .condition(.rating(.atLeast, try Rating(3))),
            .condition(.colorLabel([.red, .blue])),
            .condition(.edited(false)),
            .condition(.availability([.offline, .missing, .changed])),
            .condition(.fileType([.raw, .dng])),
        ])
        let bytes = try codec.encode(rule)
        #expect(String(decoding: bytes, as: UTF8.self) == #"{"match":"all","rules":["#
            + #"{"field":"text","op":"contains","value":{"scope":["camera","filename","lens"],"text":"0042"}},"#
            + #"{"group":{"match":"any","rules":[{"field":"pick","op":"==","value":"rejected"},{"field":"pick","op":"==","value":"picked"}]}},"#
            + #"{"field":"rating","op":">=","value":3},{"field":"colorLabel","op":"in","value":["blue","red"]},"#
            + #"{"field":"edited","op":"==","value":false},{"field":"availability","op":"in","value":["changed","missing","offline"]},"#
            + #"{"field":"fileType","op":"in","value":["DNG","RAW"]}],"v":1}"#)
        #expect(try codec.decode(bytes, context: .read) == rule)
        #expect(try codec.decode(bytes, context: .write) == rule)
    }

    @Test("300 seeded random rules survive encode and decode unchanged")
    func randomRoundTrip() throws {
        var rng = SeededGenerator(seed: 0x19A0_0002)
        for iteration in 0..<300 {
            let rule = S19a.randomRule(&rng)
            let bytes = try codec.encode(rule)
            #expect(try codec.decode(bytes, context: .read) == rule, "iteration \(iteration)")
            #expect(try codec.encode(try codec.decode(bytes, context: .read)) == bytes, "canonical: iteration \(iteration)")
        }
    }

    @Test("Stored bytes: a newer rule is unsupportedOperation (needs a newer build), damage is integrityFailure; at write both are invalidInput")
    func errorMapping() {
        func code(_ text: String, _ context: LibraryRuleDecodeContext) -> PhotoErrorCode? {
            caughtPhotoError { _ = try codec.decode(Data(text.utf8), context: context) }?.code
        }
        let newer = #"{"match":"all","rules":[],"v":2}"#
        let reserved = #"{"match":"all","rules":[{"field":"collection","op":"in","value":["0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"]}],"v":1}"#
        let damaged = #"{"match":"all","rules":[{"field":"rating","op":">=","value":9}],"v":1}"#
        #expect(code(newer, .read) == .unsupportedOperation)
        #expect(code(reserved, .read) == .unsupportedOperation)
        #expect(code(damaged, .read) == .integrityFailure)
        #expect(code("", .read) == .integrityFailure)
        for text in [newer, reserved, damaged, ""] { #expect(code(text, .write) == .invalidInput, "\(text)") }
        #expect(caughtPhotoError { _ = try codec.encode(LibraryRule(match: .all, rules: [.condition(.colorLabel([]))])) }?.code == .invalidInput)
    }
}

/// S19a: the filtered, sorted Library query on real catalogs created and filled through the
/// production paths, compared with the in-Swift reference evaluator (A1, A2), the query plans
/// of S19 brief section 3.2, and an older-schema catalog.
@Suite("S19a Library query: filters and sorts against a reference evaluator, plans, older schema", .serialized)
struct S19aLibraryQueryTests {
    static func marked(_ name: String, photos: Int = 96) async throws -> (S05.Catalog, [S19a.Row]) {
        let c = try await S19a.catalog(name, photos: photos)
        try await S19a.mark(c)
        return (c, try await S19a.rows(c.store))
    }

    static func check(_ c: S05.Catalog, _ rows: [S19a.Row], _ request: LibraryQueryRequest, _ comment: Comment) async throws {
        let result = try await c.store.variantIDs(matching: request)
        #expect(result.variantIDs == S19a.expected(request, rows), "\(comment)")
        #expect(result.totalCount == rows.count, "\(comment)")
    }

    @Test("A1: every field and operator, combined and nested rules and 300 seeded random rules return exactly the reference set")
    func filters() async throws {
        let (c, rows) = try await Self.marked("s19a-filters")
        defer { c.workspace.remove() }
        // The fixture really exercises each attribute (else a filter test proves nothing).
        #expect(rows.count == 96)
        #expect(rows.contains { $0.edited } && rows.contains { !$0.edited })
        #expect(Set(rows.map(\.pick)) == [-1, 0, 1] && Set(rows.map(\.rating)).isSuperset(of: [0, 1, 3, 5]))
        #expect(Set(rows.map(\.label)).isSuperset(of: [.none, .red, .blue, .purple]))
        #expect(Set(rows.map(\.availability)) == [.available, .offline, .missing])
        #expect(Set(rows.map(\.fileType)) == [.raw, .dng, .jpeg])
        #expect(rows.contains { $0.camera == nil } && rows.contains { $0.camera == "Canon" } && rows.contains { $0.lens == nil })
        #expect(rows.contains { $0.captureTime == nil })

        let standard = try await c.store.variantIDs(matching: .standard)
        #expect(standard.variantIDs == (try await c.store.variantIDsInDisplayOrder()), "the default request is the S03 order")
        #expect(standard.totalCount == 96)

        let conditions: [LibraryCondition] = [
            .pick(.picked), .pick(.unflagged), .pick(.rejected),
            .rating(.atLeast, try Rating(3)), .rating(.equal, .none), .rating(.equal, try Rating(3)), .rating(.atMost, try Rating(1)),
            .colorLabel([.red]), .colorLabel([.none]), .colorLabel([.blue, .purple]),
            .edited(true), .edited(false),
            .availability([.offline]), .availability([.offline, .missing, .changed]), .availability([.available]),
            .fileType([.raw]), .fileType([.dng, .jpeg]), .fileType([.png]),
            .camera(.equals("Canon EOS R7")), .camera(.equals("canon eos r7")), .camera(.equals("Canon")),
            .camera(.anyOf(["NIKON Z 6", "Canon"])), .camera(.empty(true)), .camera(.empty(false)),
            .lens(.equals("NIKKOR Z 24-70mm f/4 S")), .lens(.empty(true)), .lens(.empty(false)),
            .iso(lower: 100, upper: 400), .iso(lower: 3200, upper: 3200), .iso(lower: 0, upper: 50),
            .focalLength(lower: 35.5, upper: 35.5), .focalLength(lower: 18, upper: 100), .focalLength(lower: 0, upper: 17.9),
            .captureTime(lower: S19a.baseCaptureTime, upper: S19a.baseCaptureTime + 2 * S19a.captureStep - 1),
            .captureTime(lower: S19a.baseCaptureTime + 4 * S19a.captureStep, upper: S19a.baseCaptureTime + 4 * S19a.captureStep),
            .text(.contains, "img_00", scope: [.filename]), .text(.contains, "IMG", scope: [.camera, .filename, .lens]),
            .text(.contains, "canon", scope: [.camera]), .text(.contains, "z 24", scope: [.lens]), .text(.contains, "%", scope: [.filename]),
            .text(.contains, "_", scope: [.filename]), .text(.startsWith, "photo ", scope: [.filename]),
            .text(.startsWith, "RF", scope: [.lens, .camera]), .text(.contains, "é", scope: [.camera, .filename, .lens]),
            .text(.contains, S19a.lumiereNFC, scope: [.filename]), .text(.startsWith, S19a.lumiereNFD, scope: [.filename]),
            .text(.contains, "LUMIE\u{300}RE", scope: [.filename, .lens]),
            .lens(.equals(S19a.objectifNFC)), .lens(.equals(S19a.objectifNFD)), .lens(.anyOf([S19a.objectifNFD, "NIKKOR Z 24-70mm f/4 S"])),
        ]
        for condition in conditions {
            try await Self.check(c, rows, LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(condition)), "\(condition)")
            // `none` of one condition is its exact complement (two-valued logic on NULLs).
            let complement = LibraryRule(match: .none, rules: [.condition(condition)])
            try await Self.check(c, rows, LibraryQueryRequest(rule: complement), "none of \(condition)")
            let matched = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(condition))).variantIDs.count
            let unmatched = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: complement)).variantIDs.count
            #expect(matched + unmatched == rows.count, "\(condition) and its complement partition the catalog")
        }
        // Canonical equivalence (orchestrator ruling): either spelling finds the photos stored in
        // both spellings, never only the byte-identical ones.
        let nfcNames = rows.filter { Array($0.fileName.utf8).starts(with: Array(S19a.lumiereNFC.utf8)) }.map(\.variant)
        let nfdNames = rows.filter { Array($0.fileName.utf8).starts(with: Array(S19a.lumiereNFD.utf8)) }.map(\.variant)
        #expect(!nfcNames.isEmpty && !nfdNames.isEmpty, "the fixture stores both spellings of the file name")
        for spelling in [S19a.lumiereNFC, S19a.lumiereNFD] {
            let found = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(
                .text(.contains, spelling.lowercased(), scope: [.filename])
            ))).variantIDs
            #expect(Set(found) == Set(nfcNames + nfdNames), "\(Array(spelling.unicodeScalars).count) scalars: both spellings")
        }
        let nfcLens = rows.filter { $0.lens.map { Array($0.utf8) == Array(S19a.objectifNFC.utf8) } ?? false }.map(\.variant)
        let nfdLens = rows.filter { $0.lens.map { Array($0.utf8) == Array(S19a.objectifNFD.utf8) } ?? false }.map(\.variant)
        #expect(!nfcLens.isEmpty && !nfdLens.isEmpty, "the fixture stores both spellings of the lens")
        let lensFound = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(.lens(.equals(S19a.objectifNFC))))).variantIDs
        #expect(Set(lensFound) == Set(nfcLens + nfdLens), "lens == NFC finds the NFD-stored lens too")

        // The filter bar's combinations (RU-1): ★≥3 ∧ Red; Picked or Rejected ∧ unedited.
        let combined = LibraryRule(match: .all, rules: [
            .condition(.rating(.atLeast, try Rating(3))), .condition(.colorLabel([.red])),
            .group(LibraryRule(match: .any, rules: [.condition(.pick(.rejected)), .condition(.pick(.picked))])),
        ])
        try await Self.check(c, rows, LibraryQueryRequest(rule: combined), "combined")
        #expect(!S19a.expected(LibraryQueryRequest(rule: combined), rows).isEmpty, "the combined rule matches something in the fixture")
        try await Self.check(c, rows, LibraryQueryRequest(rule: LibraryRule(match: .all, rules: [])), "empty all")
        try await Self.check(c, rows, LibraryQueryRequest(rule: LibraryRule(match: .any, rules: [])), "empty any")

        var rng = SeededGenerator(seed: 0x19A0_0003)
        var nonEmpty = 0
        for iteration in 0..<300 {
            let request = LibraryQueryRequest(
                rule: S19a.randomRule(&rng),
                sort: LibrarySort(key: LibrarySortKey.allCases[Int(rng.next() % UInt64(LibrarySortKey.allCases.count))], ascending: rng.next() % 2 == 0)
            )
            let expected = S19a.expected(request, rows)
            if !expected.isEmpty, expected.count < rows.count { nonEmpty += 1 }
            let result = try await c.store.variantIDs(matching: request)
            #expect(result.variantIDs == expected, "iteration \(iteration): \(request)")
        }
        #expect(nonEmpty > 60, "many random rules select a proper, non-empty subset (\(nonEmpty) of 300)")
        try await c.store.close()
    }

    @Test("A2: every sort order, ascending and descending, with deterministic tie-breaks; descending is the exact reverse; a saved change moves a photo")
    func sorts() async throws {
        let (c, rows) = try await Self.marked("s19a-sorts")
        defer { c.workspace.remove() }
        for key in LibrarySortKey.allCases {
            let ascending = LibraryQueryRequest(sort: LibrarySort(key: key, ascending: true))
            let descending = LibraryQueryRequest(sort: LibrarySort(key: key, ascending: false))
            try await Self.check(c, rows, ascending, "\(key) ascending")
            try await Self.check(c, rows, descending, "\(key) descending")
            let up = try await c.store.variantIDs(matching: ascending).variantIDs
            let down = try await c.store.variantIDs(matching: descending).variantIDs
            #expect(up.count == 96 && Set(up).count == 96, "\(key): every photo once")
            #expect(down == up.reversed(), "\(key): descending is the exact reverse")
            // A filter keeps the order of the survivors.
            let filtered = LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(.rating(.atLeast, try Rating(3))), sort: ascending.sort)
            let survivors = try await c.store.variantIDs(matching: filtered).variantIDs
            #expect(survivors == up.filter(Set(survivors).contains), "\(key): filtering never reorders")
        }
        // Unknown capture times first (ascending), ties broken by asset ID bytes.
        let byTime = try await c.store.variantIDs(matching: .standard).variantIDs
        let index = Dictionary(uniqueKeysWithValues: rows.map { ($0.variant, $0) })
        let unknown = rows.filter { $0.captureTime == nil }.count
        #expect(unknown > 0 && byTime.prefix(unknown).allSatisfy { index[$0]?.captureTime == nil })
        // File names: ASCII case-insensitive, so "img_0001.cr3" sorts among "IMG_….CR3".
        let names = try await c.store.variantIDs(matching: LibraryQueryRequest(sort: LibrarySort(key: .fileName))).variantIDs.compactMap { index[$0]?.fileName }
        #expect(names.first?.hasPrefix("DSC") == true && names.last?.hasPrefix("Photo") == true)
        let imgs = names.filter { $0.lowercased().hasPrefix("img_") }
        #expect(imgs == imgs.sorted { $0.lowercased() < $1.lowercased() } && imgs.contains { $0.hasPrefix("img_") } && imgs.contains { $0.hasPrefix("IMG_") })

        // Edit order follows the head: rating the first-added photo moves it to the end.
        let added = try await c.store.variantIDs(matching: LibraryQueryRequest(sort: LibrarySort(key: .addedOrder))).variantIDs
        #expect(added == c.variants, "added order is import order")
        let target = c.variants[1]
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .rating(try Rating(4)), [target]))
        let edited = try await c.store.variantIDs(matching: LibraryQueryRequest(sort: LibrarySort(key: .editOrder))).variantIDs
        #expect(edited.last == target)
        let four = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(.rating(.equal, try Rating(4))))).variantIDs
        #expect(four == [target], "the filter sees the saved rating at once")
        #expect(try await c.store.variantIDs(matching: LibraryQueryRequest(sort: LibrarySort(key: .addedOrder))).variantIDs == added,
                "added order never changes with edits")
        try await c.store.close()
    }

    @Test("Plans (S19 brief 3.2): the default order stays index-ordered; head state, Edited and file names search their indexes; nothing scans revisions")
    func plans() async throws {
        let c = try await S19a.catalog("s19a-plans", photos: 32)
        defer { c.workspace.remove() }
        func plan(_ request: LibraryQueryRequest) async throws -> String {
            let query = try LibraryRuleCompiler.compile(request, schema: LibraryQuerySchema())
            return try await c.store.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + query.sql, arguments: GRDBCatalogStore.statementArguments(query.arguments))
                    .map { row -> String in row["detail"] }.joined(separator: " | ")
            }
        }
        // Q1: exactly the S03 assertion.
        let q1 = try await plan(.standard)
        #expect(q1.contains("assets_capture") && q1.contains("variants_asset") && !q1.contains("TEMP B-TREE FOR ORDER BY"), "Q1: \(q1)")
        // Q2: the head revision is found by its key (never a scan of revisions).
        let q2 = try await plan(LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(.rating(.atLeast, try Rating(3)))))
        #expect(q2.contains("SEARCH r USING INDEX") && q2.contains("revision_id=?") && !q2.contains("SCAN r"), "Q2: \(q2)")
        #expect(q2.contains("assets_capture") && !q2.contains("TEMP B-TREE FOR ORDER BY"), "Q2 keeps the index order: \(q2)")
        // Q3: Edited reads the first revision through revisions_variant(variant_id, sequence).
        let q3 = try await plan(LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(.edited(true))))
        #expect(q3.contains("SEARCH b USING") && q3.contains("revisions_variant") && !q3.contains("SCAN b") && !q3.contains("SCAN r"), "Q3: \(q3)")
        // Availability and file names: the primary location by its partial unique index.
        let q6 = try await plan(LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(.text(.contains, "img", scope: [.filename]))))
        #expect(q6.contains("SEARCH l USING INDEX asset_locations_primary") && !q6.contains("SCAN l"), "location: \(q6)")
        // Q10: other sorts use a temporary B-tree over at most the catalog's variants; added
        // order reads only the covering index.
        let q10 = try await plan(LibraryQueryRequest(sort: LibrarySort(key: .rating)))
        #expect(q10.contains("TEMP B-TREE") && q10.contains("SEARCH r USING INDEX") && !q10.contains("SCAN r"), "Q10: \(q10)")
        let added = try await plan(LibraryQueryRequest(sort: LibrarySort(key: .addedOrder)))
        #expect(added.contains("SEARCH b USING COVERING INDEX revisions_variant"), "added order: \(added)")
        for key in LibrarySortKey.allCases {
            let detail = try await plan(LibraryQueryRequest(sort: LibrarySort(key: key, ascending: false)))
            #expect(!detail.contains("SCAN r") && !detail.contains("SCAN b") && !detail.contains("SCAN l") && !detail.contains("SCAN v"), "\(key): \(detail)")
        }
        try await c.store.close()
    }

    @Test("A schema 3 catalog (read-only, no metadata columns) filters and sorts with the import defaults; Edited reads its history")
    func olderSchema() async throws {
        let workspace = try TestWorkspace("s19a-v3")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("V3 Populated")
        try loadFixture("v3-populated.sql", into: paths)
        let before = try databaseHashes(paths)
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil) as? GRDBCatalogStore)
        #expect(store.librarySupport == .supported)
        func ids(_ condition: LibraryCondition) async throws -> [VariantID] {
            try await store.variantIDs(matching: LibraryQueryRequest(rule: S19aRuleCompilerTests.condition(condition))).variantIDs
        }
        let all = try await store.variantIDsInDisplayOrder()
        #expect(all.count == 3)
        #expect(try await ids(.rating(.atLeast, try Rating(1))).isEmpty)
        #expect(try await ids(.rating(.equal, .none)) == all)
        #expect(try await ids(.pick(.unflagged)) == all)
        #expect(try await ids(.colorLabel([.none])) == all)
        #expect(try await ids(.colorLabel([.red])).isEmpty)
        // Photo 1 has an Exposure edit; photo 2's edit was undone (head back at its baseline).
        #expect(try await ids(.edited(true)) == [S05aMigrationTests.variantOne])
        #expect(Set(try await ids(.edited(false))) == Set(all).subtracting([S05aMigrationTests.variantOne]))
        for key in LibrarySortKey.allCases {
            let sorted = try await store.variantIDs(matching: LibraryQueryRequest(sort: LibrarySort(key: key))).variantIDs
            #expect(Set(sorted) == Set(all), "\(key)")
        }
        try await store.close()
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"], "reading never changes a read-only catalog")
    }

    @Test("Library support follows the newest schema this build writes (a current-schema catalog shows its grid)")
    func currentSchemaIsSupported() async throws {
        let c = try await S19a.catalog("s19a-support", photos: 1)
        defer { c.workspace.remove() }
        #expect(Int64(c.store.summary.schemaVersion.rawValue) == CatalogSchema.supportedWriterLevel)
        #expect(c.store.librarySupport == .supported)
        #expect(try await c.store.variantIDs(matching: .standard).variantIDs == c.variants)
        try await c.store.close()
    }
}

/// S19a "Metadata ▾" (orchestrator ruling on the S19a review): the metadata columns' counts
/// against the reference evaluator's facts, Lightroom's cascade, canonically equivalent names
/// merged, and the decisive cross-check that selecting any listed value displays exactly as many
/// photos as the column said.
@Suite("S19a metadata columns: facet counts, cascade, each value's rule matches its count", .serialized)
struct S19aFacetTests {
    /// The value a row has in a column (Unknown outside the bounds the rule format can name).
    static func value(_ row: S19a.Row, _ column: LibraryMetadataColumn) -> LibraryFacetValue {
        switch column {
        case .date:
            guard let time = row.captureTime, LibraryRule.captureTimeRange.contains(time) else { return .unknown }
            return .day(LibraryFacetValue.day(ofMilliseconds: time))
        case .camera:
            return row.camera.map { .text($0.precomposedStringWithCanonicalMapping) } ?? .unknown
        case .lens:
            return row.lens.map { .text($0.precomposedStringWithCanonicalMapping) } ?? .unknown
        case .iso:
            guard let iso = row.iso, (0...LibraryRule.maximumISO).contains(iso) else { return .unknown }
            return .iso(iso)
        case .focalLength:
            guard let length = row.focalLength, (0...LibraryRule.maximumFocalLength).contains(length) else { return .unknown }
            return .focalLength(length)
        }
    }

    static func expected(_ rows: [S19a.Row], _ column: LibraryMetadataColumn) -> [LibraryFacetValue: Int] {
        var counts: [LibraryFacetValue: Int] = [:]
        for row in rows { counts[value(row, column), default: 0] += 1 }
        return counts
    }

    @Test("Each column's values and counts equal the reference; every listed value's rule displays exactly its count")
    func countsAndRules() async throws {
        let (c, rows) = try await S19aLibraryQueryTests.marked("s19a-facets")
        defer { c.workspace.remove() }
        for column in LibraryMetadataColumn.allCases {
            let counts = try await c.store.facetCounts(matching: LibraryFacetRequest(column: column))
            #expect(Dictionary(uniqueKeysWithValues: counts.map { ($0.value, $0.count) }) == Self.expected(rows, column), "\(column)")
            #expect(counts.map(\.value) == counts.map(\.value).sorted(by: LibraryFacetValue.displayOrder), "\(column): display order")
            #expect(counts.reduce(0) { $0 + $1.count } == rows.count, "\(column): every photo once")
            #expect(counts.count >= 3, "\(column): the fixture has several values")
            for entry in counts {
                let node = try #require(column.node(for: [entry.value]))
                let rule = LibraryRule(match: .all, rules: [node])
                let shown = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: rule)).variantIDs
                #expect(shown.count == entry.count, "\(column) \(entry.value.key): the column said \(entry.count)")
                #expect(shown == S19a.expected(LibraryQueryRequest(rule: rule), rows), "\(column) \(entry.value.key)")
            }
            // Several values at once (⌘-click), Unknown included when present.
            let several = Set(counts.prefix(2).map(\.value) + counts.filter { $0.value == .unknown }.map(\.value))
            let node = try #require(column.node(for: several))
            let shown = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: LibraryRule(match: .all, rules: [node]))).variantIDs
            #expect(shown.count == counts.filter { several.contains($0.value) }.reduce(0) { $0 + $1.count }, "\(column): several values")
        }
        // Canonical equivalence: the lens stored in both spellings is one value, shown precomposed.
        let lenses = try await c.store.facetCounts(matching: LibraryFacetRequest(column: .lens))
        let objectif = lenses.filter { $0.value.key == S19a.objectifNFC }
        let both = rows.filter { $0.lens == S19a.objectifNFC }.count
        #expect(objectif.count == 1 && objectif.first?.count == both && objectif.first.map { Array($0.value.key.utf8) } == Array(S19a.objectifNFC.utf8))
        #expect(rows.contains { $0.lens.map { Array($0.utf8) == Array(S19a.objectifNFD.utf8) } ?? false }, "the fixture stores the NFD spelling too")
        try await c.store.close()
    }

    @Test("Lightroom's cascade: a column counts only the photos the rule leaves")
    func cascade() async throws {
        let (c, rows) = try await S19aLibraryQueryTests.marked("s19a-facets-cascade")
        defer { c.workspace.remove() }
        let cameras = try await c.store.facetCounts(matching: LibraryFacetRequest(column: .camera))
        let camera = try #require(cameras.first { $0.value != .unknown })
        let left = LibraryRule(match: .all, rules: [
            .condition(.rating(.atLeast, try Rating(3))), try #require(LibraryMetadataColumn.camera.node(for: [camera.value])),
        ])
        let kept = rows.filter { S19a.matches(left, $0) }
        #expect(!kept.isEmpty && kept.count < rows.count)
        for column in [LibraryMetadataColumn.lens, .iso, .focalLength, .date] {
            let counts = try await c.store.facetCounts(matching: LibraryFacetRequest(rule: left, column: column))
            #expect(Dictionary(uniqueKeysWithValues: counts.map { ($0.value, $0.count) }) == Self.expected(kept, column), "\(column) under the rule")
        }
        // An invalid rule reads nothing.
        let invalid = LibraryRule(match: .all, rules: [.condition(.colorLabel([]))])
        let error = await caughtPhotoErrorAsync { _ = try await c.store.facetCounts(matching: LibraryFacetRequest(rule: invalid, column: .camera)) }
        #expect(error?.code == .invalidInput)
        try await c.store.close()
    }

    /// ADR-115 area review finding 1: before the fix every column counted the whole catalog
    /// (the statement never read the source) and counted photos removed from the catalog.
    @Test("Counts are the selected source's photos only (collection, set, folder, import), and removed photos count nowhere")
    func sourcesAndRemovedPhotos() async throws {
        let (c, rows) = try await S19aLibraryQueryTests.marked("s19a-facets-sources", photos: 70)
        defer { c.workspace.remove() }
        let index = Dictionary(uniqueKeysWithValues: c.variants.enumerated().map { ($0.element, $0.offset) })
        let members = [0, 3, 7, 12, 40].map { c.variants[$0] }
        let collection = try await S19b.create(c.store, .manual, "Five", variants: members)
        let set = try await S19b.create(c.store, .set, "Holder")
        _ = try await S19b.create(c.store, .manual, "Inside", parent: set, variants: [c.variants[3], c.variants[50]])
        let root0 = S19b.root(c, photo: 0)
        // Removed photos: one member of the collection and two others.
        let removed: Set<VariantID> = [c.variants[7], c.variants[20], c.variants[65]]
        _ = try await S19b.removeFromCatalog(c.store, Array(removed))
        let live = rows.filter { !removed.contains($0.variant) }
        let cases: [(LibrarySource, [S19a.Row])] = [
            (.allPhotographs, live),
            (.collection(collection), live.filter { members.contains($0.variant) }),
            (.collection(set), live.filter { [c.variants[3], c.variants[50]].contains($0.variant) }),
            (.folder(root: root0, path: "", includeSubfolders: true), live.filter { (index[$0.variant] ?? 99) < 32 }),
            (.previousImport, live.filter { (index[$0.variant] ?? 0) >= 64 }),
            (.collection(CollectionID()), []),
        ]
        #expect(cases[1].1.count == 4 && cases[2].1.count == 2, "the fixture: one collection member and no set member is removed")
        for (source, expectedRows) in cases {
            for column in LibraryMetadataColumn.allCases {
                let counts = try await c.store.facetCounts(matching: LibraryFacetRequest(source: source, column: column))
                #expect(Dictionary(uniqueKeysWithValues: counts.map { ($0.value, $0.count) }) == Self.expected(expectedRows, column),
                        "\(source.storedValue) \(column)")
                #expect(counts.reduce(0) { $0 + $1.count } == expectedRows.count, "\(source.storedValue) \(column): every source photo once")
                // The decisive cross-check, inside the source: each value's rule shows exactly its count.
                for entry in counts {
                    let node = try #require(column.node(for: [entry.value]))
                    let request = LibraryQueryRequest(source: source, rule: LibraryRule(match: .all, rules: [node]))
                    let shown = try await c.store.variantIDs(matching: request).variantIDs
                    #expect(shown.count == entry.count, "\(source.storedValue) \(column) \(entry.value.key): the column said \(entry.count)")
                }
            }
        }
        // The cascade inside a source: a rule and a source together.
        let picked = LibraryRule(match: .all, rules: [.condition(.pick(.picked))])
        let folderRows = cases[3].1.filter { S19a.matches(picked, $0) }
        let cameras = try await c.store.facetCounts(matching: LibraryFacetRequest(
            source: .folder(root: root0, path: "", includeSubfolders: true), rule: picked, column: .camera))
        #expect(Dictionary(uniqueKeysWithValues: cameras.map { ($0.value, $0.count) }) == Self.expected(folderRows, .camera))
        try await c.store.close()
    }

    @Test("The facet statement is whitelisted: constants and rule values are bound, nothing scans revisions")
    func facetStatements() async throws {
        let words = S19aRuleCompilerTests.allowedWords.union(["GROUP", "count", "facet_key", "facet_count"])
        let rule = LibraryRule(match: .all, rules: [.condition(.rating(.atLeast, try Rating(1))), .condition(.text(.contains, "x' OR 1=1", scope: [.lens]))])
        let c = try await S19a.catalog("s19a-facet-plans", photos: 8)
        defer { c.workspace.remove() }
        for column in LibraryMetadataColumn.allCases {
            let query = try LibraryRuleCompiler.compileFacets(LibraryFacetRequest(rule: rule, column: column), schema: LibraryQuerySchema())
            let parts = try S19aRuleCompilerTests.tokens(query.sql)
            for literal in parts.literals { #expect(S19aRuleCompilerTests.allowedLiterals.contains(literal), "\(column) literal '\(literal)'") }
            for word in parts.words { #expect(words.contains(word), "\(column) word \(word)") }
            #expect(parts.rest.allSatisfy { " ?(),=<>+-*/%'0123456789".contains($0) }, "\(column) leftover \(parts.rest)")
            #expect(query.sql.filter { $0 == "?" }.count == query.arguments.count)
            #expect(!query.sql.contains("1=1") && query.sql.hasSuffix(" GROUP BY facet_key"))
            let plan = try await c.store.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + query.sql, arguments: GRDBCatalogStore.statementArguments(query.arguments))
                    .map { row -> String in row["detail"] }.joined(separator: " | ")
            }
            #expect(!plan.contains("SCAN r") && !plan.contains("SCAN v") && !plan.contains("SCAN l"), "\(column): \(plan)")
        }
        // The cascade key arguments come first, in statement order (the day column: bounds, then the day length).
        let date = try LibraryRuleCompiler.compileFacets(LibraryFacetRequest(column: .date), schema: LibraryQuerySchema())
        let range = LibraryRule.captureTimeRange
        #expect(date.arguments == [.integer(range.lowerBound), .integer(range.upperBound)] + [LibrarySQLArgument](repeating: .integer(86_400_000), count: 4))
        try await c.store.close()
    }

    @Test("Grouped rows map to values: names merged up to canonical equivalence, unexpected types are Unknown")
    func rowMapping() {
        let nfc = "Caf\u{E9}"
        let nfd = "Cafe\u{301}"
        let rows: [(DatabaseValue, Int)] = [
            (nfc.databaseValue, 2), (nfd.databaseValue, 3), (DatabaseValue.null, 1), (Int64(7).databaseValue, 4),
        ]
        let counts = GRDBCatalogStore.facetCounts(rows, column: .camera)
        #expect(counts == [LibraryFacetCount(value: .text(nfc), count: 5), LibraryFacetCount(value: .unknown, count: 5)])
        let lengths = GRDBCatalogStore.facetCounts([(Int64(35).databaseValue, 1), (35.0.databaseValue, 2), (35.5.databaseValue, 1)], column: .focalLength)
        #expect(lengths == [LibraryFacetCount(value: .focalLength(35), count: 3), LibraryFacetCount(value: .focalLength(35.5), count: 1)])
    }
}
