import Foundation
import SQLite3
import XCTest
@testable import LocaliaCore

/// `UsageStore.sessions()` against the reference: `SessionSummary.group` over every kept row.
final class UsageSessionsTests: XCTestCase {
    private var dir: URL!
    private var dbURL: URL { dir.appendingPathComponent("usage.sqlite") }
    private let epoch = Date(timeIntervalSince1970: 0)
    /// Fractional on purpose, as the router records it.
    private let base = 1_794_000_000.123_456

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("UsageSessionsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func rec(_ session: String, at t: Double, ms: Int = 1000, model: String? = "m", tool: String? = "claude",
                     folder: String? = "/p", engine: EngineID = .ollama, input: Int? = nil, output: Int? = nil) -> RequestRecord {
        RequestRecord(id: UUID(), start: Date(timeIntervalSince1970: base + t), durationMs: ms, session: session,
                      tool: tool, folder: folder, engine: engine, model: model, api: .anthropic,
                      status: "ok", httpStatus: 200, usage: TokenUsage(input: input, output: output), error: nil)
    }

    private func writer(_ records: [RequestRecord]) throws -> UsageStore {
        let store = try UsageStore(url: dbURL, readOnly: false)
        for r in records { try store.insert(r, content: nil) }
        return store
    }

    /// Runs SQL on a connection of its own, for what `insert` cannot write.
    private func sql(_ text: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(dbURL.path, &db) == SQLITE_OK, sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else {
            throw UsageStoreError(message: "test sql: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func reference(_ store: UsageStore) throws -> [SessionSummary] {
        SessionSummary.group(try store.requests(since: epoch, limit: 1_000_000))
    }

    // MARK: Same result as `group`

    func test_beyondTheLogLimit_sessionAcrossItAndOlderOne_areWhole() throws {
        var records = (0..<100).map { rec("old", at: Double($0), input: 1, output: 2) }
        records += (100..<2500).map { rec($0 % 2 == 0 ? "across" : "recent", at: Double($0), input: 3, output: $0 % 4 == 0 ? 5 : nil) }
        let store = try writer(records)
        let sessions = try store.sessions()
        XCTAssertEqual(sessions, try reference(store))
        let old = try XCTUnwrap(sessions.first { $0.id == "old" })
        XCTAssertEqual(old.requests, 100)
        XCTAssertEqual(old.outputTokens, 200)
        let across = try XCTUnwrap(sessions.first { $0.id == "across" })
        XCTAssertEqual(across.requests, 1200)
        XCTAssertEqual(across.inputTokens, 3600)
        XCTAssertEqual(across.start.timeIntervalSince1970, base + 100, accuracy: 0.001)
        // What the page showed before: neither session was right in the 2,000 newest rows.
        let limited = SessionSummary.group(try store.requests(since: epoch, limit: 2000))
        XCTAssertNil(limited.first { $0.id == "old" })
        XCTAssertLessThan(try XCTUnwrap(limited.first { $0.id == "across" }).requests, 1200)
    }

    func test_tokenCounts_unknownStayUnknown() throws {
        let store = try writer([
            rec("none", at: 0), rec("none", at: 1),
            rec("some", at: 2), rec("some", at: 3, input: 7), rec("some", at: 4, model: "n", input: 1),
            rec("zero", at: 5, input: 0, output: 0),
        ])
        let sessions = try store.sessions()
        XCTAssertEqual(sessions, try reference(store))
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        XCTAssertNil(byID["none"]?.inputTokens)
        XCTAssertNil(byID["none"]?.outputTokens)
        XCTAssertEqual(byID["some"]?.inputTokens, 8)
        XCTAssertNil(byID["some"]?.outputTokens)
        XCTAssertEqual(byID["zero"]?.outputTokens, 0)
    }

    func test_changingAndMissingValues_sameAsGroup() throws {
        let store = try writer([
            rec("a", at: 0, model: nil, tool: nil, folder: nil, engine: .mlx),
            rec("a", at: 10, model: "m2", tool: nil, folder: "/x"),
            rec("a", at: 20, model: "m1", tool: "codex", folder: "/y"),
            rec("a", at: 30, model: "m2", tool: "claude", folder: nil),
            rec("a", at: 40, model: "", tool: "", folder: ""),
            // Runs past the end of the later request: the end is not the last start.
            rec("b", at: 5, ms: 90_000), rec("b", at: 50, ms: 10, model: "z"),
        ])
        let sessions = try store.sessions()
        XCTAssertEqual(sessions, try reference(store))
        let a = try XCTUnwrap(sessions.first { $0.id == "a" })
        XCTAssertEqual(a.engine, .mlx)
        XCTAssertEqual(a.models, ["m2", "m1", ""])
        XCTAssertEqual(a.tool, "codex")
        XCTAssertEqual(a.folder, "/x")
        XCTAssertEqual(sessions.map(\.id), ["b", "a"], "the one that ended last is first")
    }

    /// Many shapes at once; the generator is seeded, so a failure repeats.
    func test_mixedLog_sameAsGroup() throws {
        var seed: UInt64 = 42
        func next(_ n: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(n))
        }
        let engines: [EngineID] = [.ollama, .mlx, .llamaCpp]
        let store = try writer((0..<600).map { i in
            rec("s\(next(25))", at: Double(i) * 1.37, ms: next(5000), model: [nil, "a", "b", "c"][next(4)],
                tool: [nil, "claude", "codex"][next(3)], folder: [nil, "/1", "/2"][next(3)], engine: engines[next(3)],
                input: next(2) == 0 ? nil : next(1000), output: next(2) == 0 ? nil : next(1000))
        })
        XCTAssertEqual(try store.sessions(), try reference(store))
    }

    func test_unknownEngine_rowsSkipped() throws {
        let first = rec("mixed", at: 0, model: "x", tool: "future", input: 100), only = rec("future", at: 5)
        let store = try writer([first, rec("mixed", at: 10, input: 1), only])
        try sql("UPDATE requests SET engine = 'warp' WHERE id IN ('\(first.id.uuidString)', '\(only.id.uuidString)')")
        let sessions = try store.sessions()
        XCTAssertEqual(sessions, try reference(store))
        XCTAssertEqual(sessions.map(\.id), ["mixed"])
        XCTAssertEqual(sessions.first?.requests, 1)
        XCTAssertEqual(sessions.first?.inputTokens, 1)
        XCTAssertEqual(sessions.first?.tool, "claude")
    }

    // MARK: Reader

    func test_noFile_thenNoSchema_thenData() throws {
        let reader = UsageStoreReader(url: dbURL)
        XCTAssertEqual(try reader.sessions(), [])
        XCTAssertTrue(FileManager.default.createFile(atPath: dbURL.path, contents: nil))
        XCTAssertEqual(try reader.sessions(), [])
        let store = try writer([rec("a", at: 0)])
        XCTAssertEqual(try reader.sessions(), try reference(store))
        XCTAssertEqual(try reader.sessions().count, 1)
    }

    // MARK: Cache

    func test_idleDatabase_aggregatesOnce() throws {
        let writer = try writer([rec("a", at: 0)])
        let store = try UsageStore(url: dbURL, readOnly: true)
        let first = try store.sessions()
        XCTAssertEqual(first.count, 1)
        // The other reads of a refresh do not count as a change.
        _ = try store.requests(since: epoch, limit: 10)
        _ = try store.dailyTotals(since: epoch)
        XCTAssertEqual(try store.sessions(), first)
        XCTAssertEqual(store.sessionAggregations, 1)
        withExtendedLifetime(writer) {}
    }

    /// An empty result is a result: it is kept too.
    func test_idleEmptyLog_aggregatesOnce() throws {
        let writer = try writer([])
        let store = try UsageStore(url: dbURL, readOnly: true)
        XCTAssertEqual(try store.sessions(), [])
        XCTAssertEqual(try store.sessions(), [])
        XCTAssertEqual(store.sessionAggregations, 1)
        withExtendedLifetime(writer) {}
    }

    func test_writesBetweenReads_showAtTheNextRead() throws {
        let writer = try writer([rec("a", at: 0)])
        let reader = UsageStoreReader(url: dbURL)
        XCTAssertEqual(try reader.sessions().map(\.requests), [1])
        try writer.insert(rec("a", at: 10), content: nil)
        XCTAssertEqual(try reader.sessions().map(\.requests), [2])
        try writer.insert(rec("b", at: 20), content: nil)
        XCTAssertEqual(try reader.sessions().map(\.id), ["b", "a"])
        try writer.purge(now: Date(timeIntervalSince1970: base + 15 + 86400), retentionDays: 1)
        XCTAssertEqual(try reader.sessions().map(\.id), ["b"])
        try writer.erase(log: true, stats: false)
        XCTAssertEqual(try reader.sessions(), [])
    }

    /// `data_version` does not move for a connection's own writes, so the writing store never caches.
    func test_writingStore_seesItsOwnWrites() throws {
        let store = try writer([rec("a", at: 0)])
        XCTAssertEqual(try store.sessions().map(\.requests), [1])
        try store.insert(rec("a", at: 10), content: nil)
        XCTAssertEqual(try store.sessions().map(\.requests), [2])
    }
}
