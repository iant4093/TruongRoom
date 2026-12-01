import PhotoApplication
import PhotoDomain
import SwiftUI

/// Root SwiftUI view hosted in the main window. Shows exactly one workspace; each root
/// carries a `workspace.<name>` accessibility identifier so UI tests can assert which one
/// is visible.
struct WorkspaceContainerView: View {
    let controller: WorkspaceController
    let catalog: CatalogController
    let library: LibraryController
    let imports: ImportController
    let develop: DevelopController
    let backup: BackupUIController
    /// S06: the Export workspace's draft, settings and queue.
    let export: ExportController
    /// S07: background preview building (Library footer).
    let previews: PreviewBuildController
    /// S07: test-only labels (simulated memory pressure), never silent.
    let diagnostics: DiagnosticsStatus

    var body: some View {
        VStack(spacing: 0) {
            // S05: the persistent save-failure banner and the recovery notice, above every workspace.
            SaveStatusBanners(edits: develop.edits)
            // S20a: the running Paste / Sync / Reset / Auto Tone batch (progress, Pause, Cancel) and its report.
            if let sync = develop.syncSettings {
                DevelopBatchBar(sync: sync)
            }
            // S05b: the overdue / location unavailable / backup failed banner (nonmodal).
            BackupBannerView(scheduler: backup.scheduler, controller: backup)
            if let text = diagnostics.simulatedPressureText {
                Text(text)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
                    .accessibilityIdentifier("diagnostics.simulatedPressure")
                    .accessibilityValue(text)
            }
            if let text = diagnostics.refusedLocationText {
                Text(text)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
                    .accessibilityIdentifier("diagnostics.refusedLocation")
                    .accessibilityValue(text)
            }
            workspaces
        }
        .frame(
            minWidth: LayoutMetrics.minimumContentSize.width,
            minHeight: LayoutMetrics.minimumContentSize.height
        )
        .background(Theme.panelBackground)
    }

    private var workspaces: some View {
        GeometryReader { geometry in
            Group {
                switch controller.active {
                case .library:
                    LibraryWorkspaceView(
                        contentWidth: geometry.size.width, catalogSummary: catalog.summary, library: library, imports: imports,
                        edits: develop.edits, previews: previews
                    )
                        .region("workspace.library", label: "Library workspace")
                case .develop:
                    DevelopWorkspaceView(contentWidth: geometry.size.width, develop: develop)
                        .region("workspace.develop", label: "Develop workspace")
                case .export:
                    ExportWorkspaceView(export: export)
                        .region("workspace.export", label: "Export workspace")
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }
}
