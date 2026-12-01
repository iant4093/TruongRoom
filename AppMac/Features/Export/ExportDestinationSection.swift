import PhotoApplication
import PhotoDomain
import SwiftUI

/// Export ▸ Destination (S21d; S21 brief 5.4; document 32; ADR-052 item 4):
///
/// - **Specific folder**: Choose… (S06; refused folders say why);
/// - **Same folder as original**: each output goes beside its original. A folder imported with
///   Add is read-only for TruongRoom until the user allows saving into it once (Grant… opens a
///   panel at that folder; only that exact folder is accepted). Photos whose folder has no grant
///   are refused with the reason; nothing is ever saved somewhere else instead. Grants are listed
///   under Folder Permissions… and can be revoked;
/// - **Choose folder later**: Queue Export asks for the folder (names are still resolved first);
/// - **Put in subfolder**: one folder name, created at the first output (never through an alias).
struct ExportDestinationSection: View {
    @Bindable var export: ExportController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Destination")
            VStack(alignment: .leading, spacing: 6) {
                Picker("Export to", selection: Binding(get: { export.destinationMode }, set: { export.setDestinationMode($0) })) {
                    ForEach(ExportDestinationMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("export.destination.mode")
                .accessibilityValue(export.destinationMode.rawValue)
                switch export.destinationMode {
                case .specific:
                    Text(export.destination?.displayName ?? "No folder chosen")
                        .font(Theme.bodyFont)
                        .accessibilityIdentifier("export.destination")
                        .accessibilityValue(export.destination?.displayName ?? "none")
                    if let facts = export.destinationFacts {
                        Text("\(facts.fileSystem.uppercased()) · \(ByteCountFormatter.string(fromByteCount: facts.availableBytes, countStyle: .file)) free")
                            .font(Theme.secondaryFont).foregroundStyle(.secondary)
                    }
                    Button("Choose…") { export.chooseDestination() }
                        .accessibilityIdentifier("export.destination.choose")
                case .sameAsOriginal:
                    Text("Each photo is saved in the folder of its original. TruongRoom asks once per imported folder for permission to save there.")
                        .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("export.destination.sameNote")
                case .chooseLater:
                    Text("Queue Export asks for the folder. File names are worked out before anything is saved.")
                        .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("export.destination.laterNote")
                }
                // Grants are asked for whenever any configuration (the panel or a checked preset)
                // saves beside originals in a folder TruongRoom may not write into yet.
                if !export.fanOut.grantsNeeded.isEmpty || export.destinationMode == .sameAsOriginal {
                    ForEach(Array(export.fanOut.grantsNeeded.enumerated()), id: \.element.id) { index, request in
                        HStack(spacing: 6) {
                            Image(systemName: "lock").accessibilityHidden(true)
                            Text("Allow TruongRoom to save into “\(request.displayName)” (\(request.outputs) photo\(request.outputs == 1 ? "" : "s"))")
                                .font(Theme.secondaryFont).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Button("Grant…") { export.grant(request) }
                                .accessibilityIdentifier("export.grant.\(index)")
                        }
                        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
                        // a static-text fact behind the group, under the group's identifier.
                        .background {
                            Color.clear
                                .accessibilityElement()
                                .accessibilityAddTraits(.isStaticText)
                                .accessibilityIdentifier("export.grantRow.\(index)")
                                .accessibilityValue("folder=\(request.displayName) outputs=\(request.outputs)")
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("export.grantRow.\(index).group")
                    }
                }
                // Always reachable: a grant made for a checked "same folder as original" preset must stay
                // listable and revocable after it was given, whatever the panel's own destination mode
                // (the sheet says when there is no grant).
                Button("Folder Permissions…") {
                    export.refreshGrantRows()
                    export.showsFolderPermissions = true
                }
                .accessibilityIdentifier("export.destination.permissions")
                Toggle("Put in subfolder", isOn: Binding(get: { export.subfolderEnabled }, set: { export.setSubfolderEnabled($0) }))
                    .accessibilityIdentifier("export.destination.subfolderToggle")
                if export.subfolderEnabled {
                    TextField("Subfolder name", text: Binding(get: { export.subfolderText }, set: { export.setSubfolderText($0) }))
                        .accessibilityIdentifier("export.destination.subfolder")
                    if let problem = export.subfolderProblem {
                        Text(problem).font(Theme.secondaryFont).foregroundStyle(.orange)
                            .accessibilityIdentifier("export.destination.subfolderProblem")
                    }
                }
                Text("Removable and network disks are not supported in this version.")
                    .font(Theme.secondaryFont).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
        .sheet(isPresented: $export.showsFolderPermissions) {
            ExportFolderPermissionsSheet(export: export)
        }
    }
}
