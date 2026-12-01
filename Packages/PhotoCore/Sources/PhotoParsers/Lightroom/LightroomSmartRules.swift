/// A structural summary of one Lightroom smart-collection rule table (S23a): how many rules and
/// nested groups it has and which criteria it names. Rule **values** (keyword text, dates) are
/// not kept. Converting the rules to TruongRoom's filter model belongs to the import step
/// (S23b); the preview only counts.
///
/// Observed form (Q12): `s = { { criteria = "rating", operation = ">=", value = 3, }, combine =
/// "intersect", }`, where an item without `criteria` that holds items of its own is a nested group.
public struct LightroomSmartRuleSummary: Sendable, Hashable {
    public let ruleCount: Int
    public let groupCount: Int
    /// Distinct `criteria` names in first-seen order, at most ``LightroomSmartRules/maximumCriteria``
    /// names of at most ``LightroomSmartRules/maximumCriterionBytes`` bytes each.
    public let criteria: [String]
    /// Items that are neither a rule nor a group, or rules whose `criteria`/`operation` is not
    /// a string.
    public let unreadableItems: Int
}

public enum LightroomSmartRules {
    public static let maximumCriteria = 64
    public static let maximumCriterionBytes = 64

    public static func summarize(_ bytes: [UInt8], limits: LuaTableLimits = .catalog) throws(ParseFailure) -> LightroomSmartRuleSummary {
        try summarize(try LuaTableParser.parse(bytes, limits: limits))
    }

    public static func summarize(_ document: LuaDocument) throws(ParseFailure) -> LightroomSmartRuleSummary {
        guard document.name == LightroomDevelopSettings.documentName else {
            throw ParseFailure(.malformed, "unexpected top-level name", offset: 0)
        }
        var state = State()
        state.walk(document.table)
        return LightroomSmartRuleSummary(
            ruleCount: state.rules, groupCount: state.groups, criteria: state.criteria, unreadableItems: state.unreadable
        )
    }

    private struct State {
        var rules = 0
        var groups = 0
        var unreadable = 0
        var criteria: [String] = []
        var seen = Set<[UInt8]>()

        /// The parser bounds the depth (≤32), so this recursion is bounded too.
        mutating func walk(_ group: LuaTable) {
            for item in group.array {
                guard let table = item.tableValue else {
                    unreadable += 1
                    continue
                }
                if let criterion = table["criteria"] {
                    guard let name = criterion.stringValue, table["operation"]?.stringValue != nil else {
                        unreadable += 1
                        continue
                    }
                    rules += 1
                    let bytes = Array(name.utf8)
                    if bytes.count <= LightroomSmartRules.maximumCriterionBytes, criteria.count < LightroomSmartRules.maximumCriteria,
                       seen.insert(bytes).inserted {
                        criteria.append(name)
                    }
                } else if !table.array.isEmpty {
                    groups += 1
                    walk(table)
                } else {
                    unreadable += 1
                }
            }
        }
    }
}
