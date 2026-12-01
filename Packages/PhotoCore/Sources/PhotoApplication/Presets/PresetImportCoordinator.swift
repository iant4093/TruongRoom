import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// The main-actor state of the develop preset library for the Presets panel (S22 brief section
/// 4.2): loading, importing in two steps (classify, then register in one manifest replace),
/// the duplicate choices in between, and the registry operations.
///
/// Nothing is registered until ``PresetLibraryService/commitImport(_:choices:)`` returned, and the
/// report names every file: imported, already imported, listed only, unsupported, or rejected
/// with its reason. A failure leaves the library exactly as it was.
@MainActor
@Observable
public final class PresetImportCoordinator {
    public enum Phase: Sendable, Hashable {
        case idle
        case preparing
        /// A preset with the same external UUID and other bytes is in the library: the user
        /// chooses per member before anything is registered (never a silent overwrite).
        case awaitingChoices(PresetImportPlan)
        case committing
        case finished(PresetImportReport)
        case failed(String)

        public var isBusy: Bool {
            switch self {
            case .preparing, .committing, .awaitingChoices: true
            case .idle, .finished, .failed: false
            }
        }
    }

    public private(set) var snapshot = PresetLibrarySnapshot.empty
    public private(set) var phase = Phase.idle
    public private(set) var isLoaded = false
    /// Why the library cannot be used (a damaged manifest, or one from a newer build). The
    /// files are left untouched; importing and applying stay disabled.
    public private(set) var loadFailure: String?
    /// Presets whose stored source bytes are missing or damaged.
    public private(set) var unreadable: Set<PresetID> = []
    /// The user's choice per member index while ``Phase/awaitingChoices(_:)``.
    public var choices: [Int: PresetDuplicateChoice] = [:]

    @ObservationIgnored private let service: any PresetLibraryService

    public init(service: any PresetLibraryService) {
        self.service = service
    }

    public var capabilityHash: SHA256Digest { service.capabilityHash }

    /// Why the import command is unavailable now, or nil.
    public var importBlockedReason: String? {
        if let loadFailure { return loadFailure }
        if !isLoaded { return "The preset library is loading…" }
        if phase.isBusy { return "An import is in progress" }
        return nil
    }

    // MARK: Load

    public func load() async {
        do {
            let loaded = try await service.load()
            snapshot = loaded.snapshot
            unreadable = Set(loaded.unreadable)
            loadFailure = nil
            isLoaded = true
        } catch {
            isLoaded = false
            loadFailure = Self.loadMessage(for: error)
        }
    }

    // MARK: Import

    /// Classifies the chosen files. When no duplicate needs a choice the import is registered at
    /// once; otherwise the coordinator waits in ``Phase/awaitingChoices(_:)``.
    public func importFiles(_ urls: [URL]) async {
        guard importBlockedReason == nil, !urls.isEmpty else { return }
        phase = .preparing
        choices = [:]
        do {
            let plan = try await service.prepareImport(of: urls)
            if plan.membersNeedingChoice.isEmpty {
                await commit(plan.importID)
            } else {
                phase = .awaitingChoices(plan)
            }
        } catch {
            phase = .failed(Self.message(for: error))
        }
    }

    /// True when every member that needs a choice has one.
    public var choicesComplete: Bool {
        guard case .awaitingChoices(let plan) = phase else { return false }
        return plan.membersNeedingChoice.allSatisfy { choices[$0.index] != nil }
    }

    /// Registers the import with the chosen duplicate handling.
    public func commitChoices() async {
        guard case .awaitingChoices(let plan) = phase, choicesComplete else { return }
        await commit(plan.importID)
    }

    public func cancelImport() async {
        guard case .awaitingChoices(let plan) = phase else { return }
        await service.cancelImport(plan.importID)
        choices = [:]
        phase = .idle
    }

    /// Closes the report or the failure note.
    public func dismissResult() {
        switch phase {
        case .finished, .failed: phase = .idle
        default: break
        }
    }

    private func commit(_ importID: PresetImportID) async {
        phase = .committing
        do {
            let report = try await service.commitImport(importID, choices: choices)
            snapshot = report.snapshot
            phase = .finished(report)
        } catch {
            snapshot = await service.snapshot()
            phase = .failed(Self.message(for: error))
        }
        choices = [:]
    }

    /// S22c: the list takes the snapshot an authoring call returned (New Preset…, Update with
    /// Current Settings), unless a newer one is already shown.
    public func adopt(_ newer: PresetLibrarySnapshot) {
        if newer.sequence >= snapshot.sequence { snapshot = newer }
    }

    // MARK: Reports and registry operations

    public func report(for preset: PresetRecord, destination: PresetDestination?) async -> Result<PresetCompatibilityReport, PhotoError> {
        do {
            let value = try await service.report(for: preset.currentVersionID, destination: destination)
            return .success(value)
        } catch {
            return .failure(Self.typed(error))
        }
    }

    /// Returns a message when the change failed (nothing changed then).
    @discardableResult
    public func rename(_ presetID: PresetID, to name: String) async -> String? {
        await change { try await self.service.rename(presetID, to: name) }
    }

    @discardableResult
    public func setGroup(_ presetID: PresetID, to group: String) async -> String? {
        await change { try await self.service.setGroup(presetID, to: group) }
    }

    @discardableResult
    public func setFavorite(_ presetID: PresetID, _ favorite: Bool) async -> String? {
        await change { try await self.service.setFavorite(presetID, favorite) }
    }

    @discardableResult
    public func delete(_ presetID: PresetID) async -> String? {
        await change { try await self.service.delete(presetID) }
    }

    private func change(_ body: () async throws -> PresetLibrarySnapshot) async -> String? {
        guard isLoaded, loadFailure == nil else { return loadFailure ?? "The preset library is loading…" }
        do {
            snapshot = try await body()
            return nil
        } catch {
            snapshot = await service.snapshot()
            return Self.message(for: error)
        }
    }

    // MARK: Messages

    static func typed(_ error: any Error) -> PhotoError {
        (error as? PhotoError) ?? PhotoError(.ioFailure, safeDiagnostic: "preset library error: \(type(of: error))")
    }

    public static func message(for error: any Error) -> String {
        let typed = Self.typed(error)
        switch typed.code {
        case .diskFull: return "There isn't enough disk space for the preset library. Nothing was imported."
        case .permissionDenied: return "TruongRoom can't write its preset library. Nothing was changed."
        case .staleGeneration: return "The preset library changed in another window. Nothing was changed; try again."
        case .integrityFailure: return "The preset library reported a problem (\(typed.safeDiagnostic)). Nothing was changed."
        case .invalidInput: return "That isn't possible: \(typed.safeDiagnostic)."
        default: return "The preset library couldn't be changed (\(typed.code.rawValue)). Nothing was changed."
        }
    }

    public static func loadMessage(for error: any Error) -> String {
        let typed = Self.typed(error)
        switch typed.code {
        case .unsupportedFormat:
            return "The preset library was written by a newer TruongRoom, so this build leaves it untouched. Presets are unavailable."
        case .integrityFailure:
            return "The preset library's index is damaged, so this build leaves it untouched. Presets are unavailable (\(typed.safeDiagnostic))."
        case .permissionDenied:
            return "TruongRoom can't read its preset library. Presets are unavailable."
        default:
            return "The preset library couldn't be read (\(typed.code.rawValue)). Presets are unavailable."
        }
    }
}
