import Foundation
import PhotoDomain
import Testing

/// S22b domain rules (S22 brief section 9 items 1, 5, 8, 9; ADR-049.3; C5a-13): sidecar pairing,
/// the three label sets, the report bounds, the one summary and the one CSV per import, Reset to
/// Defaults' neutral recipe and its batch labels, and the ADR-073 lens rule.
@Suite("S22b sidecar domain")
struct S22bDomainTests {
    // MARK: Pairing (SC-01)

    @Test("Pairing: same folder, .xmp in any case, the stem NFC-equal; case-insensitive only on a case-insensitive volume")
    func pairing() {
        #expect(SidecarPairing.matches(raw: "DCIM/IMG_1.CR3", sidecar: "DCIM/IMG_1.xmp", caseSensitiveVolume: false))
        #expect(SidecarPairing.matches(raw: "DCIM/IMG_1.CR3", sidecar: "DCIM/IMG_1.XMP", caseSensitiveVolume: true), "the extension is case-insensitive")
        #expect(SidecarPairing.matches(raw: "DCIM/img_1.CR3", sidecar: "DCIM/IMG_1.xmp", caseSensitiveVolume: false))
        #expect(!SidecarPairing.matches(raw: "DCIM/img_1.CR3", sidecar: "DCIM/IMG_1.xmp", caseSensitiveVolume: true))
        // NFC: "é" precomposed vs decomposed.
        #expect(SidecarPairing.matches(raw: "Caf\u{E9}.CR3", sidecar: "Cafe\u{301}.xmp", caseSensitiveVolume: true))
        #expect(!SidecarPairing.matches(raw: "DCIM/IMG_1.CR3", sidecar: "IMG_1.xmp", caseSensitiveVolume: false), "never a parent folder")
        #expect(!SidecarPairing.matches(raw: "DCIM/IMG_1.CR3", sidecar: "DCIM/sub/IMG_1.xmp", caseSensitiveVolume: false))
        #expect(!SidecarPairing.matches(raw: "DCIM/IMG_1.CR3", sidecar: "DCIM/IMG_1.CR3.xmp", caseSensitiveVolume: false))
        #expect(!SidecarPairing.matches(raw: "DCIM/IMG_1.CR3", sidecar: "DCIM/IMG_1.thm", caseSensitiveVolume: false))
    }

    @Test("Another application's <name>.<ext>.xmp is recognized (and never read)")
    func otherApplication() {
        #expect(SidecarPairing.isOtherApplicationSidecar(raw: "DCIM/IMG_1.CR3", sidecar: "DCIM/IMG_1.CR3.xmp", caseSensitiveVolume: false))
        #expect(SidecarPairing.isOtherApplicationSidecar(raw: "DCIM/IMG_1.CR3", sidecar: "DCIM/img_1.cr3.XMP", caseSensitiveVolume: false))
        #expect(!SidecarPairing.isOtherApplicationSidecar(raw: "DCIM/IMG_1.CR3", sidecar: "DCIM/IMG_1.xmp", caseSensitiveVolume: false))
        #expect(SidecarPairing.otherApplicationPairKey(rawRelativePath: "DCIM/IMG_1.CR3") == ImportPairing.pairKey(relativePath: "DCIM/IMG_1.CR3.xmp"))
    }

    // MARK: Labels (C5a-13)

    @Test("Label text of the three known sets maps to a slot (NFC, case-insensitive); other text maps to nothing")
    func labelSets() {
        #expect(XMPLabelSets.slot(for: "Red")?.label == .red)
        #expect(XMPLabelSets.slot(for: "purple")?.label == .purple)
        #expect(XMPLabelSets.slot(for: "Approved")?.label == .green && XMPLabelSets.slot(for: "Approved")?.set == "Bridge Default")
        #expect(XMPLabelSets.slot(for: "To Do")?.label == .purple)
        #expect(XMPLabelSets.slot(for: "To Delete")?.label == .red && XMPLabelSets.slot(for: "Good to Use")?.label == .green)
        #expect(XMPLabelSets.slot(for: "Client pick") == nil)
        #expect(XMPLabelSets.slot(for: "") == nil)
        // No two names of the sets collide under the matching rule.
        let keys = XMPLabelSets.all.flatMap { set in set.labels.map { ImportPaths.destinationKey($0.1) } }
        #expect(Set(keys).count == keys.count)
    }

    // MARK: Report, summary and CSV (A13)

    @Test("Report lists are bounded at 64 entries with a '+N more' tail; counts are taken first")
    func bounds() {
        var report = SidecarReadReport(sidecarFileName: "IMG_1.xmp", outcome: .partial, tableVersion: "t")
        report.deferred = (1...100).map { "Field\($0)" }
        let counts = SidecarCounts(report)
        report.bound()
        #expect(counts.deferred == 100)
        #expect(report.deferred.count == 64 && report.deferred.last == "+37 more")
    }

    static func row(_ outcome: SidecarOutcome, file: String = "IMG_1.CR3", reason: String? = nil, error: String? = nil, label: String? = nil,
                    rating: Int? = nil, assumed: [String] = [], lens: Bool = false, copyDiffers: Bool = false) -> SidecarReportRow {
        SidecarReportRow(
            fileName: file, variantID: VariantID(), outcome: outcome, reason: reason, error: error, sidecarFileName: "IMG_1.xmp",
            sidecarSHA256: try? SHA256Digest(hex: String(repeating: "ab", count: 32)), processVersion: "15.4",
            counts: SidecarCounts(applied: 1, deferred: 2, defaultAssumed: assumed.count), rating: rating, label: label, defaultAssumedFields: assumed,
            lensSettings: lens, copyDiffers: copyDiffers
        )
    }

    @Test("CSV: exactly the 16 brief columns, CRLF, RFC 4180 quoting, formula neutralization, file names only")
    func csv() {
        #expect(SidecarImportReportCSV.header == [
            "file_name", "variant_id", "sidecar_file_name", "sidecar_sha256", "process_version", "outcome", "applied", "substituted", "deferred",
            "unsupported", "unknown", "default_assumed", "unverified_mapping", "rating", "label", "error",
        ])
        let rows = [
            Self.row(.fully, file: "=cmd.CR3", label: "To Print", rating: -1),
            Self.row(.notApplied, file: "a,b.CR3", reason: "presetFile"),
            Self.row(.unreadable, error: "parse.unsupported", copyDiffers: true),
        ]
        let text = SidecarImportReportCSV.render(rows)
        let lines = text.components(separatedBy: "\r\n")
        #expect(lines.count == 5 && lines.last == "", "a header, three rows, a final CRLF")
        #expect(lines[0] == SidecarImportReportCSV.header.joined(separator: ","))
        #expect(lines[1].hasPrefix("'=cmd.CR3,") && lines[1].contains(",fully,1,0,2,0,0,0,0,-1,To Print,"))
        #expect(lines[2].hasPrefix("\"a,b.CR3\",") && lines[2].hasSuffix(",presetFile"))
        #expect(lines[3].hasSuffix(",parse.unsupported; \(SidecarImportSummary.copyDiffersToken)"))
        for line in lines.dropLast() where !line.isEmpty {
            // 16 fields when quoted commas are respected.
            var fields = 1
            var quoted = false
            for character in line {
                if character == "\"" { quoted.toggle() } else if character == ",", !quoted { fields += 1 }
            }
            #expect(fields == 16, "\(line)")
        }
        #expect(SidecarImportReportCSV.suggestedFileName(sourceName: "card") == "card sidecar report.csv")
    }

    @Test("The summary: counts by outcome and reason, default-assumed and unverified fields aggregated per field")
    func summary() {
        var summary = SidecarImportSummary()
        #expect(summary.lines == ["No sidecar (.xmp) files were found next to the imported photos."])
        summary.add(Self.row(.fully, assumed: ["Sharpness"]))
        summary.add(Self.row(.partial, assumed: ["Sharpness", "ColorNoiseReduction"], lens: true))
        summary.add(Self.row(.notApplied, reason: "presetFile"))
        summary.add(Self.row(.unreadable, error: "file.tooLarge", copyDiffers: true))
        #expect(summary.sidecarsFound == 4 && summary.count(.fully) == 1 && summary.count(.partial) == 1)
        #expect(summary.notAppliedByReason == ["presetFile": 1, "file.tooLarge": 1])
        #expect(summary.defaultAssumedByField == ["Sharpness": 2, "ColorNoiseReduction": 1])
        #expect(summary.photosWithLensSettings == 1 && summary.copyMismatches == 1)
        let lines = summary.lines
        #expect(lines.first == "4 sidecars found next to the imported photos.")
        #expect(lines.contains("Default assumed (unverified) for fields the sidecars omit: ColorNoiseReduction (1), Sharpness (2)"))
        #expect(lines.last == "Settings are mapped structurally; no claim is made that they look as they did in Lightroom.")
        #expect(!lines.joined().contains("looks the same"))
    }

    @Test("Outcomes that apply develop settings, and reasons that keep metadata")
    func outcomes() {
        #expect(SidecarOutcome.allCases.filter(\.appliesDevelopSettings) == [.fully, .fullyWithSubstitutions, .partial])
        #expect(SidecarNotAppliedReason.allCases.filter(\.keepsMetadata) == [.processVersionUnsupported, .invalidSettings, .notAvailable])
    }

    // MARK: Reset to Defaults (A14)

    @Test("Reset to Defaults: every operation at its default, the provider configuration (pin) and artifacts kept")
    func neutral() throws {
        let asset = AssetID()
        let pinned = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: try ExposureValue(validating: 1.5))
            .pinning(providerID: "apple-raw", decoderVersion: "9")
            .upgradedToCurrentGraph()
        let neutral = pinned.neutralDefaults()
        #expect(neutral.exposure == .zero && neutral.providerConfig == pinned.providerConfig && neutral.graphVersion == pinned.graphVersion)
        #expect(neutral.isNeutralDefaults && !pinned.isNeutralDefaults)
        let baseline = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        #expect(baseline.isNeutralDefaults, "a never-edited baseline is already neutral (Reset to Defaults is unchanged)")
        #expect(DevelopBatchKind.resetToDefaults.rawValue == "develop.resetToDefaults")
        #expect(DevelopBatchKind.resetToDefaults.eventLabel(count: 3, allItems: true) == "Reset to Defaults")
        #expect(DevelopBatchKind.resetToDefaults.batchLabel(count: 3, allItems: true) == "Reset to Defaults (3 Photos)")
        #expect(EditCommandKind.developBatchKinds.contains("develop.resetToDefaults"))
    }

    @Test("Reset to Defaults keeps an inert operation's values (ADR-096; ADR-115 area review EF finding 12)")
    func neutralKeepsInertDefringe() throws {
        let asset = AssetID()
        let fringe = try DefringeValues(purpleAmount: 5, purpleHueLo: 30, purpleHueHi: 70, greenAmount: 0, greenHueLo: 40, greenHueHi: 60)
        let edited = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: try ExposureValue(validating: 0.5))
            .pinning(providerID: "apple-raw", decoderVersion: "9").upgradedToCurrentGraph().with(defringe: fringe)
        let neutral = edited.neutralDefaults()
        #expect(neutral.exposure == .zero, "every rendered operation is reset")
        if SettingsRegistry.inertRecipeProperties.contains("defringe") {
            #expect(neutral.defringe == fringe, "the inert Defringe values are carried, never reset")
            // A photo whose only non-default is the inert Defringe is already at its defaults: no step.
            let onlyFringe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
                .pinning(providerID: "apple-raw", decoderVersion: "9").upgradedToCurrentGraph().with(defringe: fringe)
            #expect(onlyFringe.isNeutralDefaults, "Reset to Defaults is unchanged for it")
        } else {
            #expect(neutral.defringe == .identity, "a rendered Defringe is reset like every other operation")
        }
        // Every inert property is carried (a new inert operation must be added to the carry).
        #expect(SettingsRegistry.inertRecipeProperties.isSubset(of: DevelopRecipe.carriedInertProperties))
    }

    // MARK: ADR-073

    @Test("The lens rule covers FT-165…FT-191 and names its skip reason")
    func lensRule() {
        #expect(SidecarLensRule.lensRowIDs.count == 27)
        #expect(SidecarLensRule.lensRowIDs.contains("FT-165") && SidecarLensRule.lensRowIDs.contains("FT-191") && !SidecarLensRule.lensRowIDs.contains("FT-192"))
        #expect(SidecarLensRule.skipReason == "sidecarLensSettings")
    }
}
