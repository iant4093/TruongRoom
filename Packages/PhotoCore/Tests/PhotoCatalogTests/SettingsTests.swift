import Foundation
import GRDB
import os
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoCatalog

/// C2 (brief section 6): effective settings on every connection; writes refused when the
/// durability settings are not in effect.
@Suite("Connection settings read back on every connection", .serialized)
struct SettingsTests {
    @Test("Writer and four simultaneously held readers: fk=1, synchronous=FULL, fullfsync=1, busy=2000, WAL")
    func auditAllConnections() async throws {
        let workspace = try TestWorkspace("settings")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let audit = try await store.durabilityAudit()
        #expect(audit.connections.count == 5)
        #expect(audit.connections.filter { $0.role == .writer }.count == 1)
        #expect(audit.connections.filter { $0.role == .reader }.count == 4)
        for connection in audit.connections {
            #expect(connection.foreignKeys == 1)
            #expect(connection.synchronous == 2, "GRDB's WAL setup lowers the writer to NORMAL; S02 re-asserts FULL")
            #expect(connection.fullfsync == 1)
            #expect(connection.checkpointFullfsync == 1)
            #expect(connection.busyTimeoutMilliseconds == 2000, "readers default to 10 s in GRDB; S02 sets 2 s")
            #expect(connection.journalMode == "wal")
        }
        #expect(audit.maximumReaderCount == 4)
        #expect(audit.allConnectionsMeetBaseline)
        #expect(!audit.sqliteVersion.isEmpty)
        #expect(!audit.compileOptions.isEmpty)
        try await store.close()
    }

    @Test("A fifth concurrent read waits for one of the four readers")
    func fifthReaderWaits() async throws {
        let workspace = try TestWorkspace("settings-readers")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let gate = DispatchSemaphore(value: 0)
        let started = OSAllocatedUnfairLock(initialState: 0)
        let holders = (0..<4).map { _ in
            Task {
                try await store.pool.read { _ in
                    started.withLock { $0 += 1 }
                    gate.wait()
                }
            }
        }
        let deadline = Date().addingTimeInterval(10)
        while started.withLock({ $0 }) < 4 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(started.withLock { $0 } == 4, "four readers held at once")
        let fifthStarted = Date()
        let fifth = Task { () -> Date in
            try await store.pool.read { _ in Date() }
        }
        try await Task.sleep(for: .milliseconds(500))
        for _ in 0..<4 { gate.signal() }
        let fifthRan = try await fifth.value
        for holder in holders { try await holder.value }
        #expect(fifthRan.timeIntervalSince(fifthStarted) >= 0.45, "the fifth read ran only after a reader was released")
        try await store.close()
    }

    @Test("A connection whose synchronous setting is weakened refuses to open; nothing is written")
    func weakenedSettingsRefuseWrites() async throws {
        let workspace = try TestWorkspace("settings-weak")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let created = try await createCatalog(in: paths, lease: lease)
        try await created.close()
        let before = try databaseHashes(paths)

        let weakening = GRDBCatalogStoreFactory(schema: .production, testHook: { db, _ in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        })
        let error = await caughtPhotoErrorAsync {
            _ = try await weakening.openCatalog(in: paths, request: .writable, lease: lease)
        }
        #expect(error?.code == .databaseFailure)
        #expect(error?.detail == .durabilitySettingsUnavailable)
        #expect(error?.retryability == .permanent)
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"])

        // Weakening only the busy timeout is caught too.
        let busy = GRDBCatalogStoreFactory(schema: .production, testHook: { db, _ in try db.execute(sql: "PRAGMA busy_timeout = 10000") })
        let busyError = await caughtPhotoErrorAsync { _ = try await busy.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(busyError?.detail == .durabilitySettingsUnavailable)
    }

    // MARK: M4 — writer-side refusals (reviewer)

    private func committedAndPools(_ paths: CatalogPackagePaths) throws -> String {
        try independentQuery(paths.databaseURL, "SELECT committed_sequence FROM catalog_info").rows.first?.first ?? "none"
    }

    @Test("Writer-only weakening passes the read-only inspection but the writer's preparation refuses; pool closed, nothing written")
    func writerPreparationRefuses() async throws {
        let workspace = try TestWorkspace("settings-writer")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        try await createCatalog(in: paths, lease: lease).close()
        // A read-write connection that opens and closes may touch SQLite's own header bytes,
        // so "nothing written" is checked on the content: the catalog row is identical.
        let contentQuery = "SELECT hex(catalog_id), schema_version, min_reader, min_writer, committed_sequence FROM catalog_info"
        let before = try independentQuery(paths.databaseURL, contentQuery).rows
        let factory = GRDBCatalogStoreFactory(schema: .production, testHook: { db, role in
            if role == .writer { try db.execute(sql: "PRAGMA fullfsync = OFF") }
        })
        let error = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .databaseFailure)
        #expect(error?.detail == .durabilitySettingsUnavailable)
        #expect(error?.safeDiagnostic.contains("writer") == true, "refused by the writer connection: \(String(describing: error))")
        #expect(factory.openPoolCount == 0, "no pool left open")
        #expect(try independentQuery(paths.databaseURL, contentQuery).rows == before)
        #expect(try committedAndPools(paths) == "0")
    }

    @Test("A setting lost after opening is caught by the post-open audit; the pool is closed and nothing written")
    func postOpenAuditRefuses() async throws {
        let workspace = try TestWorkspace("settings-audit")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        try await createCatalog(in: paths, lease: lease).close()
        let factory = GRDBCatalogStoreFactory(schema: .production, afterOpenTestHook: { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        })
        let error = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .databaseFailure)
        #expect(error?.detail == .durabilitySettingsUnavailable)
        #expect(factory.openPoolCount == 0, "no pool left open")
        #expect(try committedAndPools(paths) == "0")
        // The catalog still opens normally afterwards (the lock and file were left intact).
        let store = try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease)
        try await store.close()
    }

    @Test("Creating a catalog with weakened writer settings is refused and leaves no catalog_info")
    func createWithWeakenedSettings() async throws {
        let workspace = try TestWorkspace("settings-create")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let factory = GRDBCatalogStoreFactory(schema: .production, testHook: { db, role in
            if role == .writer { try db.execute(sql: "PRAGMA synchronous = OFF") }
        })
        let error = await caughtPhotoErrorAsync { _ = try await factory.createCatalog(in: paths, catalogID: CatalogID(), lease: lease) }
        #expect(error?.code == .databaseFailure)
        #expect(error?.detail == .durabilitySettingsUnavailable)
        #expect(factory.openPoolCount == 0, "no pool left open")
        let tables = try independentQuery(paths.databaseURL, "SELECT count(*) FROM sqlite_master WHERE name = 'catalog_info'")
        #expect(tables.error != nil || tables.rows == [["0"]], "no catalog_info: \(tables)")
    }
}
