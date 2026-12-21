import Foundation
import LocaliaCore

/// What the main window's pages show of the usage the Localia proxy recorded. Reads the proxy's store off the
/// main actor, caches the last 90 days of daily rows, and derives the reports from that cache, so changing
/// the period never touches the disk.
@MainActor
final class UsageModel: ObservableObject {
    /// Days of history read: covers the 90-day period and the 12-week heatmap.
    static let historyDays = 90
    static let heatmapDays = 84
    /// The log page's rows. The sessions cover every kept request.
    static let requestLimit = 2000

    @Published var period: UsagePeriod = .week {
        didSet { if period != oldValue { rebuild() } }
    }
    @Published private(set) var report: UsageReport?
    /// Always the last 7 days, for the Overview tiles.
    @Published private(set) var overview: UsageReport?
    @Published private(set) var heatmap12Weeks: [HeatmapDay] = []
    @Published private(set) var requests: [RequestRecord] = []
    @Published private(set) var sessions: [SessionSummary] = []
    @Published var filter = RequestFilter()
    /// Set when a read fails (the previous data stays), cleared by the next successful refresh.
    @Published private(set) var lastError: String?
    /// Moves when the log is erased: an open request detail is dropped then.
    @Published private(set) var logErasures = 0

    private let reader: any UsageReading
    private let calendar: Calendar
    private var daily: [DailyTotal] = []
    private var asOf = Date()
    /// Refreshes are numbered as they start. One ending after a newer one was shown, or started before an
    /// erase (log or statistics), is outdated: its data or error is discarded.
    private var startedRefreshes = 0
    /// The newest refresh shown, or the last one started before an erase.
    private var settledRefresh = 0
    private var autoRefresh: Task<Void, Never>?

    init(reader: any UsageReading, calendar: Calendar = .current) {
        self.reader = reader
        self.calendar = calendar
    }

    /// Nothing recorded in 90 days and nothing wrong: the pages show their empty state.
    var isEmpty: Bool {
        report != nil && daily.reduce(0) { $0 + $1.requests } == 0 && requests.isEmpty && lastError == nil
    }

    var filteredRequests: [RequestRecord] { filter.apply(requests) }

    func refresh(now: Date = Date()) async {
        let reader = reader, limit = Self.requestLimit
        startedRefreshes += 1
        let number = startedRefreshes
        let since = calendar.date(byAdding: .day, value: -Self.historyDays, to: now) ?? now
        do {
            let (totals, folded, records) = try await Task.detached(priority: .utility) {
                (try reader.dailyTotals(since: since), try reader.sessions(),
                 try reader.requests(since: since, limit: limit))
            }.value
            guard settle(number) else { return }
            daily = totals
            asOf = now
            requests = records
            sessions = folded
            lastError = nil
            rebuild()
        } catch {
            guard settle(number) else { return }
            lastError = error.localizedDescription
        }
    }

    /// Whether the refresh may show its result; if so, the ones started before it no longer can.
    private func settle(_ number: Int) -> Bool {
        guard number > settledRefresh else { return false }
        settledRefresh = number
        return true
    }

    /// The recorded request and response of one request, read off the main actor. Nil when none was recorded
    /// (the user did not opt in), when the id is unknown, when the read fails, or when the log was erased meanwhile.
    func content(for id: UUID) async -> RecordedContent? {
        let reader = reader, started = logErasures
        let content = await Task.detached(priority: .userInitiated) { try? reader.content(for: id) }.value ?? nil
        return started == logErasures ? content : nil
    }

    /// The router confirmed an erase: what it removed leaves every page now, not at the next read. The reads in
    /// progress may hold erased rows, so they are discarded and a new one starts.
    func clear(_ erased: ErasedProxyData) {
        settledRefresh = startedRefreshes
        if erased.log {
            logErasures += 1
            requests = []
            sessions = []
            filter.tool = nil   // picked among the erased requests
        }
        if erased.stats {
            daily = []
            if report != nil { rebuild() }   // before the first read the pages claim nothing
        }
        Task { await refresh() }
    }

    private func rebuild() {
        report = UsageReport.make(daily: daily, period: period, now: asOf, calendar: calendar)
        overview = UsageReport.make(daily: daily, period: .week, now: asOf, calendar: calendar)
        heatmap12Weeks = Array(UsageReport.make(daily: daily, period: .quarter, now: asOf, calendar: calendar)
            .heatmap.suffix(Self.heatmapDays))
    }

    func startAutoRefresh(every interval: Duration = .seconds(5)) {
        guard autoRefresh == nil else { return }
        autoRefresh = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stopAutoRefresh() {
        autoRefresh?.cancel()
        autoRefresh = nil
    }
}
