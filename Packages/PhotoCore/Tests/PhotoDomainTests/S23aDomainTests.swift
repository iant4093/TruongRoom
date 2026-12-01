import Foundation
import PhotoDomain
import Testing

/// S23a: the value types and display text of the Lightroom import preview.
@Suite("S23a Lightroom preview model")
struct S23aDomainTests {
    static let refusals: [LightroomSourceRefusal] = [
        .lockPresent, .rollbackJournalPresent, .notADatabase, .unsupportedVersion(found: "1300000"), .unsupportedVersion(found: nil),
        .changedWhileCopying, .folderAccessRequired, .damaged, .notALightroomCatalog,
    ]

    @Test("Only catalog versions 1400000 and 1504001 are supported")
    func versions() {
        #expect(LightroomCatalogVersion.supportedDatabaseVersions == [1_400_000, 1_504_001])
        #expect(LightroomCatalogVersion(databaseVersion: "1504001", cameraRawVersion: "18.0.0").numericDatabaseVersion == 1_504_001)
        #expect(LightroomCatalogVersion(databaseVersion: "1400000.0", cameraRawVersion: nil).isSupported)
        for text in ["1504002", "1300000", "15.04001", "1504001x", "-1504001", "", "99999999999"] {
            #expect(!LightroomCatalogVersion(databaseVersion: text, cameraRawVersion: nil).isSupported, "\(text)")
        }
        #expect(LightroomCatalogVersion(databaseVersion: nil, cameraRawVersion: nil).numericDatabaseVersion == nil)
    }

    @Test("Every refusal has actionable text, a stable reference name and survives coding as an error detail")
    func refusalText() throws {
        var references = Set<String>()
        for refusal in Self.refusals {
            let text = LightroomImportText.refusal(refusal)
            #expect(text.count > 20 && text.hasSuffix("."))
            #expect(!text.contains("/"), "no path in a message")
            references.insert(LightroomImportText.referenceName(refusal))
            let detail = PhotoErrorDetail.lightroomSource(refusal)
            #expect(try JSONDecoder().decode(PhotoErrorDetail.self, from: JSONEncoder().encode(detail)) == detail)
            let error = PhotoError(.unsupportedFormat, detail: detail, safeDiagnostic: "x")
            #expect(LightroomImportText.message(for: error) == text)
        }
        #expect(references.count == 8)
        #expect(LightroomImportText.refusal(.lockPresent) == "Lightroom has this catalog open. Quit Lightroom and try again.")
        #expect(LightroomImportText.refusal(.unsupportedVersion(found: "1300000")).contains("catalog format 1300000"))
        #expect(LightroomImportText.refusal(.unsupportedVersion(found: "1300000")).contains("1400000 and 1504001"))
        #expect(LightroomImportText.refusal(.unsupportedVersion(found: nil)).contains("an unknown catalog format"))
        #expect(LightroomImportText.message(for: PhotoError(.diskFull, safeDiagnostic: "x")).contains("free space"))
        #expect(LightroomImportText.message(for: PhotoError(.cancelled, safeDiagnostic: "x")) == "The preview was cancelled.")
    }

    @Test("Every preview item belongs to the family its key names, has a label, and keys are unique")
    func items() {
        #expect(Set(LightroomPreviewItem.allCases.map(\.rawValue)).count == LightroomPreviewItem.allCases.count)
        for item in LightroomPreviewItem.allCases {
            #expect(item.rawValue.hasPrefix(item.family.rawValue + "."), "\(item.rawValue)")
            let label = LightroomImportText.label(item, name: "Name")
            #expect(!label.isEmpty && !label.contains(item.rawValue), "a label is text, never the key")
        }
        for family in LightroomPreviewFamily.allCases {
            #expect(!LightroomImportText.familyTitle(family).isEmpty)
            #expect(LightroomPreviewItem.allCases.contains { $0.family == family })
        }
        #expect(LightroomImportText.familyTitle(.masks) == "Masks needing regeneration")
        #expect(LightroomImportText.label(.editsCameraProfile, name: "Camera Faithful").contains("“Camera Faithful”"))
        for family in LightroomSchemaFamily.allCases { #expect(LightroomImportText.familySkipped(family).contains("skipped")) }
        for outcome in LightroomDevelopOutcome.allCases { #expect(!LightroomImportText.outcome(outcome).isEmpty) }
        for decision in LightroomRootDecision.allCases { #expect(!LightroomImportText.decision(decision).isEmpty) }
    }

    @Test("AI selection names follow the observed candidate mappings; unknown identifiers are named by number, never guessed")
    func aiSelections() {
        let cases: [(Int?, Int?, Bool, String)] = [
            (1, nil, false, "Subject"), (1, nil, true, "Background (inverted subject)"), (2, nil, false, "Sky"), (3, 2, false, "Facial skin"),
            (3, 3, false, "Iris and pupil"), (3, 4, false, "Body skin"), (3, 5, false, "Hair"), (3, 6, false, "Lips"), (3, 9, false, "Eyebrows"),
            (3, 10, false, "Person part 10"), (3, nil, false, "Person part"), (4, nil, false, "Other selection (type 4)"), (nil, 2, false, "Other selection"),
        ]
        for (subType, category, inverted, expected) in cases {
            #expect(LightroomImportText.aiSelectionName(subType: subType, subCategory: category, inverted: inverted) == expected)
        }
        #expect(LightroomImportText.moduleName(creationID: "com.adobe.ag.book.book") == "Book")
        #expect(LightroomImportText.moduleName(creationID: "com.adobe.ag.slideshow.slideshow") == "Slideshow")
        #expect(LightroomImportText.moduleName(creationID: "com.adobe.ag.print.unsaved") == "Print")
        #expect(LightroomImportText.moduleName(creationID: "com.adobe.ag.webGallery") == "Web")
        #expect(LightroomImportText.moduleName(creationID: "com.example.plugin") == "Other Lightroom")
        #expect(LightroomImportText.moduleName(creationID: "") == "Other Lightroom")
    }

    @Test("Report: counts by item and name, source-unchanged by hash, root status text without paths")
    func report() throws {
        let digest = try SHA256Digest(hex: String(repeating: "0f", count: 32))
        let file = LightroomSourceFile(role: .catalog, byteLength: 10, sha256: digest)
        let root = LightroomRootRecord(id: 1, name: "RootA", absolutePath: "/Volumes/Old/RootA/", relativePathFromCatalog: nil, folderCount: 2, photoCount: 9)
        var located = LightroomRootPreview(root: root, status: .located, matchedFiles: 6, checkedFiles: 7, decision: .useFolder, resolvedFolderName: "RootA")
        let report = LightroomPreviewReport(
            catalogFileName: "Synthetic.lrcat", version: LightroomCatalogVersion(databaseVersion: "1504001", cameraRawVersion: nil),
            openMode: .withWriteAheadLog, sourceFiles: [file], sourceFilesAfter: [file],
            entries: [
                LightroomPreviewEntry(.photosTotal, count: 14), LightroomPreviewEntry(.editsCameraProfile, name: "Camera Faithful", count: 5),
                LightroomPreviewEntry(.editsCameraProfile, name: "Adobe Standard", count: 3), LightroomPreviewEntry(.masksRadial, count: 3),
            ],
            roots: [located], skippedFamilies: [], classification: nil
        )
        #expect(report.sourceUnchanged)
        #expect(report.count(.editsCameraProfile) == 8 && report.count(.editsCameraProfile, name: "Camera Faithful") == 5)
        #expect(report.count(.masksAI) == 0)
        #expect(report.entries(in: .edits).count == 2 && report.entries(in: .masks).count == 1)
        #expect(LightroomImportText.rootStatus(located) == "Located in “RootA” — 6 of 7 files found")
        located.status = .notFound
        #expect(LightroomImportText.rootStatus(located) == "Not found on this Mac")
        located.status = .foundNextToCatalog
        #expect(!LightroomImportText.rootStatus(located).contains("/"))
        #expect(located.id == 1)
    }
}
