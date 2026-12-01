import Foundation
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// S19a: the filter bar's state and its one canonical rule (S19 brief section 4), saving and
/// restoring it across launches, and the selection while a filter hides photos (A3, C19-11).
@Suite("S19a filter-bar model: canonical rule, restore, summary, persistence")
struct S19aFilterModelTests {
    static let scope = Set(LibraryTextScope.allCases)

    @Test("An empty bar restricts nothing; each control adds its rule in the canonical order")
    func stateToRule() throws {
        var state = LibraryFilterState()
        #expect(state.rule == nil && state.isEmpty && state.summary == "No filter")

        state.rating = try Rating(3)
        #expect(state.rule == LibraryRule(match: .all, rules: [.condition(.rating(.atLeast, try Rating(3)))]))
        state.picks = [.picked]
        state.labels = [.red]
        state.text = "  0042 "
        state.edited = .unedited
        state.offlineOnly = true
        state.fileTypes = [.raw, .dng]
        #expect(state.rule == LibraryRule(match: .all, rules: [
            .condition(.text(.contains, "0042", scope: Self.scope)),
            .condition(.pick(.picked)),
            .condition(.rating(.atLeast, try Rating(3))),
            .condition(.colorLabel([.red])),
            .condition(.edited(false)),
            .condition(.availability([.offline, .missing, .changed])),
            .condition(.fileType([.raw, .dng])),
        ]))
        #expect(state.summary == "Text “0042” · Picked · Rating ≥ 3 · Red · Unedited · Offline · RAW or DNG")

        // Two flags are an `any` group, in the order rejected, unflagged, picked.
        state.picks = [.picked, .rejected]
        guard case .group(let flags)? = state.rule?.rules[1] else {
            Issue.record("two flags are a group")
            return
        }
        #expect(flags == LibraryRule(match: .any, rules: [.condition(.pick(.rejected)), .condition(.pick(.picked))]))
        #expect(state.summary.contains("Picked or Rejected"))
        // Everything selected excludes nothing, so it is no rule at all.
        state.picks = Set(Pick.allCases)
        state.labels = Set(ColorLabel.allCases)
        state.fileTypes = Set(LibraryFileType.allCases)
        #expect(state.rule?.rules.count == 4, "text, rating, edited and availability remain")
        state.ratingComparison = .equal
        state.rating = Rating.none
        #expect(state.rule?.rules.contains(.condition(.rating(.equal, Rating.none))) == true, "= 0 stars is 'unrated only'")
        #expect(state.summary.contains("Rating = 0"))
        state.labels = [.none]
        #expect(state.summary.contains("No Label"))
        #expect(state.rule?.dependsOnHeadState == true)
        var facts = LibraryFilterState()
        facts.fileTypes = [.raw]
        facts.offlineOnly = true
        #expect(facts.rule?.dependsOnHeadState == false, "file facts never change with a saved edit")
    }

    @Test("The text is trimmed, stripped of control characters and clipped to 256 scalars; white space alone is no rule")
    func effectiveText() {
        var state = LibraryFilterState()
        state.text = "   "
        #expect(state.effectiveText.isEmpty && state.rule == nil)
        state.text = "\tIMG\u{0}_00\u{7F}42\n"
        #expect(state.effectiveText == "IMG_0042")
        state.text = String(repeating: "é", count: 300)
        #expect(state.effectiveText.unicodeScalars.count == 256)
        #expect(LibraryRule.isValidText(state.effectiveText))
        state.text = String(repeating: "a", count: 255) + " b"
        #expect(state.effectiveText == String(repeating: "a", count: 255), "clipping never leaves trailing white space")
        var again = LibraryFilterState()
        again.text = state.effectiveText
        #expect(again.effectiveText == state.effectiveText, "stable")
    }

    @Test("A canonical filter-bar rule restores exactly the bar that wrote it (500 seeded states)")
    func roundTrip() throws {
        // A fixed LCG keeps the test reproducible.
        var seed: UInt64 = 0x19A0_0004
        func next() -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return seed >> 33
        }
        func subset<T: Hashable>(_ values: [T]) -> Set<T> {
            var result = Set<T>()
            for value in values where next() % 3 == 0 { result.insert(value) }
            return result
        }
        var restored = 0
        for iteration in 0..<500 {
            var state = LibraryFilterState()
            if next() % 2 == 0 { state.text = ["0042", "IMG_", "canon eos", "é à", "100-400"][Int(next() % 5)] }
            state.picks = subset(Pick.allCases)
            state.ratingComparison = LibraryRatingComparison.allCases[Int(next() % 3)]
            state.rating = next() % 2 == 0 ? Rating.all[Int(next() % 6)] : nil
            state.labels = subset(ColorLabel.allCases)
            state.edited = LibraryEditedFilter.allCases[Int(next() % 3)]
            state.offlineOnly = next() % 4 == 0
            state.fileTypes = subset(LibraryFileType.allCases)
            // Metadata columns (one value of each kind per column, a few per column at most).
            let pools: [LibraryMetadataColumn: [LibraryFacetValue]] = [
                .date: [.day(20_254), .day(-3), .unknown], .camera: [.text("Canon EOS R7"), .text("Caf\u{E9}"), .unknown],
                .lens: [.text("RF100-400mm"), .unknown], .iso: [.iso(100), .iso(3200), .unknown], .focalLength: [.focalLength(35.5), .focalLength(18), .unknown],
            ]
            for column in LibraryMetadataColumn.allCases where next() % 3 == 0 {
                let values = subset(pools[column] ?? [])
                state.metadata[column] = values.isEmpty ? nil : values
            }
            guard let rule = state.rule else {
                #expect(state.isEmpty)
                continue
            }
            try rule.validate()
            let back = try #require(LibraryFilterState(rule: rule), "iteration \(iteration): \(rule)")
            #expect(back.rule == rule, "iteration \(iteration)")
            #expect(back.summary == state.summary, "iteration \(iteration)")
            restored += 1
        }
        #expect(restored > 400)
    }

    @Test("A rule of another shape is never guessed at: it restores to nothing")
    func nonCanonicalRules() throws {
        let three = LibraryRuleNode.condition(.rating(.atLeast, try Rating(3)))
        let red = LibraryRuleNode.condition(.colorLabel([.red]))
        let cases: [(String, LibraryRule)] = [
            ("empty", LibraryRule(match: .all, rules: [])),
            ("any at the root", LibraryRule(match: .any, rules: [three])),
            ("none at the root", LibraryRule(match: .none, rules: [three])),
            ("rating twice", LibraryRule(match: .all, rules: [three, three])),
            ("order differs from the bar's", LibraryRule(match: .all, rules: [red, three])),
            ("startsWith", LibraryRule(match: .all, rules: [.condition(.text(.startsWith, "IMG", scope: Self.scope))])),
            ("a narrower text scope", LibraryRule(match: .all, rules: [.condition(.text(.contains, "IMG", scope: [.filename]))])),
            ("text with outer white space", LibraryRule(match: .all, rules: [.condition(.text(.contains, " IMG", scope: Self.scope))])),
            ("camera", LibraryRule(match: .all, rules: [.condition(.camera(.equals("Canon EOS R7")))])),
            ("iso", LibraryRule(match: .all, rules: [.condition(.iso(lower: 100, upper: 200))])),
            ("availability other than not-available", LibraryRule(match: .all, rules: [.condition(.availability([.offline]))])),
            ("every label", LibraryRule(match: .all, rules: [.condition(.colorLabel(Set(ColorLabel.allCases)))])),
            ("a group of three flags", LibraryRule(match: .all, rules: [.group(LibraryRule(match: .any, rules: [
                .condition(.pick(.rejected)), .condition(.pick(.unflagged)), .condition(.pick(.picked)),
            ]))])),
            ("a group of the same flag twice", LibraryRule(match: .all, rules: [.group(LibraryRule(match: .any, rules: [
                .condition(.pick(.picked)), .condition(.pick(.picked)),
            ]))])),
            ("flags in the other order", LibraryRule(match: .all, rules: [.group(LibraryRule(match: .any, rules: [
                .condition(.pick(.picked)), .condition(.pick(.rejected)),
            ]))])),
            ("an all group", LibraryRule(match: .all, rules: [.group(LibraryRule(match: .all, rules: [
                .condition(.pick(.picked)), .condition(.pick(.rejected)),
            ]))])),
            ("a group with a rating", LibraryRule(match: .all, rules: [.group(LibraryRule(match: .any, rules: [.condition(.pick(.picked)), three]))])),
            ("a flag and a flag group", LibraryRule(match: .all, rules: [.condition(.pick(.picked)), .group(LibraryRule(match: .any, rules: [
                .condition(.pick(.rejected)), .condition(.pick(.unflagged)),
            ]))])),
        ]
        for (name, rule) in cases {
            #expect(LibraryFilterState(rule: rule) == nil, "\(name)")
        }
    }

    /// A codec double: canonical bytes are a counter, so the test controls every outcome.
    final class Codec: LibraryRuleCodec, @unchecked Sendable {
        var stored: [Data: LibraryRule] = [:]
        var readFailure: PhotoError?

        func encode(_ rule: LibraryRule) throws(PhotoError) -> Data {
            try rule.validate()
            let bytes = Data("rule-\(stored.count)".utf8)
            stored[bytes] = rule
            return bytes
        }

        func decode(_ bytes: Data, context: LibraryRuleDecodeContext) throws(PhotoError) -> LibraryRule {
            if let readFailure { throw readFailure }
            guard let rule = stored[bytes] else { throw PhotoError(.integrityFailure, safeDiagnostic: "unknown bytes") }
            return rule
        }
    }

    @Test("Restore: the same catalog gets its bar back; another catalog, nothing stored, damage and a newer rule start empty and say why")
    func persistence() throws {
        let codec = Codec()
        let catalog = CatalogID()
        var state = LibraryFilterState()
        #expect(LibraryFilterPersistence.ruleBytes(state, codec: codec) == nil, "an empty bar stores nothing")
        state.rating = try Rating(3)
        state.labels = [.red]
        state.text = "0042"
        let bytes = try #require(LibraryFilterPersistence.ruleBytes(state, codec: codec))
        func restore(_ bytes: Data?, _ stored: String?) -> LibraryFilterRestore {
            LibraryFilterPersistence.restore(ruleBytes: bytes, storedCatalogID: stored, catalogID: catalog, codec: codec)
        }
        guard case .restored(let back) = restore(bytes, catalog.description) else {
            Issue.record("the same catalog restores the bar")
            return
        }
        #expect(back.rule == state.rule && back.text == "0042" && back.rating == state.rating && back.labels == [.red])
        #expect(restore(bytes, CatalogID().description) == .none, "a filter is never carried into another catalog")
        #expect(restore(nil, catalog.description) == .none)
        #expect(restore(bytes, nil) == .none)
        #expect(restore(Data("rubbish".utf8), catalog.description) == .unreadable(needsNewerBuild: false))
        #expect(restore(Data(count: LibraryRule.maximumByteCount + 1), catalog.description) == .unreadable(needsNewerBuild: false))
        codec.readFailure = PhotoError(.unsupportedOperation, safeDiagnostic: "newer")
        #expect(restore(bytes, catalog.description) == .unreadable(needsNewerBuild: true))
        codec.readFailure = nil
        // A valid rule that is not a filter-bar rule (a later smart-collection rule, say).
        let other = try codec.encode(LibraryRule(match: .any, rules: [.condition(.edited(true))]))
        #expect(restore(other, catalog.description) == .unreadable(needsNewerBuild: false))
    }

    @Test("Metadata columns: each selection is one canonical `any` group of existing fields, in column order after the attributes")
    func metadataColumnsToRule() throws {
        var state = LibraryFilterState()
        state.rating = try Rating(3)
        let day = LibraryFacetValue.day(ofMilliseconds: 1_750_000_000_000)
        state.metadata[.focalLength] = [.focalLength(35.5), .unknown, .focalLength(18)]
        state.metadata[.camera] = [.text("NIKON Z 6"), .text("Canon EOS R7"), .unknown]
        state.metadata[.date] = [.day(day)]
        state.metadata[.iso] = [.iso(3200), .iso(100)]
        state.metadata[.lens] = [.unknown]
        let bounds = LibraryFacetValue.dayBounds(day)
        let expected = LibraryRule(match: .all, rules: [
            .condition(.rating(.atLeast, try Rating(3))),
            .group(LibraryRule(match: .any, rules: [.condition(.captureTime(lower: bounds.lowerBound, upper: bounds.upperBound))])),
            .group(LibraryRule(match: .any, rules: [.condition(.camera(.anyOf(["Canon EOS R7", "NIKON Z 6"]))), .condition(.camera(.empty(true)))])),
            .group(LibraryRule(match: .any, rules: [.condition(.lens(.empty(true)))])),
            .group(LibraryRule(match: .any, rules: [.condition(.iso(lower: 100, upper: 100)), .condition(.iso(lower: 3200, upper: 3200))])),
            .group(LibraryRule(match: .any, rules: [
                .condition(.focalLength(lower: 18, upper: 18)), .condition(.focalLength(lower: 35.5, upper: 35.5)),
                .group(LibraryRule(match: .none, rules: [.condition(.focalLength(lower: 0, upper: LibraryRule.maximumFocalLength))])),
            ])),
        ])
        #expect(state.rule == expected)
        try expected.validate()
        #expect(state.rule?.dependsOnHeadState == true, "the rating still reads the head")
        #expect(LibraryFilterState(rule: expected) == state, "the bar restores exactly")
        #expect(state.summary.contains("Camera: Canon EOS R7 or NIKON Z 6 or Unknown Camera"), "\(state.summary)")
        #expect(state.summary.contains("Focal Length: 18 mm or 35.5 mm or Unknown Focal Length"), "\(state.summary)")
        #expect(state.summary.contains("ISO Speed: ISO 100 or ISO 3200"), "\(state.summary)")
        var facts = LibraryFilterState()
        facts.metadata[.camera] = [.text("Canon EOS R7")]
        #expect(facts.rule?.dependsOnHeadState == false, "camera, lens, date, ISO and focal length never change with a saved edit")

        // Lightroom's cascade: a column counts under every filter except its own and the columns to its right.
        #expect(state.facetRule(for: .date) == LibraryRule(match: .all, rules: [.condition(.rating(.atLeast, try Rating(3)))]))
        let forLens = try #require(state.facetRule(for: .lens))
        #expect(forLens.rules.count == 3, "rating, date and camera")
        #expect(state.facetRule(for: .focalLength)?.rules.count == 5)
    }

    @Test("Metadata clicks: alone, the same value again clears, ⌘-click toggles, the column cap refuses and changes nothing")
    func metadataClicks() {
        var state = LibraryFilterState()
        let accepted1 = state.selectFacet(.iso(100), in: .iso, extend: false)
        #expect(accepted1)
        #expect(state.metadata[.iso] == [.iso(100)])
        let accepted2 = state.selectFacet(.iso(400), in: .iso, extend: false)
        #expect(accepted2)
        #expect(state.metadata[.iso] == [.iso(400)], "a plain click selects one value")
        let accepted3 = state.selectFacet(.iso(100), in: .iso, extend: true)
        #expect(accepted3)
        #expect(state.metadata[.iso] == [.iso(100), .iso(400)])
        let accepted4 = state.selectFacet(.iso(400), in: .iso, extend: true)
        #expect(accepted4)
        #expect(state.metadata[.iso] == [.iso(100)])
        let accepted5 = state.selectFacet(.iso(100), in: .iso, extend: false)
        #expect(accepted5)
        #expect(state.metadata[.iso] == nil && state.rule == nil, "the single selected value again clears the column")
        for iso in 1...12 {
            let accepted = state.selectFacet(.iso(iso * 100), in: .iso, extend: true)
            #expect(accepted)
        }
        let accepted7 = state.selectFacet(.iso(5000), in: .iso, extend: true)
        #expect(!accepted7, "a thirteenth value is refused")
        #expect(state.metadata[.iso]?.count == 12)
        // The largest bar the caps allow stays within the format's 64 rules.
        state.text = "x"
        state.picks = [.picked, .rejected]
        state.rating = Rating.none
        state.labels = [.red]
        state.edited = .edited
        state.offlineOnly = true
        state.fileTypes = [.raw]
        for day in 0..<11 { _ = state.selectFacet(.day(Int64(day)), in: .date, extend: true) }
        _ = state.selectFacet(.unknown, in: .date, extend: true)
        for length in 1..<12 { _ = state.selectFacet(.focalLength(Double(length)), in: .focalLength, extend: true) }
        _ = state.selectFacet(.unknown, in: .focalLength, extend: true)
        state.metadata[.camera] = Set((0..<63).map { .text("Camera \($0)") } + [.unknown])
        state.metadata[.lens] = Set((0..<63).map { .text("Lens \($0)") } + [.unknown])
        let rule = state.rule
        #expect(rule.map { $0.nodeCount <= LibraryRule.maximumNodes } == true, "\(rule?.nodeCount ?? -1) rules")
        #expect((try? rule?.validate()) != nil)
    }

    @Test("Facet values: floor days (before 1970 too), bounds, keys and display order")
    func facetValues() {
        #expect(LibraryFacetValue.day(ofMilliseconds: 0) == 0)
        #expect(LibraryFacetValue.day(ofMilliseconds: 86_399_999) == 0)
        #expect(LibraryFacetValue.day(ofMilliseconds: -1) == -1)
        #expect(LibraryFacetValue.day(ofMilliseconds: -86_400_000) == -1)
        #expect(LibraryFacetValue.day(ofMilliseconds: -86_400_001) == -2)
        #expect(LibraryFacetValue.dayBounds(-1) == -86_400_000...(-1))
        let first = LibraryFacetValue.day(ofMilliseconds: LibraryRule.captureTimeRange.lowerBound)
        let last = LibraryFacetValue.day(ofMilliseconds: LibraryRule.captureTimeRange.upperBound)
        #expect(LibraryFacetValue.dayBounds(first).lowerBound == LibraryRule.captureTimeRange.lowerBound)
        #expect(LibraryFacetValue.dayBounds(last).upperBound == LibraryRule.captureTimeRange.upperBound)
        #expect(LibraryFacetValue.day(20_254).key == "2025-06-15")
        #expect(LibraryFacetValue.day(-1).key == "1969-12-31")
        #expect(LibraryFacetValue.focalLength(35).key == "35" && LibraryFacetValue.focalLength(35.5).key == "35.5")
        #expect(LibraryFacetValue.focalLength(35.5).displayText(in: .focalLength) == "35.5 mm")
        #expect(LibraryFacetValue.unknown.displayText(in: .camera) == "Unknown Camera")
        let ordered = [LibraryFacetValue.unknown, .text("canon 2"), .text("Canon 10"), .text("Canon 9")].sorted(by: LibraryFacetValue.displayOrder)
        #expect(ordered == [.text("canon 2"), .text("Canon 9"), .text("Canon 10"), .unknown], "Finder order, Unknown last")
    }

    @Test("A metadata group of another shape is never guessed at")
    func nonCanonicalMetadata() throws {
        let day = LibraryFacetValue.dayBounds(20_254)
        let cases: [(String, LibraryRule)] = [
            ("a day that is not a whole day", LibraryRule(match: .any, rules: [.condition(.captureTime(lower: day.lowerBound, upper: day.upperBound - 1))])),
            ("an ISO range", LibraryRule(match: .any, rules: [.condition(.iso(lower: 100, upper: 200))])),
            ("days out of order", LibraryRule(match: .any, rules: [
                .condition(.captureTime(lower: day.lowerBound + 86_400_000, upper: day.upperBound + 86_400_000)),
                .condition(.captureTime(lower: day.lowerBound, upper: day.upperBound)),
            ])),
            ("unknown first", LibraryRule(match: .any, rules: [.condition(.camera(.empty(true))), .condition(.camera(.anyOf(["A"])))])),
            ("camera ==", LibraryRule(match: .any, rules: [.condition(.camera(.equals("A")))])),
            ("mixed columns", LibraryRule(match: .any, rules: [.condition(.camera(.anyOf(["A"]))), .condition(.lens(.anyOf(["B"])))])),
            ("an all group", LibraryRule(match: .all, rules: [.condition(.camera(.anyOf(["A"])))])),
            ("a partial unknown", LibraryRule(match: .any, rules: [.group(LibraryRule(match: .none, rules: [.condition(.iso(lower: 0, upper: 100))]))])),
        ]
        for (name, group) in cases {
            #expect(LibraryMetadataColumn.selection(of: group) == nil, "\(name)")
            #expect(LibraryFilterState(rule: LibraryRule(match: .all, rules: [.group(group)])) == nil, "\(name)")
        }
        // Two groups for one column are not a bar either.
        let camera = LibraryRuleNode.group(LibraryRule(match: .any, rules: [.condition(.camera(.anyOf(["A"])))]))
        #expect(LibraryFilterState(rule: LibraryRule(match: .all, rules: [camera, camera])) == nil)
    }

    @Test("Sort orders have a stored form, a display form and know when a saved change can reorder")
    func sorts() {
        #expect(LibrarySort.standard.storedValue == "captureTime:asc")
        for key in LibrarySortKey.allCases {
            for ascending in [true, false] {
                let sort = LibrarySort(key: key, ascending: ascending)
                #expect(LibrarySort(storedValue: sort.storedValue) == sort)
            }
        }
        for bad in ["", "captureTime", "captureTime:up", "size:asc", "captureTime:asc:x"] {
            #expect(LibrarySort(storedValue: bad) == nil, "\(bad)")
        }
        #expect(LibrarySort(key: .fileName, ascending: false).displayText == "File Name ↓")
        #expect(Set(LibrarySortKey.allCases.filter(\.dependsOnHeadState)) == [.editOrder, .rating, .pick, .colorLabel])
        #expect(LibrarySource.allPhotographs.storedValue == "all")
    }
}

/// A3 (C19-11): the selection holds variant IDs; a filter or sort changes the displayed order,
/// and the selection keeps exactly the IDs that are still displayed.
@Suite("S19a selection while filtered: frozen IDs, ranges by displayed order, focus hand-over")
struct S19aSelectionWhileFilteredTests {
    let ids = (0..<20).map { _ in VariantID() }
    var all: DisplayedOrder { DisplayedOrder(ids: ids, generation: 1) }

    /// The displayed order when a filter keeps only these indices.
    func filtered(_ indices: [Int], generation: Int64 = 2) -> DisplayedOrder {
        DisplayedOrder(ids: indices.map { ids[$0] }, generation: generation)
    }

    @Test("A filter drops exactly the hidden photos from the selection; the focus passes to the next surviving selected photo")
    func hiddenPhotosLeaveTheSelection() {
        var s = LibrarySelectionModel()
        s.click(ids[3])
        s.shiftClick(ids[8], displayed: all) // 3…8 selected, focus 8
        let even = filtered([0, 2, 4, 6, 8, 10, 12, 14, 16, 18])
        s.reconcile(previous: all, current: even)
        #expect(s.selected == [ids[4], ids[6], ids[8]] && s.focused == ids[8])
        // Now the focused photo is hidden too: the next selected photo in the previous order,
        // else the previous one.
        let withoutEight = filtered([0, 2, 4, 6, 10, 12], generation: 3)
        s.reconcile(previous: even, current: withoutEight)
        #expect(s.selected == [ids[4], ids[6]] && s.focused == ids[6], "no selected photo after 8: the previous one")
        // Filters Off: nothing comes back by itself (the selection is what was still displayed).
        s.reconcile(previous: withoutEight, current: DisplayedOrder(ids: ids, generation: 4))
        #expect(s.selected == [ids[4], ids[6]] && s.focused == ids[6])
    }

    @Test("When a filter hides every selected photo, the displayed neighbour becomes the single selection")
    func everythingHidden() {
        var s = LibrarySelectionModel()
        s.click(ids[5])
        s.commandClick(ids[7], displayed: all)
        let current = filtered([0, 1, 2, 9, 10])
        s.reconcile(previous: all, current: current)
        #expect(s.selected == [ids[9]] && s.focused == ids[9], "the next displayed photo after the hidden focus")
        s.reconcile(previous: current, current: filtered([], generation: 3))
        #expect(s.selected.isEmpty && s.focused == nil, "nothing displayed: nothing selected")
    }

    @Test("Shift ranges, ⌘A and arrow keys follow the displayed (filtered, sorted) order, never hidden photos")
    func rangesFollowTheDisplayedOrder() {
        let odd = filtered([1, 3, 5, 7, 9, 11, 13, 15, 17, 19])
        var s = LibrarySelectionModel()
        s.click(ids[3])
        s.shiftClick(ids[11], displayed: odd)
        #expect(s.selected == [ids[3], ids[5], ids[7], ids[9], ids[11]], "the range is over the displayed photos only")
        s.selectAll(displayed: odd)
        #expect(s.selectedCount == 10 && Set(s.selected) == Set(odd.ids), "⌘A selects what is displayed, not the catalog")
        s.click(ids[19])
        s.move(.right, extend: false, columns: 4, visibleRows: 3, displayed: odd)
        #expect(s.focused == ids[19], "the end of the displayed list")
        s.move(.left, extend: true, columns: 4, visibleRows: 3, displayed: odd)
        #expect(s.selected == [ids[17], ids[19]])
        // A descending sort of the same photos: the same IDs stay selected; a new range runs in the new order.
        let descending = DisplayedOrder(ids: odd.ids.reversed(), generation: 3)
        s.reconcile(previous: odd, current: descending)
        #expect(Set(s.selected) == [ids[17], ids[19]])
        s.click(ids[15])
        s.shiftClick(ids[19], displayed: descending)
        #expect(s.selected == [ids[19], ids[17], ids[15]], "the range in the new displayed order")
    }

    @Test("The snapshot a command receives is frozen: displayed order at the key press, unchanged by a later filter")
    func snapshotIsFrozen() {
        var s = LibrarySelectionModel()
        let shown = filtered([2, 4, 6, 8, 10, 12])
        s.click(ids[10])
        s.commandClick(ids[4], displayed: shown)
        s.commandClick(ids[8], displayed: shown)
        let snapshot = s.snapshot(displayed: shown)
        #expect(snapshot.variantIDs == [ids[4], ids[8], ids[10]] && snapshot.displayGeneration == 2)
        // The command's own effect (say, a rating that no longer matches the filter) hides them all.
        s.reconcile(previous: shown, current: filtered([2, 6, 12], generation: 3))
        #expect(snapshot.variantIDs == [ids[4], ids[8], ids[10]], "the frozen targets never change")
        #expect(s.selected == [ids[12]], "the live selection moved on to the next displayed photo")
    }
}
