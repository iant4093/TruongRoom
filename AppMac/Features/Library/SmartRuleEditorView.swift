import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

// The smart collection rule editor (S19b; S19 brief section 4: "a rule editor of field/op/value
// rows with + and −, match all/any/none and nested groups"). It edits a draft and produces a
// `LibraryRule` (S19a's rule format, version 1); the catalog stores only rules its strict decoder
// accepts. Fields offered are exactly those the compiler evaluates today; the format's reserved
// names (collections, folders, "in the last N days") are not offered until they exist.
//
// Batch B1-E: S19c's rules can test keywords and text in the title, caption and keywords. The
// text scopes are offered like the others. A keyword condition names keywords by ID, and this
// editor has no keyword chooser yet, so it is not offered for a new row; a rule that already holds
// one shows it as a read-only row and saves it back unchanged (never dropped, never rewritten).

/// The fields a row can test.
enum SmartRuleField: String, CaseIterable, Identifiable {
    case rating, flag, colorLabel, edited, fileType, camera, lens, iso, focalLength, captureDate, text, availability, virtualCopy
    /// S19c's keyword condition: shown and kept when a rule holds one; not offered for a new row.
    case keyword

    var id: String { rawValue }

    /// The fields a new row can be given.
    static let offered: [SmartRuleField] = allCases.filter { $0 != .keyword }

    var title: String {
        switch self {
        case .rating: "Rating"
        case .flag: "Flag"
        case .colorLabel: "Color Label"
        case .edited: "Edited in TruongRoom"
        case .fileType: "File Type"
        case .camera: "Camera"
        case .lens: "Lens"
        case .iso: "ISO"
        case .focalLength: "Focal Length"
        case .captureDate: "Capture Date"
        case .text: "Text"
        case .availability: "Original"
        case .virtualCopy: "Virtual Copy"
        case .keyword: "Keywords"
        }
    }
}

/// How a camera or lens row compares.
enum SmartNameMode: String, CaseIterable, Identifiable {
    case equals, anyOf, isEmpty, isNotEmpty

    var id: String { rawValue }

    var title: String {
        switch self {
        case .equals: "is"
        case .anyOf: "is any of"
        case .isEmpty: "is not recorded"
        case .isNotEmpty: "is recorded"
        }
    }
}

/// One row of the editor: a condition, or a nested group.
struct SmartRuleRow: Identifiable {
    let id = UUID()
    /// Non-nil: this row is a nested group.
    var group: SmartRuleDraft?
    var field = SmartRuleField.rating
    var ratingComparison = LibraryRatingComparison.atLeast
    var stars = 3
    var pick = Pick.picked
    var labels: Set<ColorLabel> = [.red]
    var edited = true
    /// S20c: true = virtual copies, false = masters.
    var virtualCopy = true
    /// S19c: the keyword condition of the rule being edited, kept exactly as saved (`field == .keyword`).
    var keptKeyword: LibraryKeywordCondition?
    var fileTypes: Set<LibraryFileType> = [.raw]
    var availabilities: Set<LocationAvailability> = [.offline, .missing]
    var nameMode = SmartNameMode.equals
    /// Camera or lens name; several names separated by `;` for "is any of".
    var name = ""
    var lower = ""
    var upper = ""
    var fromDate = Date()
    var toDate = Date()
    var textMatch = LibraryTextMatch.contains
    var text = ""
    var scope: Set<LibraryTextScope> = Set(LibraryTextScope.allCases)

    /// The condition this row states, or what is wrong with it.
    func condition() -> Validated<LibraryCondition> {
        switch field {
        case .rating:
            guard let rating = try? Rating(stars) else { return .refused("Rating is 0 to 5 stars.") }
            return .ok(.rating(ratingComparison, rating))
        case .flag:
            return .ok(.pick(pick))
        case .colorLabel:
            return labels.isEmpty ? .refused("Choose at least one color label.") : .ok(.colorLabel(labels))
        case .edited:
            return .ok(.edited(edited))
        case .virtualCopy:
            return .ok(.virtualCopy(virtualCopy))
        case .keyword:
            guard let keptKeyword else { return .refused("Keyword rules can't be made here yet. Choose another field.") }
            return .ok(.keyword(keptKeyword))
        case .fileType:
            return fileTypes.isEmpty ? .refused("Choose at least one file type.") : .ok(.fileType(fileTypes))
        case .availability:
            return availabilities.isEmpty ? .refused("Choose at least one state of the original.") : .ok(.availability(availabilities))
        case .camera, .lens:
            let condition: LibraryNameCondition
            switch nameMode {
            case .isEmpty: condition = .empty(true)
            case .isNotEmpty: condition = .empty(false)
            case .equals:
                let value = name.trimmingCharacters(in: .whitespaces)
                guard LibraryRule.isValidText(value) else { return .refused("Type the \(field.title.lowercased()) name.") }
                condition = .equals(value)
            case .anyOf:
                let values = Set(name.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                guard !values.isEmpty, values.count <= LibraryRule.maximumSetCount, values.allSatisfy(LibraryRule.isValidText) else {
                    return .refused("Type one or more \(field.title.lowercased()) names, separated by semicolons.")
                }
                condition = .anyOf(values)
            }
            return .ok(field == .camera ? .camera(condition) : .lens(condition))
        case .iso:
            guard let low = Int(lower.trimmingCharacters(in: .whitespaces)), let high = Int(upper.trimmingCharacters(in: .whitespaces)),
                  low >= 0, high <= LibraryRule.maximumISO, low <= high
            else { return .refused("ISO needs two whole numbers, the lower one first.") }
            return .ok(.iso(lower: low, upper: high))
        case .focalLength:
            guard let low = Double(lower.trimmingCharacters(in: .whitespaces)), let high = Double(upper.trimmingCharacters(in: .whitespaces)),
                  low.isFinite, high.isFinite, low >= 0, high <= LibraryRule.maximumFocalLength, low <= high
            else { return .refused("Focal length needs two numbers in millimetres, the lower one first.") }
            return .ok(.focalLength(lower: low, upper: high))
        case .captureDate:
            let start = SmartRuleDates.startOfDay(fromDate)
            let end = SmartRuleDates.endOfDay(toDate)
            guard start <= end else { return .refused("The first capture date is after the last.") }
            return .ok(.captureTime(lower: start, upper: end))
        case .text:
            let value = text.trimmingCharacters(in: .whitespaces)
            guard LibraryRule.isValidText(value) else { return .refused("Type the text to look for.") }
            guard !scope.isEmpty else { return .refused("Choose where the text is looked for.") }
            return .ok(.text(textMatch, value, scope: scope))
        }
    }

    /// The row that shows an existing condition.
    init(_ condition: LibraryCondition) {
        switch condition {
        case .pick(let value):
            field = .flag
            pick = value
        case .rating(let comparison, let rating):
            field = .rating
            ratingComparison = comparison
            stars = rating.stars
        case .colorLabel(let values):
            field = .colorLabel
            labels = values
        case .edited(let value):
            field = .edited
            edited = value
        case .availability(let values):
            field = .availability
            availabilities = values
        case .fileType(let values):
            field = .fileType
            fileTypes = values
        case .camera(let name):
            field = .camera
            apply(name)
        case .lens(let name):
            field = .lens
            apply(name)
        case .iso(let low, let high):
            field = .iso
            lower = String(low)
            upper = String(high)
        case .focalLength(let low, let high):
            field = .focalLength
            lower = SmartRuleDates.number(low)
            upper = SmartRuleDates.number(high)
        case .captureTime(let low, let high):
            field = .captureDate
            fromDate = SmartRuleDates.date(low)
            toDate = SmartRuleDates.date(high)
        case .text(let match, let value, let where_):
            field = .text
            textMatch = match
            text = value
            scope = where_
        case .virtualCopy(let value):
            field = .virtualCopy
            virtualCopy = value
        case .keyword(let value):
            field = .keyword
            keptKeyword = value
        }
    }

    /// What a kept keyword condition says, without naming keywords (the editor has only their IDs).
    static func keywordSummary(_ condition: LibraryKeywordCondition?) -> String {
        func count(_ ids: Set<KeywordID>) -> String { ids.count == 1 ? "1 keyword" : "\(ids.count) keywords" }
        switch condition {
        case .anyOf(let ids)?: return "has any of \(count(ids)) (kept as saved)"
        case .allOf(let ids)?: return "has all of \(count(ids)) (kept as saved)"
        case .noneOf(let ids)?: return "has none of \(count(ids)) (kept as saved)"
        case .empty(true)?: return "has no keywords (kept as saved)"
        case .empty(false)?: return "has keywords (kept as saved)"
        case nil: return "can't be chosen here yet"
        }
    }

    private mutating func apply(_ condition: LibraryNameCondition) {
        switch condition {
        case .equals(let value):
            nameMode = .equals
            name = value
        case .anyOf(let values):
            nameMode = .anyOf
            name = values.sorted().joined(separator: "; ")
        case .empty(let empty):
            nameMode = empty ? .isEmpty : .isNotEmpty
        }
    }

    init() {}

    init(group: SmartRuleDraft) {
        self.group = group
    }
}

/// A group being edited: how its rows combine, and the rows.
struct SmartRuleDraft {
    var match = LibraryRuleMatch.all
    var rows: [SmartRuleRow] = [SmartRuleRow()]

    init() {}

    init(_ rule: LibraryRule) {
        match = rule.match
        rows = rule.rules.map { node in
            switch node {
            case .condition(let condition): SmartRuleRow(condition)
            case .group(let nested): SmartRuleRow(group: SmartRuleDraft(nested))
            }
        }
    }

    /// The rule this draft states, or the first thing wrong with it.
    func rule() -> Validated<LibraryRule> {
        var nodes: [LibraryRuleNode] = []
        for row in rows {
            if let group = row.group {
                switch group.rule() {
                case .ok(let nested): nodes.append(.group(nested))
                case .refused(let reason): return .refused(reason)
                }
            } else {
                switch row.condition() {
                case .ok(let condition): nodes.append(.condition(condition))
                case .refused(let reason): return .refused(reason)
                }
            }
        }
        guard !nodes.isEmpty else { return .refused("Add at least one rule.") }
        return .ok(LibraryRule(match: match, rules: nodes))
    }
}

/// Capture dates are floating local time (S03 C-9): a day chosen in the picker is the same
/// calendar day in every time zone, stored as milliseconds of that wall-clock time.
enum SmartRuleDates {
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }

    static func floatingDay(_ date: Date) -> Date {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return utc.date(from: DateComponents(year: parts.year, month: parts.month, day: parts.day)) ?? date
    }

    static func startOfDay(_ date: Date) -> Int64 {
        Int64((floatingDay(date).timeIntervalSince1970 * 1000).rounded())
    }

    static func endOfDay(_ date: Date) -> Int64 {
        startOfDay(date) + 86_400_000 - 1
    }

    /// The local date whose calendar day is the floating day of `milliseconds`.
    static func date(_ milliseconds: Int64) -> Date {
        let floating = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        let parts = utc.dateComponents([.year, .month, .day], from: floating)
        return Calendar.current.date(from: DateComponents(year: parts.year, month: parts.month, day: parts.day, hour: 12)) ?? floating
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }
}

/// Create Smart Collection… and Edit Smart Collection….
struct SmartCollectionSheet: View {
    let sources: SourcesPanelController
    /// The smart collection being edited, or nil for a new one.
    let editing: CollectionRecord?
    @State private var name: String
    @State private var parent: CollectionID?
    @State private var draft: SmartRuleDraft
    @State private var problem: String?

    init(sources: SourcesPanelController, editing: CollectionRecord?, parent: CollectionID?) {
        self.sources = sources
        self.editing = editing
        _name = State(initialValue: editing?.name ?? "")
        _parent = State(initialValue: parent)
        _draft = State(initialValue: editing?.rule.map(SmartRuleDraft.init) ?? SmartRuleDraft())
    }

    private var sets: [CollectionRecord] {
        sources.collections.snapshot.collections.filter { $0.kind == .set }.sorted(by: CollectionsSnapshot.nameOrder)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if editing == nil {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .writingToolsBehavior(.disabled)
                    .accessibilityIdentifier("smartCollectionSheet.name")
                    .accessibilityLabel("Name")
                Picker("Inside a collection set", selection: $parent) {
                    Text("None (top level)").tag(CollectionID?.none)
                    ForEach(sets) { record in
                        Text(record.name).tag(CollectionID?.some(record.id))
                    }
                }
                .accessibilityIdentifier("smartCollectionSheet.parent")
            } else if editing?.ruleState == .damaged {
                Text("The stored rule could not be read. Set a new rule below.")
                    .font(Theme.secondaryFont)
            }
            ScrollView {
                SmartRuleGroupEditor(draft: $draft, depth: 1, path: "rule")
            }
            .frame(minHeight: 140, maxHeight: 320)
            Text("The collection always shows the photos that match now; it updates as ratings, flags, labels and edits are saved.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem {
                Text(problem)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("smartCollectionSheet.problem")
                    .accessibilityValue(problem)
            }
            HStack {
                Spacer()
                Button("Cancel") { sources.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("smartCollectionSheet.cancel")
                Button(editing == nil ? "Create" : "Save", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("smartCollectionSheet.confirm")
            }
        }
        .padding(16)
        .frame(width: 600)
    }

    private func commit() {
        let rule: LibraryRule
        switch draft.rule() {
        case .ok(let value): rule = value
        case .refused(let reason):
            problem = reason
            return NSSound.beep()
        }
        let refusal: String?
        if let editing {
            refusal = sources.collections.setRule(editing.id, rule: rule)
        } else {
            refusal = sources.collections.createCollection(kind: .smart, name: name, parent: parent, rule: rule)
        }
        if let refusal {
            problem = refusal
            NSSound.beep()
        } else {
            sources.library.showFeedback(editing == nil ? "Created the smart collection." : "Saved the smart collection's rule.")
            sources.dismissSheet()
        }
    }
}

/// One group: "Match all / any / none of the following", its rows, and + / − / "Add Group".
struct SmartRuleGroupEditor: View {
    @Binding var draft: SmartRuleDraft
    /// 1 for the rule's root group; a rule nests at most `LibraryRule.maximumDepth` deep.
    let depth: Int
    /// The accessibility path of this group ("rule", "rule.2", …).
    let path: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Match")
                Picker("Match", selection: $draft.match) {
                    Text("all").tag(LibraryRuleMatch.all)
                    Text("any").tag(LibraryRuleMatch.any)
                    Text("none").tag(LibraryRuleMatch.none)
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("\(path).match")
                Text("of the following rules:")
                Spacer(minLength: 0)
            }
            ForEach(Array(draft.rows.indices), id: \.self) { index in
                rowView(index)
            }
            HStack(spacing: 8) {
                Button {
                    draft.rows.append(SmartRuleRow())
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
                .accessibilityIdentifier("\(path).addRule")
                if depth < LibraryRule.maximumDepth {
                    Button {
                        draft.rows.append(SmartRuleRow(group: SmartRuleDraft()))
                    } label: {
                        Label("Add Group", systemImage: "plus.rectangle.on.rectangle")
                    }
                    .accessibilityIdentifier("\(path).addGroup")
                }
            }
            .buttonStyle(.link)
        }
        .font(Theme.secondaryFont)
        .padding(depth > 1 ? 8 : 0)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(depth > 1 ? Theme.separator : Color.clear, lineWidth: 1))
    }

    @ViewBuilder
    private func rowView(_ index: Int) -> some View {
        HStack(alignment: .top, spacing: 6) {
            // Bindings by index are guarded: a row removed above must not be read out of range
            // while the view updates.
            if draft.rows.indices.contains(index), draft.rows[index].group != nil {
                SmartRuleGroupEditor(
                    draft: Binding(
                        get: { draft.rows.indices.contains(index) ? draft.rows[index].group ?? SmartRuleDraft() : SmartRuleDraft() },
                        set: { if draft.rows.indices.contains(index) { draft.rows[index].group = $0 } }
                    ),
                    depth: depth + 1, path: "\(path).\(index + 1)"
                )
            } else {
                SmartRuleRowEditor(
                    row: Binding(
                        get: { draft.rows.indices.contains(index) ? draft.rows[index] : SmartRuleRow() },
                        set: { if draft.rows.indices.contains(index) { draft.rows[index] = $0 } }
                    ),
                    path: "\(path).\(index + 1)"
                )
            }
            Spacer(minLength: 0)
            Button {
                if draft.rows.indices.contains(index) { draft.rows.remove(at: index) }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove this rule")
            .accessibilityIdentifier("\(path).\(index + 1).remove")
            .accessibilityLabel("Remove rule \(index + 1)")
        }
    }
}

/// One condition row: field, operator and value.
struct SmartRuleRowEditor: View {
    @Binding var row: SmartRuleRow
    let path: String

    var body: some View {
        HStack(spacing: 6) {
            Picker("Field", selection: $row.field) {
                // A kept keyword row shows its own field; "Keywords" is not offered for other rows.
                ForEach(row.field == .keyword ? SmartRuleField.allCases : SmartRuleField.offered) { field in
                    Text(field.title).tag(field)
                }
            }
            .labelsHidden()
            .frame(width: 150)
            .accessibilityIdentifier("\(path).field")
            value
        }
    }

    @ViewBuilder
    private var value: some View {
        switch row.field {
        case .rating:
            Picker("Comparison", selection: $row.ratingComparison) {
                ForEach(LibraryRatingComparison.allCases, id: \.self) { comparison in
                    Text(comparison.symbol).tag(comparison)
                }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("\(path).comparison")
            Picker("Stars", selection: $row.stars) {
                ForEach(0...5, id: \.self) { stars in
                    Text(stars == 1 ? "1 star" : "\(stars) stars").tag(stars)
                }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("\(path).stars")
        case .flag:
            Picker("Flag", selection: $row.pick) {
                ForEach([Pick.picked, .unflagged, .rejected], id: \.self) { pick in
                    Text(pick.displayName).tag(pick)
                }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("\(path).flag")
        case .colorLabel:
            chips(ColorLabel.allCases, selection: $row.labels, title: { $0.displayName }, key: { $0.rawValue })
        case .edited:
            Picker("Edited", selection: $row.edited) {
                Text("is edited").tag(true)
                Text("is not edited").tag(false)
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("\(path).edited")
        case .keyword:
            Text(SmartRuleRow.keywordSummary(row.keptKeyword))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("\(path).keyword")
        case .virtualCopy:
            Picker("Virtual Copy", selection: $row.virtualCopy) {
                Text("is a virtual copy").tag(true)
                Text("is a master").tag(false)
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("\(path).virtualCopy")
        case .fileType:
            chips(LibraryFileType.allCases, selection: $row.fileTypes, title: { $0.rawValue }, key: { $0.rawValue })
        case .availability:
            chips(LocationAvailability.allCases, selection: $row.availabilities, title: { $0.rawValue }, key: { $0.rawValue })
        case .camera, .lens:
            Picker("Comparison", selection: $row.nameMode) {
                ForEach(SmartNameMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("\(path).nameMode")
            if row.nameMode == .equals || row.nameMode == .anyOf {
                field($row.name, prompt: row.nameMode == .anyOf ? "Names separated by ;" : "Name as recorded in the file", identifier: "\(path).name", width: 200)
            }
        case .iso, .focalLength:
            Text("from")
            field($row.lower, prompt: row.field == .iso ? "100" : "18", identifier: "\(path).lower", width: 70)
            Text("to")
            field($row.upper, prompt: row.field == .iso ? "6400" : "400", identifier: "\(path).upper", width: 70)
            if row.field == .focalLength { Text("mm") }
        case .captureDate:
            DatePicker("From", selection: $row.fromDate, displayedComponents: .date)
                .labelsHidden()
                .accessibilityIdentifier("\(path).fromDate")
            Text("to")
            DatePicker("To", selection: $row.toDate, displayedComponents: .date)
                .labelsHidden()
                .accessibilityIdentifier("\(path).toDate")
        case .text:
            Picker("Match", selection: $row.textMatch) {
                Text("contains").tag(LibraryTextMatch.contains)
                Text("starts with").tag(LibraryTextMatch.startsWith)
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("\(path).textMatch")
            field($row.text, prompt: "Text", identifier: "\(path).text", width: 120)
            chips(LibraryTextScope.allCases, selection: $row.scope, title: Self.scopeTitle, key: { $0.rawValue })
        }
    }

    static func scopeTitle(_ scope: LibraryTextScope) -> String {
        switch scope {
        case .camera: "camera"
        case .filename: "file name"
        case .lens: "lens"
        case .title: "title"
        case .caption: "caption"
        case .keywords: "keywords"
        }
    }

    private func field(_ text: Binding<String>, prompt: String, identifier: String, width: CGFloat) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.roundedBorder)
            .frame(width: width)
            .writingToolsBehavior(.disabled)
            .accessibilityIdentifier(identifier)
    }

    /// A row of word toggles (never color-only): a selected one is filled and reports "on".
    private func chips<Value: Hashable>(
        _ values: [Value], selection: Binding<Set<Value>>, title: @escaping (Value) -> String, key: @escaping (Value) -> String
    ) -> some View {
        HStack(spacing: 3) {
            ForEach(values, id: \.self) { value in
                let isOn = selection.wrappedValue.contains(value)
                Button {
                    if isOn { selection.wrappedValue.remove(value) } else { selection.wrappedValue.insert(value) }
                } label: {
                    Text(title(value))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(isOn ? Color.primary.opacity(0.22) : Color.clear))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(isOn ? 0.6 : 0.2), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(path).value.\(key(value))")
                .accessibilityLabel(title(value))
                .accessibilityValue(isOn ? "on" : "off")
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }
}
