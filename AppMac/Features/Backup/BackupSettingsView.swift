import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Catalog Settings ▸ Backup (S05b brief section 7.1): the destination with Choose… and the
/// same-disk warning; automatic backups when overdue, the warning threshold and the 7/4/3
/// retention; the fixed "originals are not included" note; the recent runs with Show in Finder.
/// Every change is one `backup.configure` command (no history step).
struct BackupSettingsView: View {
    let scheduler: BackupScheduler
    let controller: BackupUIController
    let done: () -> Void

    @State private var automatic = true
    @State private var overdueHours = 24
    @State private var keepDaily = 7
    @State private var keepWeekly = 4
    @State private var keepMonthly = 3
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Backup")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            GroupBox("Destination") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Back up to:")
                        Text(scheduler.settings?.destinationDisplay ?? "Not chosen")
                            .fontWeight(.medium)
                            .accessibilityIdentifier("backupSettings.destination")
                            .accessibilityValue(scheduler.settings?.destinationDisplay ?? "none")
                        Spacer()
                        Button("Choose…") { controller.chooseDestination() }
                            .accessibilityIdentifier("backupSettings.choose")
                    }
                    if scheduler.sameVolumeWarning {
                        Label("This folder is on the same disk as the catalog, so it won’t protect against a disk failure.",
                              systemImage: "exclamationmark.triangle")
                            .font(Theme.secondaryFont)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("backupSettings.sameVolumeWarning")
                    }
                    if let note = scheduler.destinationNote {
                        // Review F1: an exFAT (or similar) disk works, with weaker guarantees, said once.
                        Label(note, systemImage: "info.circle")
                            .font(Theme.secondaryFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(note)
                            .accessibilityIdentifier("backupSettings.destinationNote")
                    }
                }
                .padding(6)
            }

            GroupBox("Behavior") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Automatically back up when overdue", isOn: $automatic)
                        .accessibilityIdentifier("backupSettings.automatic")
                        .onChange(of: automatic) { apply() }
                    Stepper(value: $overdueHours, in: 1...BackupSettings.maximumOverdueHours) {
                        Text("Warn after \(overdueHours) hours without a backup")
                            .accessibilityIdentifier("backupSettings.overdueHours")
                            .accessibilityValue("\(overdueHours)")
                    }
                    .onChange(of: overdueHours) { apply() }
                    HStack(spacing: 14) {
                        Text("Keep:")
                        Stepper("\(keepDaily) daily", value: $keepDaily, in: 0...BackupRetentionPolicy.maximumDaily)
                            .accessibilityIdentifier("backupSettings.keepDaily")
                            .onChange(of: keepDaily) { apply() }
                        Stepper("\(keepWeekly) weekly", value: $keepWeekly, in: 0...BackupRetentionPolicy.maximumWeekly)
                            .accessibilityIdentifier("backupSettings.keepWeekly")
                            .onChange(of: keepWeekly) { apply() }
                        Stepper("\(keepMonthly) monthly", value: $keepMonthly, in: 0...BackupRetentionPolicy.maximumMonthly)
                            .accessibilityIdentifier("backupSettings.keepMonthly")
                            .onChange(of: keepMonthly) { apply() }
                    }
                    Text("The newest verified backup is never deleted. Backups made before a format update are kept until you delete them.")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(6)
            }

            Text(BackupFailureText.originalsNote)
                .font(Theme.secondaryFont.weight(.medium))
                // Wraps: the originals note is never truncated (ADR-043 item 3; RU-1 screenshot showed "origin…").
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("backupSettings.note")
            // S22a (ADR-059.3): develop presets are shared by all catalogs and live outside the
            // catalog, so a catalog backup does not contain them.
            Text(Self.presetsNote)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("backupSettings.presetsNote")
                .accessibilityValue(Self.presetsNote)

            GroupBox("History") {
                VStack(alignment: .leading, spacing: 4) {
                    if scheduler.history.isEmpty {
                        Text("No backups yet.").foregroundStyle(.secondary)
                    }
                    ForEach(scheduler.history.prefix(8), id: \.backupID) { record in
                        HStack {
                            Text(Self.date(record.finishedAt ?? record.startedAt))
                            Text(Self.state(record))
                                .foregroundStyle(record.state == .complete ? Color.primary : Color.orange)
                            Spacer()
                            Text(record.databaseBytes.map { ByteCountText.text($0 + (record.artifactBytes ?? 0)) } ?? "")
                                .foregroundStyle(.secondary)
                        }
                        .font(Theme.secondaryFont)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("backupSettings.history.\(record.backupID)")
                        .accessibilityValue("state=\(record.state.rawValue) reason=\(record.reason.rawValue) seq=\(record.sourceSequence)")
                    }
                    HStack {
                        Button("Show in Finder") { controller.reveal(scheduler.history.first { $0.state == .complete }) }
                            .accessibilityIdentifier("backupSettings.showInFinder")
                            .disabled(scheduler.settings?.destinationBookmark == nil)
                        Spacer()
                    }
                }
                .padding(6)
            }

            if let error {
                Text(error).font(Theme.secondaryFont).foregroundStyle(.orange).accessibilityIdentifier("backupSettings.error")
            }

            HStack {
                Button("Back Up Now") { controller.backUpNow() }
                    .accessibilityIdentifier("backupSettings.backUpNow")
                    .disabled(scheduler.isRunning)
                Spacer()
                Button("Done", action: done)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("backupSettings.done")
            }
        }
        .padding(20)
        .frame(width: 560)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("backupSettings")
        .onAppear(perform: load)
        .onChange(of: scheduler.settings) { load() }
    }

    private func load() {
        guard let settings = scheduler.settings else { return }
        loaded = false
        automatic = settings.triggerMode == .overdueIdle
        overdueHours = settings.overdueAfterHours
        keepDaily = settings.retention.keepDaily
        keepWeekly = settings.retention.keepWeekly
        keepMonthly = settings.retention.keepMonthly
        // Applying waits for the next run loop so the assignments above are not saved back.
        DispatchQueue.main.async { loaded = true }
    }

    private func apply() {
        guard loaded else { return }
        guard let retention = try? BackupRetentionPolicy(keepDaily: keepDaily, keepWeekly: keepWeekly, keepMonthly: keepMonthly) else {
            error = "Keep at least one backup."
            return
        }
        error = nil
        let mode: BackupTriggerMode = automatic ? .overdueIdle : .manual
        let hours = overdueHours
        Task { @MainActor in
            if let failure = await scheduler.updateSettings(triggerMode: mode, overdueAfterHours: hours, retention: retention) {
                error = BackupFailureText.message(for: failure.code, detail: failure.detail)
            }
        }
    }

    /// ADR-059.3: the backup settings say that develop presets are not in catalog backups.
    static let presetsNote = "Develop presets are not included in catalog backups: they are shared by all catalogs and kept in TruongRoom’s Application Support folder (DevelopPresets)."

    static func date(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    static func state(_ record: BackupRunRecord) -> String {
        switch record.state {
        case .complete: record.reason == .preMigration ? "Verified (before update)" : "Verified"
        case .running: "In progress"
        case .failed: "Failed (\(record.errorCode ?? "error"))"
        case .cancelled: "Cancelled"
        case .abandoned: "Interrupted"
        }
    }
}
