import Foundation
import os
import PhotoContracts
import PhotoDomain

/// Resolves source roots (import sources and Copy destinations) to URLs for the open
/// catalog, keeping one security-scoped access per root for the session (C-3: one bookmark
/// per root, relative paths per location). Used by import (resume, retry), the grid's
/// thumbnail reads, Develop, preview building and export. Nothing here reads or writes a file.
///
/// A first resolution can fail in two different ways (alpha review finding R1):
///
/// - **Not an answer about the folder** — no catalog is open yet, the catalog read of the
///   root's row failed, or the bookmark resolve itself failed with a `transient` error (the volume
///   was busy; review F4). Tried again a few times at once (`transientAttempts`), then thrown as a
///   `transient` error and **never remembered**: the next call starts over. The resolution runs in
///   its own task, so a caller that is cancelled while it waits (Develop's neighbor prefetch,
///   cancelled by the next arrow key) cannot fail it for everyone else. Before this rule a
///   cancelled caller's catalog read (`cancelled`) was remembered as the root's failure, and every
///   photo of that folder showed "Original offline — not rendered" until the next launch.
/// - **An answer about the folder** — the root's bookmark does not resolve (folder deleted, disk
///   not attached, access refused), or the open catalog has no such root. Remembered, so an
///   offline folder costs one bookmark round trip and not one per thumbnail, but only for
///   `failureRecheckInterval`: the first call after that resolves again, so a disk that came back
///   is found without a relaunch.
///
/// `isTransient(_:)` is the one classification of the two cases, for this actor and for its callers.
///
/// Concurrent first calls for a root share one resolution and therefore one security scope.
///
/// **Catalog sessions.** `reset()` ends a session's scopes (the catalog closed, or another one
/// opened; it is also called right after a catalog opens). A resolution that was in flight then
/// belongs to the old session: its answer is not stored and its scope is ended. A caller that was
/// waiting for it is not sent away with an error: `url(for:)` asks once more, against the session
/// that is open now (one extra round, never more; review F3), so the first thumbnail or the first
/// Develop open after a catalog opens cannot lose that race.
public actor SourceRootResolver {
    private struct Entry {
        let url: URL
        let scope: (any ScopedSourceAccess)?
    }

    /// A failure that is an answer about the folder, and when it is next checked again.
    private struct Failure {
        let error: PhotoError
        let recheckAt: ContinuousClock.Instant
    }

    private enum Outcome {
        case resolved(URL, any ScopedSourceAccess)
        case definitive(PhotoError)
        case transient(PhotoError)
    }

    /// How long an unresolvable root is remembered before the next call resolves it again.
    public static let defaultFailureRecheckInterval: Duration = .seconds(10)
    /// Immediate attempts while the failure says nothing about the folder.
    public static let transientAttempts = 3
    public static let defaultTransientRetryDelay: Duration = .milliseconds(100)

    private static let log = Logger(subsystem: "app.truongroom.TruongRoom", category: "sourceRoots")

    private let sessions: CatalogSessionController
    private let sourceAccess: any SourceAccess
    private let failureRecheckInterval: Duration
    private let transientRetryDelay: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var entries: [SourceRootID: Entry] = [:]
    private var failures: [SourceRootID: Failure] = [:]
    /// The one resolution in flight per root; every concurrent caller awaits it.
    private var resolving: [SourceRootID: Task<URL, any Error>] = [:]
    /// Bumped by `reset()`: a resolution that started for an earlier catalog session stores nothing.
    private var generation = 0

    public init(
        sessions: CatalogSessionController, sourceAccess: any SourceAccess,
        failureRecheckInterval: Duration = SourceRootResolver.defaultFailureRecheckInterval,
        transientRetryDelay: Duration = SourceRootResolver.defaultTransientRetryDelay,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.sessions = sessions
        self.sourceAccess = sourceAccess
        self.failureRecheckInterval = failureRecheckInterval
        self.transientRetryDelay = transientRetryDelay
        self.now = now
    }

    /// Registers a folder the user just chose in a panel.
    ///
    /// - Precondition: `url` comes from an open panel (or a drop) **in this process, in this
    ///   launch**. The sandbox then already grants this process access to it until it quits, so no
    ///   security scope is begun for it, and ending the scope an earlier bookmark resolution of the
    ///   same root began is safe: the panel's grant does not depend on that scope. A URL from any
    ///   other origin (a stored path, a bookmark resolved elsewhere, another process) must not be
    ///   registered: it would be handed out without access, and the scope that did grant access
    ///   would have been ended. Such a root is resolved through `url(for:)` instead.
    public func register(rootID: SourceRootID, url: URL) {
        entries[rootID]?.scope?.end()
        entries[rootID] = Entry(url: url, scope: nil)
        failures[rootID] = nil
    }

    /// The root's folder URL, resolving its bookmark on first use. A stale bookmark that
    /// could be refreshed is stored again when the catalog is writable.
    ///
    /// Throws a `transient` error when the failure says nothing about the folder (ask again), and
    /// the bookmark's own error (`sourceUnavailable`, `permissionDenied`) when the folder cannot
    /// be reached. `isTransient(_:)` tells the two apart.
    public func url(for rootID: SourceRootID) async throws -> URL {
        let asked = generation
        do {
            let url = try await answer(for: rootID)
            if generation == asked { return url }
        } catch {
            if generation == asked { throw error }
        }
        // `reset()` ran while this caller waited: whatever came back, a URL or an error, belongs to
        // a session that is over (its scope is ended, its failure says nothing about the catalog
        // open now). Ask once more against the current session (review F3). One extra round only:
        // if the session changes again during it, the caller gets a transient error and asks again
        // itself.
        let second = generation
        let url = try await answer(for: rootID)
        guard generation == second else { throw Self.sessionChanged }
        return url
    }

    /// The one classification of a failed resolution, for this actor and for its callers (the
    /// grid's thumbnail loader; review F4): true when the failure says nothing about the folder
    /// and the caller should ask again, false when it is an answer about the folder (offline,
    /// deleted, access refused, not in the catalog) or a refused request (an unsafe relative path).
    /// Every error `url(for:)` and `fileURL(rootID:relativePath:)` throw after a transient outcome
    /// has `retryability == .transient`, and none thrown after a definitive outcome has.
    public static func isTransient(_ error: any Error) -> Bool {
        (error as? PhotoError)?.retryability == .transient
    }

    /// One round: the stored answer, the remembered failure, the resolution in flight, or a new one.
    private func answer(for rootID: SourceRootID) async throws -> URL {
        if let entry = entries[rootID] { return entry.url }
        if let failure = failures[rootID] {
            if now() < failure.recheckAt { throw failure.error }
            failures[rootID] = nil
        }
        if let running = resolving[rootID] { return try await running.value }
        let generation = self.generation
        // Unstructured on purpose: the resolution belongs to the root, not to whichever caller
        // asked first, and must not inherit that caller's cancellation.
        let task = Task { try await self.finishResolution(of: rootID, generation: generation) }
        resolving[rootID] = task
        return try await task.value
    }

    /// `<root>/<relativePath>`, refusing relative paths that could leave the root.
    public func fileURL(rootID: SourceRootID, relativePath: String) async throws -> URL {
        guard ImportPaths.isSafeRelativePath(relativePath) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "unsafe relative path in catalog")
        }
        return try await url(for: rootID).appending(path: relativePath, directoryHint: .notDirectory)
    }

    /// True while a root that could not be reached is remembered (it is checked again after
    /// `failureRecheckInterval`).
    public func isUnavailable(_ rootID: SourceRootID) -> Bool {
        guard let failure = failures[rootID] else { return false }
        return now() < failure.recheckAt
    }

    /// Ends every scope (catalog closed or replaced). A resolution still in flight stores
    /// nothing afterwards and ends the scope it began; its waiters ask once more against the
    /// session open now (see `url(for:)`).
    public func reset() {
        generation += 1
        for entry in entries.values { entry.scope?.end() }
        entries = [:]
        failures = [:]
        resolving = [:]
    }

    // MARK: Resolution

    private func finishResolution(of rootID: SourceRootID, generation: Int) async throws -> URL {
        let outcome = await attemptResolution(of: rootID, generation: generation)
        // Nothing below suspends: the state changes are atomic on the actor.
        guard generation == self.generation else {
            // An old session's resolution: `resolving` may already hold the new session's task for
            // this root, so nothing is stored or removed here.
            if case .resolved(_, let scope) = outcome { scope.end() }
            throw Self.sessionChanged
        }
        resolving[rootID] = nil
        // The folder was registered meanwhile (an import of it just started): keep that one.
        if let registered = entries[rootID] {
            if case .resolved(_, let scope) = outcome { scope.end() }
            return registered.url
        }
        switch outcome {
        case let .resolved(url, scope):
            entries[rootID] = Entry(url: url, scope: scope)
            failures[rootID] = nil
            return url
        case .definitive(let error):
            failures[rootID] = Failure(error: error, recheckAt: now() + failureRecheckInterval)
            // `safeDiagnostic` never holds a path or a file name (PhotoError's rule).
            Self.log.error("source root \(rootID.description, privacy: .public) is unavailable: \(error.code.rawValue, privacy: .public) \(error.safeDiagnostic, privacy: .public)")
            throw error
        case .transient(let error):
            Self.log.error("source root \(rootID.description, privacy: .public) not resolved (not remembered): \(error.safeDiagnostic, privacy: .public)")
            throw error
        }
    }

    private func attemptResolution(of rootID: SourceRootID, generation: Int) async -> Outcome {
        var last = PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "source root was not resolved")
        for attempt in 1...Self.transientAttempts {
            if attempt > 1 {
                try? await Task.sleep(for: transientRetryDelay)
                // The catalog closed meanwhile: the caller's answer is "ask again".
                guard generation == self.generation else { break }
            }
            guard let store = await sessions.currentStore else {
                last = PhotoError(
                    .resourceUnavailable, retryability: .transient,
                    safeDiagnostic: "no catalog is open to read the source root from"
                )
                continue
            }
            // A catalog without import persistence (schema 1) has no source roots at all.
            guard let imports = store.importStore else { return .definitive(Self.notInCatalog) }
            let record: SourceRootRecord?
            do {
                record = try await imports.sourceRoot(id: rootID)
            } catch {
                // The read failed (busy, interrupted, closing): nothing is known about the folder.
                let code = (error as? PhotoError)?.code.rawValue ?? "unknown"
                last = PhotoError(
                    .resourceUnavailable, retryability: .transient,
                    safeDiagnostic: "the source root could not be read from the catalog (\(code))"
                )
                continue
            }
            guard let record else { return .definitive(Self.notInCatalog) }
            let resolved: ResolvedSourceBookmark
            do {
                resolved = try sourceAccess.resolve(SourceBookmark(data: record.bookmark, readOnly: record.readOnly))
            } catch {
                let failure = error as? PhotoError ?? PhotoError(.sourceUnavailable, safeDiagnostic: "source root could not be resolved")
                // One classification for the resolver and its callers (review F4): a transient
                // bookmark error (the volume was busy, the call was interrupted) is not an answer
                // about the folder. It is tried again and never remembered; before this rule it was
                // remembered here as "offline" while the thumbnail loader treated it as "ask again".
                guard Self.isTransient(failure) else { return .definitive(failure) }
                last = failure
                continue
            }
            let scope = sourceAccess.beginScopedAccess(to: resolved.url)
            if let refreshed = resolved.refreshed, store.summary.mode.isWritable {
                try? await imports.updateSourceRootBookmark(id: rootID, bookmark: refreshed.data)
            }
            return .resolved(resolved.url, scope)
        }
        return .transient(last)
    }

    private static var notInCatalog: PhotoError {
        PhotoError(.sourceUnavailable, safeDiagnostic: "source root is not in the open catalog")
    }

    private static var sessionChanged: PhotoError {
        PhotoError(
            .resourceUnavailable, retryability: .transient,
            safeDiagnostic: "the catalog closed or changed while a source root was resolved"
        )
    }
}
