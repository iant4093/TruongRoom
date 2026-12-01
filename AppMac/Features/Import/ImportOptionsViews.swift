import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The import sheet's options (S19d; S19 brief 5.3–5.6; docs/33:30; WF-18/19). Copy only: the
/// destination layout, File Renaming, the second copy and other files. Any import (and
/// Synchronize Folder's sheet): Apply During Import (develop preset, metadata template,
/// keywords) and Eject when done for a removable source. Every control acts; what cannot apply is
/// shown disabled with its reason, never as a control that does nothing.
struct ImportOptionsSection: View {
    @Bindable var imports: ImportController

    private var copying: Bool { imports.mode == .copy && imports.syncTarget == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if copying {
                destinationOptions
                renameOptions
                secondCopyOptions
                Toggle("Copy other files alongside (videos, audio notes; not catalogued)", isOn: $imports.copyOtherFiles)
                    .accessibilityIdentifier("import.copyOtherFiles")
            }
            applyOptions
            if imports.syncTarget == nil {
                Toggle("Eject the card when done", isOn: $imports.ejectWhenDone)
                    .disabled(!imports.sourceIsEjectable)
                    .help(imports.sourceIsEjectable ? "Ejects the source volume after the import completes." : "The source is not on a removable volume.")
                    .accessibilityIdentifier("import.eject")
            }
            if let problem = imports.optionsProblem {
                Text(problem)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("import.optionsProblem")
                    .accessibilityValue(problem)
            }
        }
        .font(Theme.secondaryFont)
    }

    private var destinationOptions: some View {
        HStack(spacing: 8) {
            Text("Organize")
                .frame(width: 80, alignment: .leading)
            Picker("Organize", selection: $imports.copyLayout) {
                Text("By date: YYYY/YYYY-MM-DD").tag(CopyLayout.byCaptureDate)
                Text("By date: YYYY-MM-DD").tag(CopyLayout.byCaptureDateFlat)
                Text("Into one folder").tag(CopyLayout.singleFolder)
                Text("Keep source folders").tag(CopyLayout.keepSourceFolders)
            }
            .labelsHidden()
            .accessibilityIdentifier("import.layout")
            if imports.copyLayout == .singleFolder {
                TextField("Folder name", text: $imports.layoutFolderName)
                    .frame(width: 140)
                    .accessibilityIdentifier("import.layoutFolder")
            }
        }
    }

    private var renameOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Rename")
                    .frame(width: 80, alignment: .leading)
                Picker("Rename", selection: $imports.renameChoice) {
                    ForEach(ImportRenameChoice.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("import.rename")
            }
            if imports.renameChoice == .custom {
                TextField("{date:YYYYMMDD}-{originalNumber}", text: $imports.customTemplateText)
                    .accessibilityIdentifier("import.renameTemplate")
            }
            if imports.renameChoice != .none {
                // Only the fields the chosen template reads (a field that changes nothing is not shown).
                let template = try? imports.renameTemplate?.get()
                if template?.usesCustomText == true || template?.usesSequence == true {
                    HStack(spacing: 8) {
                        if template?.usesCustomText == true {
                            TextField("Custom Text", text: $imports.customText)
                                .frame(width: 180)
                                .accessibilityIdentifier("import.renameCustomText")
                        }
                        if template?.usesSequence == true {
                            Text("Start number")
                            TextField("1", value: $imports.startNumber, format: .number)
                                .frame(width: 70)
                                .accessibilityIdentifier("import.renameStart")
                        }
                    }
                }
                if let example = imports.renameExample {
                    Text(example)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("import.renameExample")
                        .accessibilityValue(example)
                }
            }
        }
    }

    private var secondCopyOptions: some View {
        HStack(spacing: 8) {
            Toggle("Make a second copy to", isOn: $imports.makeSecondCopy)
                .accessibilityIdentifier("import.secondCopy")
            Text(imports.secondCopyFolder?.lastPathComponent ?? "No folder chosen")
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(imports.secondCopyFolder == nil ? .secondary : .primary)
                .accessibilityIdentifier("import.secondCopyName")
                .accessibilityValue(imports.secondCopyFolder?.lastPathComponent ?? "")
            Button("Choose…") { imports.chooseSecondCopyFolder() }
                .accessibilityIdentifier("import.chooseSecondCopy")
        }
        .help("Each copied file is also written, verified, into “Imported on <date>” inside this folder. It is a backup, never the catalog's original.")
    }

    private var applyOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Apply During Import").font(Theme.sectionHeaderFont)
            HStack(spacing: 8) {
                Text("Develop")
                    .frame(width: 80, alignment: .leading)
                Picker("Develop preset", selection: $imports.presetID) {
                    Text("None").tag(PresetID?.none)
                    ForEach(imports.presets) { entry in
                        Text(entry.title).tag(PresetID?.some(entry.id))
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("import.preset")
            }
            if imports.presets.isEmpty {
                Text("Only Fully supported presets can be applied during import; none is available.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("import.presetNote")
            }
            HStack(spacing: 8) {
                Text("Metadata")
                    .frame(width: 80, alignment: .leading)
                Picker("Metadata template", selection: $imports.templateID) {
                    Text("None").tag(MetadataTemplateID?.none)
                    ForEach(imports.templates) { template in
                        Text(template.name).tag(MetadataTemplateID?.some(template.id))
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("import.metadataTemplate")
            }
            HStack(spacing: 8) {
                Text("Keywords")
                    .frame(width: 80, alignment: .leading)
                TextField("Travel, Places > Japan > Kyoto", text: $imports.keywordsText)
                    .accessibilityIdentifier("import.keywords")
            }
            Text("Each is recorded as one step in the photo's history, after Import.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
