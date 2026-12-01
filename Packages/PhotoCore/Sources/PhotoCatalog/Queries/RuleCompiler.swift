import Foundation
import PhotoContracts
import PhotoDomain

/// One bound argument of a compiled Library query. Rule values reach SQLite only this way.
enum LibrarySQLArgument: Sendable, Hashable {
    case integer(Int64)
    case real(Double)
    case text(String)
    /// S19b: an ID (16 network-order bytes) of a source: a collection, a root or an import job.
    case blob(Data)
}

/// A compiled Library query: SQL assembled only from the constant fragments of
/// ``LibraryRuleCompiler`` plus `?` placeholders, and the values bound to them in order.
struct CompiledLibraryQuery: Sendable, Hashable {
    let sql: String
    let arguments: [LibrarySQLArgument]
}

/// What the open catalog's schema offers the compiler. The two `variants` columns arrive with
/// S20c (virtual copies); until then the baseline of "Edited" is the variant's first revision
/// and a variant's creation order is its ID (one variant per asset).
struct LibraryQuerySchema: Sendable, Hashable {
    /// `revisions.pick/rating/color_label` (migration v4). Without them every photo reads the
    /// import defaults, as the descriptors do.
    var hasMetadataColumns = true
    /// `variants.baseline_revision`: the Reset/"Edited" target (S20 brief section 4.1, C20-3).
    var hasBaselineRevision = false
    /// `variants.created_sequence`: the stable order of an asset's variants (C20-4).
    var hasCreatedSequence = false
    /// `removed_variants` (migration v8): Remove from Catalog tombstones, excluded from every
    /// Library query (S19 brief section 2.3).
    var hasTombstones = false
    /// The S19c tables (`keywords`, `variant_keywords`, `descriptive_sets` and
    /// `revisions.descriptive_hash`). Without them no photo has a keyword, and a title or
    /// caption is only what the file declared.
    var hasKeywords = false
    /// `variants.copy_of_variant` (S20c, migration v11): the Virtual Copy attribute.
    var hasVirtualCopies = false
    /// `stacks` / `stack_members` (S20c, migration v11): the display of stacks.
    var hasStacks = false
    /// `offline_originals` (S23b, migration v13): a Lightroom photo whose original was offline at
    /// import has no location row; its file name and offline state are there (ADR-115 area review
    /// finding 7).
    var hasOfflineOriginals = false
}

/// A Library source after the catalog looked it up inside the read transaction (S19b): which
/// collection, rule, folder or import job the grid's source names now. The compiler never reads
/// the catalog itself.
enum ResolvedLibrarySource: Sendable, Hashable {
    case all
    /// The members of one manual or quick collection.
    case members(CollectionID)
    /// A smart collection: whatever its stored rule matches.
    case smart(LibraryRule)
    /// A collection set: the distinct photos of every collection (`members`) and every smart
    /// collection with a readable rule (`smart`) inside it, at any depth.
    case union(members: [CollectionID], smart: [LibraryRule])
    /// The primary locations inside a folder of a root (`""`: the root folder).
    case folder(root: SourceRootID, path: String, includeSubfolders: Bool)
    /// The photos one import job added.
    case importJob(JobID)
    /// Nothing can match: an unknown or deleted collection, a collection set that holds no
    /// collection, a smart rule this build cannot evaluate (never partly evaluated), or no
    /// import yet.
    case nothing
}

/// The whitelisted SQL compiler of Library rules and sort orders (S19 brief section 2.6: "maps
/// each node to a whitelisted SQL fragment with bound arguments only; values are never
/// interpolated"). It is the only place a rule becomes SQL.
///
/// - Every fragment below is a constant of this file. The only text built at run time is the
///   arrangement of those constants, `?` placeholders and a comma-separated run of `?` for a
///   list; a rule's own text, names and numbers are always bound arguments.
/// - Every leaf predicate is wrapped in `ifnull(…, 0)`, so it is 0 or 1 and never NULL: `none`
///   (NOT) and `any` (OR) then behave as two-valued logic (a photo without a lens does not match
///   `lens == X`, so it does match `none(lens == X)`).
/// - `assets a CROSS JOIN variants v` keeps assets as the outer loop (S03). The location and
///   the head revision are LEFT JOINed only when the rule or the sort reads them, so the default
///   request is the S03 order query and keeps its index-ordered plan (from schema 8 with the
///   `NOT EXISTS removed_variants` filter of Remove from Catalog, a primary-key probe per row).
/// - S19b sources: a collection's members or a folder's primary locations drive the join
///   (brief section 3.2, Q5/Q6); a smart collection is its rule ANDed with the filter rule; the
///   store resolves the source first, so the compiler never reads the catalog.
/// - Text matching folds ASCII letters only (`lower()` of the system SQLite, which has no ICU;
///   observed 3.54.0 on macOS 27.0.1) and is exact otherwise. No LIKE, so no wildcard escaping.
/// - Canonically equivalent spellings match (orchestrator ruling on the S19a review): macOS file
///   names are often decomposed (NFD) while typed text is precomposed (NFC). Every user text of a
///   `text`, `camera` or `lens` rule is bound twice, as its NFC and its NFD form (``forms(_:)``),
///   and a stored value matches when it matches either form. A stored value that mixes both forms
///   inside itself is not matched (documented limit; SQLite has no normalization function).
enum LibraryRuleCompiler {
    // MARK: Constant fragments

    static let selectIDs = "SELECT v.variant_id"
    static let selectCount = "SELECT count(*)"
    static let fromAssets = " FROM assets a CROSS JOIN variants v ON v.asset_id = a.asset_id"
    static let selectFrom = selectIDs + fromAssets
    /// S19b (brief section 3.2, Q5): a collection's members drive the join.
    static let fromMembers = " FROM collection_members m JOIN variants v ON v.variant_id = m.variant_id JOIN assets a ON a.asset_id = v.asset_id"
    /// S19b (Q6): a folder's primary locations drive the join (`asset_locations_folder`).
    static let fromLocations = " FROM asset_locations l JOIN assets a ON a.asset_id = l.asset_id JOIN variants v ON v.asset_id = a.asset_id"
    static let memberOf = "m.collection_id = "
    /// S19b: a collection set is the union of what it holds. A photo in several of its
    /// collections is one row (the outer loop is variants, the membership a semi-join).
    static let inCollections = "v.variant_id IN (SELECT m.variant_id FROM collection_members m WHERE m.collection_id IN "
    /// Terms per OR group: a set of hundreds of collections stays far below SQLite's expression depth limit.
    static let unionGroupSize = 16
    static let primaryLocation = "l.is_primary = 1"
    static let inRoot = "l.root_id = "
    static let insideFolder = "l.relative_path >= ? AND l.relative_path < ?"
    /// No `/` after the folder's own prefix: the file is directly in the folder. The argument is
    /// the 1-based character position after `folder/`.
    static let directChild = "instr(substr(l.relative_path, ?), '/') = 0"
    /// Batch B1-H (S19d × S19b): the photos a job added. A companion the job attached to an older
    /// photo (S19d: also `imported`, with that photo's asset and `attachedSidecar`) adds no photo.
    static let importedBy = "v.asset_id IN (SELECT i.asset_id FROM import_items i WHERE i.job_id = ? AND i.state = 'imported' "
        + "AND (i.outcome_detail IS NULL OR i.outcome_detail <> 'attachedSidecar'))"
    /// S19b: Remove from Catalog tombstones are in no Library result.
    static let notRemoved = "NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = v.variant_id)"
    static let matchesNothing = "0"
    static let joinLocation = " LEFT JOIN asset_locations l ON l.asset_id = a.asset_id AND l.is_primary = 1"
    static let joinHead = " LEFT JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id"

    /// `assets.metadata` is the app's own sorted-key JSON, stored as a BLOB: it is read as text
    /// and only when it is valid JSON (a damaged row reads as "no value", never an SQL error).
    static let metadataText = "CASE WHEN json_valid(CAST(a.metadata AS TEXT)) THEN CAST(a.metadata AS TEXT) END"
    static let cameraValue = "coalesce(json_extract(\(metadataText), '$.model'), json_extract(\(metadataText), '$.make'))"
    static let lensValue = "json_extract(\(metadataText), '$.lensModel')"
    static let isoValue = "json_extract(\(metadataText), '$.iso')"
    static let focalLengthValue = "json_extract(\(metadataText), '$.focalLength')"
    /// The ImageIO type identifier recorded at import, as a ``LibraryFileType`` token.
    static let fileTypeValue = """
        CASE json_extract(\(metadataText), '$.typeIdentifier') \
        WHEN 'com.adobe.raw-image' THEN 'DNG' WHEN 'public.jpeg' THEN 'JPEG' WHEN 'public.heic' THEN 'HEIF' \
        WHEN 'public.heif' THEN 'HEIF' WHEN 'public.tiff' THEN 'TIFF' WHEN 'public.png' THEN 'PNG' ELSE 'RAW' END
        """
    /// The last path component: `rtrim` removes every trailing character that is not `/`.
    static let fileNameValue = "substr(l.relative_path, length(rtrim(l.relative_path, replace(l.relative_path, '/', ''))) + 1)"
    static let captureTimeValue = "a.capture_time"
    static let availabilityValue = "l.availability"
    /// S23c × S19a (ADR-115 area review finding 7): an offline Lightroom original has no location
    /// row (the grid's descriptors read `offline_originals` instead and show it offline), so the
    /// Offline filter, the "original is offline" rule, a file-name search and the File Name sort
    /// read the same row: its state, and its `file_name` (already the last path component). Both
    /// are primary-key probes of the WITHOUT ROWID table, only for a photo without a location.
    static let offlineOriginalState = "(SELECT 'offline' FROM offline_originals o WHERE o.asset_id = a.asset_id AND o.state = 'offline')"
    static let offlineOriginalFileName = "(SELECT o.file_name FROM offline_originals o WHERE o.asset_id = a.asset_id AND o.state = 'offline')"
    static let availabilityWithOffline = "coalesce(" + availabilityValue + ", " + offlineOriginalState + ")"
    static let fileNameWithOffline = "coalesce(" + fileNameValue + ", " + offlineOriginalFileName + ")"

    static let headPick = "r.pick"
    static let headRating = "r.rating"
    static let headLabel = "r.color_label"
    static let headRecipeHash = "r.recipe_hash"
    static let headSequence = "r.sequence"
    /// Schema 2–3 (no metadata columns): the import defaults, as `MetadataColumns.select` reads.
    static let defaultPick = "0"
    static let defaultRating = "0"
    static let defaultLabel = "'none'"

    /// The baseline recipe hash: the variant's first revision until `baseline_revision` exists.
    static let firstRevisionHash = "(SELECT b.recipe_hash FROM revisions b WHERE b.variant_id = v.variant_id ORDER BY b.sequence LIMIT 1)"
    /// S20c: a virtual copy's baseline is its master's import baseline, so only the revision ID is matched.
    static let baselineRevisionHash = "(SELECT b.recipe_hash FROM revisions b WHERE b.revision_id = v.baseline_revision)"
    /// When the variant was added: the sequence of its first revision until `created_sequence` exists.
    static let firstRevisionSequence = "(SELECT b.sequence FROM revisions b WHERE b.variant_id = v.variant_id ORDER BY b.sequence LIMIT 1)"
    static let createdSequence = "v.created_sequence"
    /// S20c: a virtual copy names the variant it was made from.
    static let isVirtualCopy = "v.copy_of_variant IS NOT NULL"
    static let isMaster = "v.copy_of_variant IS NULL"
    /// Before schema 11 every variant is a master.
    static let alwaysTrue = "1"

    static let labelRank = "CASE \(headLabel) WHEN 'none' THEN 0 WHEN 'red' THEN 1 WHEN 'yellow' THEN 2 WHEN 'green' THEN 3 WHEN 'blue' THEN 4 WHEN 'purple' THEN 5 END"

    static let countAll = "SELECT count(*) FROM variants"
    static let countAllNotRemoved = "SELECT count(*) FROM variants v WHERE " + notRemoved

    /// The NFC and the NFD form of a user text, in that order (always two, so equal rules give
    /// equal statements and argument counts even when both forms are the same bytes).
    static func forms(_ text: String) -> [String] {
        [text.precomposedStringWithCanonicalMapping, text.decomposedStringWithCanonicalMapping]
    }

    // S19c keyword rules. A photo has a keyword when the mirror of its head (`variant_keywords`)
    // holds that keyword or a live descendant of it; a tombstoned keyword is had by no photo. The
    // subtree is an uncorrelated recursive query (UNION, so it always terminates) run once per
    // statement; the mirror lookup is a primary-key search per photo (brief section 3.2, Q4).
    static let keywordExistsHead = "EXISTS(SELECT 1 FROM variant_keywords vk WHERE vk.variant_id = v.variant_id AND vk.keyword_id IN ("
        + "WITH RECURSIVE down(id) AS (SELECT keyword_id FROM keywords WHERE deleted_sequence IS NULL AND keyword_id IN "
    static let keywordExistsTail = " UNION SELECT k.keyword_id FROM keywords k JOIN down ON k.parent_id = down.id WHERE k.deleted_sequence IS NULL)"
        + " SELECT id FROM down))"
    static let keywordAny = "EXISTS(SELECT 1 FROM variant_keywords vk JOIN keywords k ON k.keyword_id = vk.keyword_id"
        + " WHERE vk.variant_id = v.variant_id AND k.deleted_sequence IS NULL)"

    // S19c text scopes `title`, `caption` and `keywords` (the gap the orchestrator closed before
    // Beta 1). A title or caption is what the Metadata panel shows: the head's descriptive set
    // value when it names the field (an explicitly empty value included, so it hides the file's),
    // else the value the file declared at import (`assets.metadata`, the `v:2` keys). The set's
    // body is the app's canonical JSON BLOB, read only when it is valid JSON.
    static let headSetText = "(SELECT CASE WHEN json_valid(CAST(s.body AS TEXT)) THEN CAST(s.body AS TEXT) END"
        + " FROM descriptive_sets s WHERE s.descriptive_hash = r.descriptive_hash)"
    static let titleValue = "coalesce(json_extract(\(headSetText), '$.fields.title.value'), json_extract(\(metadataText), '$.title'))"
    static let captionValue = "coalesce(json_extract(\(headSetText), '$.fields.caption.value'), json_extract(\(metadataText), '$.caption'))"
    static let fileTitleValue = "json_extract(\(metadataText), '$.title')"
    static let fileCaptionValue = "json_extract(\(metadataText), '$.caption')"
    /// `keywords`: the photo has a live keyword whose name matches, the way the keyword rules
    /// read "has" (its head carries that keyword or a live keyword inside it). The matching
    /// keywords and their live descendants are one uncorrelated recursive query; the bound
    /// text goes between the head and the tail, followed by the comparison.
    static let keywordTextHead = "EXISTS(SELECT 1 FROM variant_keywords vk WHERE vk.variant_id = v.variant_id AND vk.keyword_id IN ("
        + "WITH RECURSIVE down(id) AS (SELECT keyword_id FROM keywords WHERE deleted_sequence IS NULL AND instr(lower(name), lower("
    static let keywordTextTail = " UNION SELECT k.keyword_id FROM keywords k JOIN down ON k.parent_id = down.id WHERE k.deleted_sequence IS NULL)"
        + " SELECT id FROM down))"

    // MARK: Compile

    /// The ordered-ID query of a request over All Photographs. Throws `invalidInput` for a rule
    /// outside the version 1 bounds; a valid rule always compiles. Every other source is looked
    /// up by the store first (``compile(_:source:schema:)``).
    static func compile(_ request: LibraryQueryRequest, schema: LibraryQuerySchema) throws(PhotoError) -> CompiledLibraryQuery {
        try compile(request, source: .all, schema: schema)
    }

    /// The ordered-ID query of a request whose source the store resolved (S19b).
    static func compile(
        _ request: LibraryQueryRequest, source: ResolvedLibrarySource, schema: LibraryQuerySchema
    ) throws(PhotoError) -> CompiledLibraryQuery {
        try assemble(select: selectIDs, source: source, rule: request.rule, sort: request.sort, schema: schema)
    }

    /// A metadata column's `(key, count)` rows (S19a "Metadata ▾"; S19 brief section 3.2 Q7):
    /// the column's value per photo, NULL for Unknown, grouped. The key expression's own
    /// constants (the bounds the rule format can name, the day length) are bound arguments too,
    /// placed before the source's and the rule's, in statement order.
    ///
    /// ADR-115 area review finding 1: the counts are those of the source the grid shows (a
    /// collection, set, smart collection, folder or import), and photos removed from the catalog
    /// count nowhere, exactly as ``compile(_:source:schema:)`` selects them. The statement is that
    /// query's FROM and WHERE, so a value's count is always the number of photos its rule shows.
    static func compileFacets(_ request: LibraryFacetRequest, schema: LibraryQuerySchema) throws(PhotoError) -> CompiledLibraryQuery {
        try compileFacets(request, source: .all, schema: schema)
    }

    /// The facet rows of a request whose source the store resolved (ADR-115 area review finding 1).
    static func compileFacets(
        _ request: LibraryFacetRequest, source: ResolvedLibrarySource, schema: LibraryQuerySchema
    ) throws(PhotoError) -> CompiledLibraryQuery {
        try assemble(select: nil, facet: request.column, source: source, rule: request.rule, sort: nil, schema: schema)
    }

    /// The number of variants in a source before any filter.
    static func compileTotal(_ source: ResolvedLibrarySource, schema: LibraryQuerySchema = LibraryQuerySchema()) throws(PhotoError) -> CompiledLibraryQuery {
        if source == .all {
            return CompiledLibraryQuery(sql: schema.hasTombstones ? countAllNotRemoved : countAll, arguments: [])
        }
        return try assemble(select: selectCount, source: source, rule: nil, sort: nil, schema: schema)
    }

    /// `SELECT … FROM <source> [joins] WHERE <source> AND <smart rule> AND <filter rule> AND <not
    /// removed> [ORDER BY …]`. Arguments are bound in exactly that textual order.
    ///
    /// With a `facet` column the statement selects that column's key and count instead of
    /// `select` and ends in `GROUP BY facet_key`; the key's arguments come first, as its text does.
    static func assemble(
        select: String?, facet: LibraryMetadataColumn? = nil, source: ResolvedLibrarySource, rule: LibraryRule?, sort: LibrarySort?,
        schema: LibraryQuerySchema
    ) throws(PhotoError) -> CompiledLibraryQuery {
        var builder = Builder(schema: schema)
        let selected: String
        if let facet {
            selected = "SELECT " + builder.facetKey(facet) + " AS facet_key, count(*) AS facet_count"
        } else {
            selected = select ?? selectIDs
        }
        var from = fromAssets
        var predicates: [String] = []
        switch source {
        case .all:
            break
        case .nothing:
            predicates.append(matchesNothing)
        case .members(let collection):
            from = fromMembers
            predicates.append(memberOf + builder.bind(.blob(Data(collection.networkOrderBytes))))
        case .smart(let smart):
            try smart.validate()
            predicates.append(builder.group(smart))
        case .union(let members, let smart):
            var parts: [String] = []
            if !members.isEmpty {
                parts.append(inCollections + builder.bindList(members.map { .blob(Data($0.networkOrderBytes)) }) + ")")
            }
            for rule in smart {
                try rule.validate()
                parts.append(builder.group(rule))
            }
            predicates.append(parts.isEmpty ? matchesNothing : anyOf(parts))
        case .folder(let root, let path, let includeSubfolders):
            guard FolderPaths.isValidFolderPath(path) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "folder source path is not a safe relative path")
            }
            from = fromLocations
            builder.locationJoined = true
            predicates.append(primaryLocation)
            predicates.append(inRoot + builder.bind(.blob(Data(root.networkOrderBytes))))
            if let range = FolderPaths.childRange(of: path) {
                builder.arguments.append(.text(range.lower))
                builder.arguments.append(.text(range.upper))
                predicates.append(insideFolder)
            }
            if !includeSubfolders {
                // SQLite's substr counts characters (code points) of a TEXT value.
                builder.arguments.append(.integer(Int64(path.isEmpty ? 1 : path.unicodeScalars.count + 2)))
                predicates.append(directChild)
            }
        case .importJob(let job):
            builder.arguments.append(.blob(Data(job.networkOrderBytes)))
            predicates.append(importedBy)
        }
        if let rule {
            try rule.validate()
            predicates.append(builder.group(rule))
        }
        if schema.hasTombstones { predicates.append(notRemoved) }
        let order = sort.map { builder.order($0) }
        var sql = selected + from
        if builder.needsLocation, !builder.locationJoined { sql += joinLocation }
        if builder.needsHead { sql += joinHead }
        if !predicates.isEmpty { sql += " WHERE " + predicates.joined(separator: " AND ") }
        if facet != nil { sql += " GROUP BY facet_key" }
        if let order { sql += " ORDER BY " + order }
        return CompiledLibraryQuery(sql: sql, arguments: builder.arguments)
    }

    /// "(a OR b OR …)", nested in groups of ``unionGroupSize`` so the expression tree stays shallow.
    static func anyOf(_ parts: [String]) -> String {
        guard parts.count > unionGroupSize else { return "(" + parts.joined(separator: " OR ") + ")" }
        let groups = stride(from: 0, to: parts.count, by: unionGroupSize).map { start in
            "(" + parts[start..<min(start + unionGroupSize, parts.count)].joined(separator: " OR ") + ")"
        }
        return anyOf(groups)
    }

    struct Builder {
        let schema: LibraryQuerySchema
        var arguments: [LibrarySQLArgument] = []
        var needsLocation = false
        var needsHead = false
        /// S19b: the source's FROM already joins the primary location as `l`.
        var locationJoined = false

        init(schema: LibraryQuerySchema) {
            self.schema = schema
        }

        // MARK: Predicates

        mutating func group(_ rule: LibraryRule) -> String {
            var parts: [String] = []
            for node in rule.rules {
                switch node {
                case .group(let nested): parts.append(group(nested))
                case .condition(let condition): parts.append(leaf(condition))
                }
            }
            switch rule.match {
            case .all: return parts.isEmpty ? "1" : "(" + parts.joined(separator: " AND ") + ")"
            case .any: return parts.isEmpty ? "0" : "(" + parts.joined(separator: " OR ") + ")"
            case .none: return parts.isEmpty ? "1" : "NOT (" + parts.joined(separator: " OR ") + ")"
            }
        }

        /// One condition as a 0/1 expression.
        mutating func leaf(_ condition: LibraryCondition) -> String {
            "ifnull(" + expression(condition) + ", 0)"
        }

        private mutating func expression(_ condition: LibraryCondition) -> String {
            switch condition {
            case .pick(let pick):
                return pickValue() + " = " + bind(.integer(Int64(pick.rawValue)))
            case .rating(let comparison, let rating):
                let op = switch comparison {
                case .equal: " = "
                case .atLeast: " >= "
                case .atMost: " <= "
                }
                return ratingValue() + op + bind(.integer(Int64(rating.stars)))
            case .colorLabel(let labels):
                return labelValue() + " IN " + bindList(labels.map(\.rawValue).sorted().map { .text($0) })
            case .virtualCopy(let copy):
                guard schema.hasVirtualCopies else { return copy ? LibraryRuleCompiler.matchesNothing : LibraryRuleCompiler.alwaysTrue }
                return copy ? LibraryRuleCompiler.isVirtualCopy : LibraryRuleCompiler.isMaster
            case .edited(let edited):
                needsHead = true
                let baseline = schema.hasBaselineRevision ? LibraryRuleCompiler.baselineRevisionHash : LibraryRuleCompiler.firstRevisionHash
                return LibraryRuleCompiler.headRecipeHash + (edited ? " <> " : " = ") + baseline
            case .availability(let values):
                needsLocation = true
                let availability = schema.hasOfflineOriginals ? LibraryRuleCompiler.availabilityWithOffline : LibraryRuleCompiler.availabilityValue
                return availability + " IN " + bindList(values.map(\.rawValue).sorted().map { .text($0) })
            case .fileType(let types):
                return LibraryRuleCompiler.fileTypeValue + " IN " + bindList(types.map(\.rawValue).sorted().map { .text($0) })
            case .camera(let name):
                return self.name(LibraryRuleCompiler.cameraValue, name)
            case .lens(let name):
                return self.name(LibraryRuleCompiler.lensValue, name)
            case .iso(let lower, let upper):
                return LibraryRuleCompiler.isoValue + " BETWEEN " + bind(.integer(Int64(lower))) + " AND " + bind(.integer(Int64(upper)))
            case .focalLength(let lower, let upper):
                return LibraryRuleCompiler.focalLengthValue + " BETWEEN " + bind(.real(lower)) + " AND " + bind(.real(upper))
            case .captureTime(let lower, let upper):
                return LibraryRuleCompiler.captureTimeValue + " BETWEEN " + bind(.integer(lower)) + " AND " + bind(.integer(upper))
            case .text(let match, let text, let scope):
                let comparison = match == .contains ? " > 0" : " = 1"
                var parts: [String] = []
                // A fixed scope order, so equal rules compile to equal SQL.
                for candidate in LibraryTextScope.allCases where scope.contains(candidate) {
                    let value: String
                    switch candidate {
                    case .camera:
                        value = LibraryRuleCompiler.cameraValue
                    case .filename:
                        needsLocation = true
                        value = schema.hasOfflineOriginals ? LibraryRuleCompiler.fileNameWithOffline : LibraryRuleCompiler.fileNameValue
                    case .lens:
                        value = LibraryRuleCompiler.lensValue
                    case .title:
                        if schema.hasKeywords { needsHead = true }
                        value = schema.hasKeywords ? LibraryRuleCompiler.titleValue : LibraryRuleCompiler.fileTitleValue
                    case .caption:
                        if schema.hasKeywords { needsHead = true }
                        value = schema.hasKeywords ? LibraryRuleCompiler.captionValue : LibraryRuleCompiler.fileCaptionValue
                    case .keywords:
                        // Without the keyword tables no photo has a keyword.
                        guard schema.hasKeywords else {
                            parts.append("0")
                            continue
                        }
                        parts.append(LibraryRuleCompiler.keywordTextHead + bind(.text(text)) + "))" + comparison
                            + LibraryRuleCompiler.keywordTextTail)
                        continue
                    }
                    for form in LibraryRuleCompiler.forms(text) {
                        parts.append("instr(lower(" + value + "), lower(" + bind(.text(form)) + "))" + comparison)
                    }
                }
                return "(" + parts.joined(separator: " OR ") + ")"
            case .keyword(let keyword):
                // A catalog without the keyword tables: no photo has a keyword.
                switch keyword {
                case .anyOf(let ids):
                    return schema.hasKeywords ? keywordExists(ids) : "0"
                case .noneOf(let ids):
                    return schema.hasKeywords ? "NOT " + keywordExists(ids) : "1"
                case .allOf(let ids):
                    guard schema.hasKeywords else { return "0" }
                    // One subtree test per keyword, in ID byte order, so equal rules compile to equal SQL.
                    let ordered = ids.sorted { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }
                    var parts: [String] = []
                    for id in ordered { parts.append(keywordExists([id])) }
                    return "(" + parts.joined(separator: " AND ") + ")"
                case .empty(let empty):
                    guard schema.hasKeywords else { return empty ? "1" : "0" }
                    return (empty ? "NOT " : "") + LibraryRuleCompiler.keywordAny
                }
            }
        }

        /// "the photo has one of these keywords" with the IDs bound as 16-byte BLOBs.
        private mutating func keywordExists(_ ids: Set<KeywordID>) -> String {
            let ordered = ids.sorted { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }
            return LibraryRuleCompiler.keywordExistsHead + bindList(ordered.map { .blob(Data($0.networkOrderBytes)) })
                + LibraryRuleCompiler.keywordExistsTail
        }

        private mutating func name(_ value: String, _ condition: LibraryNameCondition) -> String {
            switch condition {
            case .equals(let text):
                return value + " IN " + bindList(LibraryRuleCompiler.forms(text).map { .text($0) })
            case .anyOf(let texts):
                let ordered = texts.map { LibraryRuleCompiler.forms($0) }
                    .sorted { Array($0[0].utf8).lexicographicallyPrecedes(Array($1[0].utf8)) }
                return value + " IN " + bindList(ordered.flatMap { $0 }.map { .text($0) })
            case .empty(let empty):
                return value + (empty ? " IS NULL" : " IS NOT NULL")
            }
        }

        private mutating func pickValue() -> String {
            guard schema.hasMetadataColumns else { return LibraryRuleCompiler.defaultPick }
            needsHead = true
            return LibraryRuleCompiler.headPick
        }

        private mutating func ratingValue() -> String {
            guard schema.hasMetadataColumns else { return LibraryRuleCompiler.defaultRating }
            needsHead = true
            return LibraryRuleCompiler.headRating
        }

        private mutating func labelValue() -> String {
            guard schema.hasMetadataColumns else { return LibraryRuleCompiler.defaultLabel }
            needsHead = true
            return LibraryRuleCompiler.headLabel
        }

        mutating func bind(_ argument: LibrarySQLArgument) -> String {
            arguments.append(argument)
            return "?"
        }

        /// "(?,?,…)" for a validated non-empty list.
        mutating func bindList(_ values: [LibrarySQLArgument]) -> String {
            arguments.append(contentsOf: values)
            return "(" + Array(repeating: "?", count: values.count).joined(separator: ",") + ")"
        }

        // MARK: Facets

        /// A column's value per photo; NULL when unknown (missing, or outside the bounds the
        /// rule format can name, so "Unknown" counts exactly what the Unknown rule selects).
        mutating func facetKey(_ column: LibraryMetadataColumn) -> String {
            switch column {
            case .camera:
                return LibraryRuleCompiler.cameraValue
            case .lens:
                return LibraryRuleCompiler.lensValue
            case .date:
                let range = LibraryRule.captureTimeRange
                let day = LibraryFacetValue.dayMilliseconds
                let lower = bind(.integer(range.lowerBound))
                let upper = bind(.integer(range.upperBound))
                let modulus = bind(.integer(day))
                let shift = bind(.integer(day))
                let again = bind(.integer(day))
                let divisor = bind(.integer(day))
                // Floor division by the day length (SQLite's % truncates toward zero).
                return "CASE WHEN a.capture_time BETWEEN \(lower) AND \(upper) THEN "
                    + "(a.capture_time - ((a.capture_time % \(modulus)) + \(shift)) % \(again)) / \(divisor) END"
            case .iso:
                let value = LibraryRuleCompiler.isoValue
                let lower = bind(.integer(0))
                let upper = bind(.integer(Int64(LibraryRule.maximumISO)))
                return "CASE WHEN \(value) BETWEEN \(lower) AND \(upper) THEN \(value) END"
            case .focalLength:
                let value = LibraryRuleCompiler.focalLengthValue
                let lower = bind(.real(0))
                let upper = bind(.real(LibraryRule.maximumFocalLength))
                return "CASE WHEN \(value) BETWEEN \(lower) AND \(upper) THEN \(value) END"
            }
        }

        // MARK: Order

        /// The total order: the sort key, then capture time, the asset ID and the variant's
        /// creation order. Descending reverses every term, so it is the exact reverse.
        mutating func order(_ sort: LibrarySort) -> String {
            var terms: [String] = []
            switch sort.key {
            case .captureTime:
                break
            case .addedOrder:
                terms.append(schema.hasCreatedSequence ? LibraryRuleCompiler.createdSequence : LibraryRuleCompiler.firstRevisionSequence)
            case .editOrder:
                needsHead = true
                terms.append(LibraryRuleCompiler.headSequence)
            case .fileName:
                needsLocation = true
                let fileName = schema.hasOfflineOriginals ? LibraryRuleCompiler.fileNameWithOffline : LibraryRuleCompiler.fileNameValue
                terms.append(fileName + " COLLATE NOCASE")
                terms.append(fileName)
            case .fileType:
                terms.append(LibraryRuleCompiler.fileTypeValue)
            // Without the metadata columns (schema 2–3) every photo has the same flag, rating and
            // label, so the order is the tie-break alone. (A constant is never an ORDER BY term:
            // SQLite reads an integer there as a result-column number.)
            case .rating:
                if schema.hasMetadataColumns { terms.append(ratingValue()) }
            case .pick:
                if schema.hasMetadataColumns { terms.append(pickValue()) }
            case .colorLabel:
                if schema.hasMetadataColumns {
                    needsHead = true
                    terms.append(LibraryRuleCompiler.labelRank)
                }
            }
            terms.append("a.capture_time")
            terms.append("a.asset_id")
            if schema.hasCreatedSequence { terms.append(LibraryRuleCompiler.createdSequence) }
            terms.append("v.variant_id")
            return terms.map { sort.ascending ? $0 : $0 + " DESC" }.joined(separator: ", ")
        }
    }
}
