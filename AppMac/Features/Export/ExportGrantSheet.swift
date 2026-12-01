import PhotoApplication
import PhotoDomain
import SwiftUI

/// Folder Permissions… (S21d; C21-4; ADR-052 item 4 "asks once per folder"): the imported folders
/// TruongRoom may save exported photos into ("same folder as original"), each revocable. Only active
/// grants are listed: a revoked folder disappears from the sheet (its record stays). Revoking
/// keeps queued items honest: they fail with "No permission to save beside this original" until
/// permission is granted again; nothing is saved elsewhere.
///
/// The grant itself is the system folder panel (`export.grantPanel`), pre-pointed at the
/// original's folder with the prompt Grant (ExportController+Presets.swift).
struct ExportFolderPermissionsSheet: View {
    @Bindable var export: ExportController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Folder Permissions").font(Theme.bodyFont.weight(.semibold))
            Text("TruongRoom may save exported photos beside the originals in these folders.")
                .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if export.grantRows.isEmpty {
                Text("No folders yet.").font(Theme.secondaryFont).foregroundStyle(.secondary)
                    .accessibilityIdentifier("export.permissions.empty")
            } else {
                ForEach(Array(export.grantRows.enumerated()), id: \.element.id) { index, row in
                    HStack(spacing: 8) {
                        Image(systemName: row.revoked ? "lock" : "folder").accessibilityHidden(true)
                        Text(row.sourceName).font(Theme.bodyFont).lineLimit(1).truncationMode(.middle)
                        Text(row.revoked ? "Revoked" : "Allowed").font(Theme.secondaryFont).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if !row.revoked {
                            Button("Revoke") { export.revokeGrant(row) }
                                .accessibilityIdentifier("export.permission.\(index).revoke")
                        }
                    }
                    // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
                    // a static-text fact behind the group, under the group's identifier.
                    .background {
                        Color.clear
                            .accessibilityElement()
                            .accessibilityAddTraits(.isStaticText)
                            .accessibilityIdentifier("export.permission.\(index)")
                            .accessibilityValue("folder=\(row.sourceName) revoked=\(String(row.revoked))")
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("export.permission.\(index).group")
                }
            }
            HStack {
                Spacer()
                Button("Done") { export.showsFolderPermissions = false }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("export.permissions.done")
            }
        }
        .padding(20)
        .frame(width: 420)
        // As every sheet root: contain the children first (S21d campaign; the watermark sheet's aaa9b243).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export.permissions")
    }
}
