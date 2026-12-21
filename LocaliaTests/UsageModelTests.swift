import XCTest
import LocaliaCore
@testable import Localia

final class FakeUsageReader: UsageReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _daily: [DailyTotal] = []
    private var _error: Error?
    private var _records: [RequestRecord] = []
    private var _reads = 0
    private var _contents: [UUID: RecordedContent] = [:]
    private var _requestsError: Error?
    private var _hold: DispatchSemaphore?
    private var _held = false

    var daily: [DailyTotal] { get { lock.withLock { _daily } } set { lock.withLock { _daily = newValue } } }
    var records: [RequestRecord] { get { lock.withLock { _records } } set { lock.withLock { _records = newValue } } }
    var error: Error? { get { lock.withLock { _error } } set { lock.withLock { _error = newValue } } }
    var contents: [UUID: RecordedContent] { get { lock.withLock { _contents } } set { lock.withLock { _contents = newValue } } }
    /// Fails the read of the requests only, after the one of the statistics.
    var requestsError: Error? { get { lock.withLock { _requestsError } } set { lock.withLock { _requestsError = newValue } } }
    var reads: Int { lock.withLock { _reads } }

    /// The next read of the requests or of a content keeps what it read until the returned semaphore is
    /// signalled (a slow read); the ones after it answer at once.
    func holdNextRead() -> DispatchSemaphore {
        let s = DispatchSemaphore(value: 0)
        lock.withLock { _hold = s; _held = false }
        return s
    }
    /// The read to hold has its data and waits.
    var isHeld: Bool { lock.withLock { _held } }
    private func waitIfHeld() {
        lock.withLock { () -> DispatchSemaphore? in
            defer { _hold = nil }
            if _hold != nil { _held = true }
            return _hold
        }?.wait()
    }

    func dailyTotals(since: Date) throws -> [DailyTotal] {
        try lock.withLock { _reads += 1; if let _error { throw _error }; return _daily }
    }
    func requests(since: Date, limit: Int) throws -> [RequestRecord] {
        let read = lock.withLock { _reads += 1; return Result { if let e = _error ?? _requestsError { throw e }; return Array(_records.prefix(limit)) } }
        waitIfHeld()
        return try read.get()
    }
    /// Not counted in `reads`: a refresh reads the requests too.
    func sessions() throws -> [SessionSummary] {
        try lock.withLock { if let _error { throw _error }; return SessionSummary.group(_records) }
    }
    func content(for id: UUID) throws -> RecordedContent? {
        let read = lock.withLock { Result { if let _error { throw _error }; return _contents[id] } }
        waitIfHeld()
        return try read.get()
    }
}

@MainActor
final class UsageModelTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private let now = Date(timeIntervalSince1970: 1_794_000_000)   // 2026-11-07 (UTC)

    private func day(_ offset: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = calendar; f.timeZone = calendar.timeZone
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: calendar.date(byAdding: .day, value: offset, to: now)!)
    }

    private func row(_ offset: Int, requests: Int) -> DailyTotal {
        DailyTotal(day: day(offset), engine: .ollama, model: "m", tool: "claude", folder: "/f",
                   requests: requests, inputTokens: 10, outputTokens: 5, durationMs: 100)
    }

    func test_emptyReader_showsEmptyState() async {
        let model = UsageModel(reader: FakeUsageReader(), calendar: calendar)
        XCTAssertFalse(model.isEmpty, "nothing is claimed before the first read")
        await model.refresh(now: now)
        XCTAssertTrue(model.isEmpty)
        XCTAssertNil(model.lastError)
    }

    func test_refresh_buildsReportForPeriod() async {
        let reader = FakeUsageReader()
        reader.daily = [row(0, requests: 3), row(-10, requests: 4)]
        let model = UsageModel(reader: reader, calendar: calendar)
        await model.refresh(now: now)
        XCTAssertFalse(model.isEmpty)
        XCTAssertEqual(model.report?.totals.requests, 3)       // .week
        XCTAssertEqual(model.overview?.totals.requests, 3)
        XCTAssertEqual(model.heatmap12Weeks.count, 84)
        XCTAssertEqual(model.heatmap12Weeks.reduce(0) { $0 + $1.requests }, 7)
    }

    func test_failedRefresh_keepsLastData() async {
        let reader = FakeUsageReader()
        reader.daily = [row(0, requests: 3)]
        let model = UsageModel(reader: reader, calendar: calendar)
        await model.refresh(now: now)
        let before = model.report
        reader.error = NSError(domain: "t", code: 1)
        await model.refresh(now: now)
        XCTAssertEqual(model.report, before)
        XCTAssertNotNil(model.lastError)
        XCTAssertFalse(model.isEmpty)
        reader.error = nil
        await model.refresh(now: now)
        XCTAssertNil(model.lastError)
    }

    func test_periodChange_rebuildsWithoutRereading() async {
        let reader = FakeUsageReader()
        reader.daily = [row(0, requests: 3), row(-10, requests: 4)]
        let model = UsageModel(reader: reader, calendar: calendar)
        await model.refresh(now: now)
        let reads = reader.reads
        model.period = .month
        XCTAssertEqual(model.report?.totals.requests, 7)
        XCTAssertEqual(model.overview?.totals.requests, 3)
        XCTAssertEqual(reader.reads, reads)
    }

    private func record(_ tool: String?, engine: EngineID = .ollama, httpStatus: Int = 200) -> RequestRecord {
        RequestRecord(id: UUID(), start: now, durationMs: 1000, session: "s", tool: tool, folder: nil, engine: engine,
                      model: "m", api: .anthropic, status: httpStatus < 400 ? "ok" : "upstream_error",
                      httpStatus: httpStatus, usage: TokenUsage(input: 1, output: 1), error: nil)
    }

    func test_content_forUnknownId_isNil() async {
        let reader = FakeUsageReader()
        let known = record("claude")
        reader.contents = [known.id: RecordedContent(request: Data("{}".utf8), response: Data("ok".utf8), truncated: true)]
        let model = UsageModel(reader: reader, calendar: calendar)
        let missing = await model.content(for: UUID())
        XCTAssertNil(missing)
        let found = await model.content(for: known.id)
        XCTAssertEqual(found?.truncated, true)
        reader.error = NSError(domain: "t", code: 1)
        let failed = await model.content(for: known.id)
        XCTAssertNil(failed, "a failed read shows as not recorded")
    }

    /// The log page keeps its limit; the sessions do not depend on it.
    func test_sessions_coverMoreThanTheLogPageHolds() async {
        let reader = FakeUsageReader()
        func at(_ i: Int, _ session: String) -> RequestRecord {
            var r = record("claude")
            r.session = session
            r.start = now.addingTimeInterval(-Double(i) * 60)
            return r
        }
        // Newest first, as the store answers.
        reader.records = (0..<2490).map { at($0, $0 % 2 == 0 ? "across" : "s\($0)") } + (2490..<2500).map { at($0, "old") }
        let model = UsageModel(reader: reader, calendar: calendar)
        await model.refresh(now: now)
        XCTAssertEqual(model.requests.count, UsageModel.requestLimit)
        XCTAssertEqual(model.sessions.count, 1247)
        XCTAssertEqual(model.sessions.first { $0.id == "old" }?.requests, 10)
        XCTAssertEqual(model.sessions.first { $0.id == "across" }?.inputTokens, 1245)
    }

    // MARK: Erase

    private func waitUntil(_ what: String, _ cond: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(5)
        while !cond() {
            guard Date() < end else { return XCTFail("never happened: \(what)", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func filled() async -> (FakeUsageReader, UsageModel) {
        let reader = FakeUsageReader()
        // Today's rows: the read after the erase uses the real date.
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        reader.daily = [DailyTotal(day: f.string(from: Date()), engine: .ollama, model: "m", tool: "claude", folder: "/f",
                                   requests: 3, inputTokens: 10, outputTokens: 5, durationMs: 100)]
        reader.records = [record("claude"), record("codex")]
        let model = UsageModel(reader: reader)
        await model.refresh()
        XCTAssertEqual(model.requests.count, 2)
        XCTAssertFalse(model.sessions.isEmpty)
        XCTAssertEqual(model.overview?.totals.requests, 3)
        return (reader, model)
    }

    func test_logErase_clearsTheLogAtOnce_andKeepsTheStatistics() async {
        let (reader, model) = await filled()
        model.filter.tool = "claude"
        reader.records = []
        model.clear(ErasedProxyData(log: true, stats: false))
        // No await since: cleared in the same turn, before any read.
        XCTAssertTrue(model.requests.isEmpty)
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertNil(model.filter.tool, "its name came from the erased requests")
        XCTAssertEqual(model.logErasures, 1)
        XCTAssertEqual(model.overview?.totals.requests, 3)
        XCTAssertEqual(model.report?.totals.requests, 3)
    }

    func test_statisticsErase_clearsThemAtOnce_andKeepsTheLog() async {
        let (reader, model) = await filled()
        reader.daily = []
        model.clear(ErasedProxyData(log: false, stats: true))
        XCTAssertEqual(model.overview?.totals.requests, 0)
        XCTAssertEqual(model.report?.totals.requests, 0)
        XCTAssertEqual(model.heatmap12Weeks.reduce(0) { $0 + $1.requests }, 0)
        XCTAssertEqual(model.requests.count, 2)
        XCTAssertFalse(model.sessions.isEmpty)
        XCTAssertEqual(model.logErasures, 0, "an open request detail stays")
    }

    func test_eraseBeforeTheFirstRead_claimsNothing() {
        let model = UsageModel(reader: FakeUsageReader())
        model.clear(ErasedProxyData(log: true, stats: true))
        XCTAssertNil(model.report)
        XCTAssertFalse(model.isEmpty)
    }

    /// A read that has the old rows and ends after the erase: discarded, then a new read shows what there is now.
    func test_listReadOverlappingAnErase_isDiscarded_thenReadAgain() async {
        let (reader, model) = await filled()
        let hold = reader.holdNextRead()
        let late = Task { await model.refresh() }
        await waitUntil("the read has its rows") { reader.isHeld }
        let fresh = record("pi")
        reader.records = [fresh]
        reader.daily = []
        let reads = reader.reads
        model.clear(ErasedProxyData(log: true, stats: true))
        await waitUntil("the new read shows") { model.requests.map(\.id) == [fresh.id] }
        XCTAssertEqual(reader.reads, reads + 2, "one new read")
        hold.signal()
        await late.value
        XCTAssertEqual(model.requests.map(\.id), [fresh.id], "the late rows never appear")
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertEqual(model.overview?.totals.requests, 0)
    }

    func test_failedReadOverlappingAnErase_isDiscardedToo() async {
        let (reader, model) = await filled()
        let hold = reader.holdNextRead()
        reader.requestsError = NSError(domain: "t", code: 1)
        let late = Task { await model.refresh() }
        await waitUntil("the read failed, not reported yet") { reader.isHeld }
        reader.requestsError = nil
        reader.records = []
        model.clear(ErasedProxyData(log: true, stats: false))
        hold.signal()
        await late.value
        XCTAssertTrue(model.requests.isEmpty)
        XCTAssertNil(model.lastError)
    }

    // MARK: Overlapping reads

    /// Starts a refresh whose read has its rows (or its error) and waits for the returned semaphore.
    private func heldRefresh(_ reader: FakeUsageReader, _ model: UsageModel) async -> (Task<Void, Never>, DispatchSemaphore) {
        let hold = reader.holdNextRead()
        let task = Task { await model.refresh() }
        await waitUntil("the read is held") { reader.isHeld }
        return (task, hold)
    }

    func test_olderReadEndingLast_keepsTheNewerData() async {
        let (reader, model) = await filled()
        let (late, hold) = await heldRefresh(reader, model)
        let fresh = record("pi")
        reader.records = [fresh]
        reader.daily = []
        await model.refresh()
        hold.signal()
        await late.value
        XCTAssertEqual(model.requests.map(\.id), [fresh.id])
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertEqual(model.overview?.totals.requests, 0)
    }

    func test_olderFailureEndingLast_showsNoError() async {
        let (reader, model) = await filled()
        reader.requestsError = NSError(domain: "t", code: 1)
        let (late, hold) = await heldRefresh(reader, model)
        reader.requestsError = nil
        await model.refresh()
        hold.signal()
        await late.value
        XCTAssertNil(model.lastError)
    }

    func test_olderSuccessEndingLast_keepsTheNewerError() async {
        let (reader, model) = await filled()
        let shown = model.requests
        reader.records = [record("pi")]
        let (late, hold) = await heldRefresh(reader, model)
        reader.requestsError = NSError(domain: "t", code: 1)
        await model.refresh()
        hold.signal()
        await late.value
        XCTAssertNotNil(model.lastError)
        XCTAssertEqual(model.requests, shown, "the late rows are discarded with it")
    }

    /// Reads that end in order all show: a slow read never keeps the pages from moving.
    func test_overlappingReadsEndingInOrder_bothShow() async {
        let (reader, model) = await filled()
        let first = record("pi"), second = record("codex")
        reader.records = [first]
        let (older, holdOlder) = await heldRefresh(reader, model)
        reader.records = [second]
        let (newer, holdNewer) = await heldRefresh(reader, model)
        holdOlder.signal()
        await older.value
        XCTAssertEqual(model.requests.map(\.id), [first.id], "shown while the newer one still reads")
        holdNewer.signal()
        await newer.value
        XCTAssertEqual(model.requests.map(\.id), [second.id])
    }

    /// The window closes during a read (which goes on), then the log is erased. The read the erase starts is
    /// held too, so only the erase itself can discard the late one.
    func test_cancelledReadOverlappingAnErase_isDiscarded() async {
        let (reader, model) = await filled()
        let (late, hold) = await heldRefresh(reader, model)
        late.cancel()
        let fresh = record("pi")
        reader.records = [fresh]
        let holdNew = reader.holdNextRead()
        model.clear(ErasedProxyData(log: true, stats: false))
        await waitUntil("the read after the erase is held") { reader.isHeld }
        hold.signal()
        await late.value
        XCTAssertTrue(model.requests.isEmpty, "the erased rows never come back")
        XCTAssertTrue(model.sessions.isEmpty)
        holdNew.signal()
        await waitUntil("the read after the erase shows") { model.requests.map(\.id) == [fresh.id] }
    }

    func test_contentReadOverlappingALogErase_isDiscarded() async {
        let (reader, model) = await filled()
        let id = model.requests[0].id
        reader.contents = [id: RecordedContent(request: Data("secret".utf8), response: Data(), truncated: false)]
        for log in [false, true] {
            let hold = reader.holdNextRead()
            let late = Task { await model.content(for: id) }
            await waitUntil("the content is read") { reader.isHeld }
            model.clear(ErasedProxyData(log: log, stats: !log))
            hold.signal()
            let content = await late.value
            XCTAssertEqual(content == nil, log, "a statistics erase leaves the content alone")
        }
    }

    func test_filteredRequests_followFilter() async {
        let reader = FakeUsageReader()
        reader.records = [record("claude"), record("codex"), record("claude", engine: .mlx, httpStatus: 500)]
        let model = UsageModel(reader: reader, calendar: calendar)
        await model.refresh(now: now)
        XCTAssertEqual(model.filteredRequests.count, 3)
        model.filter.tool = "claude"
        XCTAssertEqual(model.filteredRequests.count, 2)
        model.filter.errorsOnly = true
        XCTAssertEqual(model.filteredRequests.map(\.engine), [.mlx])
        model.filter = RequestFilter(engine: .ollama)
        XCTAssertEqual(model.filteredRequests.count, 2)
    }
}
