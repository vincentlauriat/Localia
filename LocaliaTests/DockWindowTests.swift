import AppKit
import SwiftUI
import XCTest
import LocaliaCore
@testable import Localia

/// The main window: pages per mode, mode switch, activation policy (Dock icon) and the Models / Settings kinds.
@MainActor
final class DockWindowTests: XCTestCase {
    private var base: URL!
    private var suite: String!
    private var windows: WindowManager?

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("LocaliaDockTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        suite = "fr.vincentlauriat.localia.tests.\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        windows?.close(.main)
        windows = nil
        NSApp.setActivationPolicy(.accessory)
        try? FileManager.default.removeItem(at: base)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func makeModel(advanced: Bool = true, proxy: any ProxyServiceControlling = InertProxyService(),
                           usage: any UsageReading = FakeUsageReader()) -> AppModel {
        let defaults = UserDefaults(suiteName: suite)!
        let settings = SettingsStore(defaults: defaults)
        settings.advancedMode = advanced
        let engine = FakeEngine(installed: ["gemma3:12b"], loaded: [])
        let deps = AppDependencies(
            settings: settings, engines: [engine], registryDefaults: defaults, appDefaults: defaults,
            tool: FakeTool(), shim: FakeShim(), terminal: FakeTerminal(), availableTerminals: { [.terminal] },
            speedMeter: FakeSpeedMeter(),
            memoryGuard: MemoryGuard(availableGB: { 9.6 }, runningHeavyApps: { [] }),
            freeMemoryGB: { 9.6 }, rows: FakeRows(), sizes: FakeSizes(), hfCatalog: FakeHFCatalog(),
            profile: MachineProfile(chip: "Test", totalRAMGB: 24, gpuWorkingSetGB: 18, isAppleSilicon: true),
            appSupportBase: base, claudeConfigDir: base.appendingPathComponent("claude-config"),
            llmfit: LlmfitManager(bundled: URL(fileURLWithPath: "/nonexistent/llmfit"), appSupportBase: base),
            hasCloudLogin: { true }, notify: { _ in }, localTools: [], proxy: proxy, usage: usage)
        return AppModel(deps: deps, confirmMemory: { _ in true })
    }

    private func makeWindows(advanced: Bool = true) -> WindowManager {
        let w = WindowManager(model: makeModel(advanced: advanced))
        windows = w
        return w
    }

    // MARK: Erase

    private func usageReader() -> FakeUsageReader {
        let reader = FakeUsageReader()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        reader.daily = [DailyTotal(day: f.string(from: Date()), engine: .ollama, model: "m", tool: "claude", folder: "/f",
                                   requests: 3, inputTokens: 10, outputTokens: 5, durationMs: 100)]
        reader.records = (0..<2).map { i in
            RequestRecord(id: UUID(), start: Date().addingTimeInterval(Double(-i)), durationMs: 1000, session: "s\(i)",
                          tool: "claude", folder: nil, engine: .ollama, model: "m", api: .anthropic, status: "ok",
                          httpStatus: 200, usage: TokenUsage(input: 1, output: 1), error: nil)
        }
        return reader
    }

    /// The window is closed, so nothing reads: what it cached is gone before the erase returns.
    func test_eraseWhileTheWindowIsClosed_leavesNothingToShow() async throws {
        let reader = usageReader()
        let w = WindowManager(model: makeModel(proxy: FakeProxyService(state: .running(version: "dev")), usage: reader))
        windows = w
        w.show(page: .log)
        w.close(.main)
        await w.usage.refresh()
        XCTAssertEqual(w.usage.requests.count, 2)
        reader.records = []
        reader.daily = []
        let hold = reader.holdNextRead()   // the read that follows cannot be what clears the pages
        try await w.model.eraseProxyData(log: true, stats: true)
        XCTAssertTrue(w.usage.requests.isEmpty)
        XCTAssertTrue(w.usage.sessions.isEmpty)
        XCTAssertEqual(w.usage.overview?.totals.requests, 0)
        hold.signal()
    }

    func test_failedErase_keepsThePages() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        proxy.eraseError = ProxyServiceError.status(500)
        let w = WindowManager(model: makeModel(proxy: proxy, usage: usageReader()))
        windows = w
        await w.usage.refresh()
        let outcome = await ProxyEraseSheet.erase(w.model, log: true, stats: true)
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(w.usage.requests.count, 2)
        XCTAssertEqual(w.usage.overview?.totals.requests, 3)
    }

    private func table(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        return view as? NSTableView ?? view.subviews.lazy.compactMap { self.table(in: $0) }.first
    }

    private func waitUntil(_ what: String, _ cond: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(5)
        while !cond() {
            guard Date() < end else { return XCTFail("never happened: \(what)", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The log page drops its selection with the erase. The same rows come back here (never in the app), so a
    /// selection that was only hidden would show again.
    func test_logPage_dropsTheSelectionOnALogErase() async throws {
        let reader = usageReader()
        let usage = UsageModel(reader: reader)
        await usage.refresh()
        let page = LogPage(usage: usage, initialSelection: usage.requests[0].id,
                           initialContent: .some(RecordedContent(request: Data("q".utf8), response: Data("a".utf8),
                                                                 truncated: false)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: page)
        window.orderFrontOffscreen()
        defer { window.close() }
        await waitUntil("the row is selected") { self.table(in: window.contentView)?.selectedRow == 0 }

        usage.clear(ErasedProxyData(log: false, stats: true))
        await waitUntil("read again") { usage.overview?.totals.requests == 3 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(table(in: window.contentView)?.selectedRow, 0, "a statistics erase leaves the log page alone")

        usage.clear(ErasedProxyData(log: true, stats: false))
        await waitUntil("read again") { usage.requests.count == 2 }
        await waitUntil("the rows are back") { self.table(in: window.contentView)?.numberOfRows == 2 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(table(in: window.contentView)?.selectedRow, -1)
    }

    /// The window's one alert host (DockRoot) reads the model's alert whichever page is selected, so an engine
    /// result raised on Engines & proxy is shown there. Simple mode words it plainly.
    func test_alertRaisedOnAnyPage_isPresentedByTheWindowHost() {
        let model = makeModel(advanced: true)
        let nav = DockNavigation()
        nav.selectedPage = .engines
        _ = DockRoot(model: model, navigation: nav, usage: UsageModel(reader: FakeUsageReader()))
        XCTAssertNil(model.simpleAlertBinding.wrappedValue)
        model.alert = AppAlert(title: "Up to date", message: "Ollama is current.")
        XCTAssertEqual(model.simpleAlertBinding.wrappedValue?.title, "Up to date")
        XCTAssertNotNil(DockRoot.alert(model.alert!, model: model))
        XCTAssertNotEqual(model.alert?.simplified(heavyApps: []).title, "Up to date")
    }

    func test_visiblePages_simpleAndAdvanced() {
        XCTAssertEqual(DockPage.visible(advanced: false), [.overview, .models, .settings])
        XCTAssertEqual(DockPage.visible(advanced: true),
                       [.overview, .models, .engines, .sessions, .usage, .log, .settings])
    }

    func test_hiddenPage_fallsBackToOverview() {
        XCTAssertEqual(DockPage.usage.resolved(advanced: false), .overview)
        XCTAssertEqual(DockPage.usage.resolved(advanced: true), .usage)
        XCTAssertEqual(DockPage.models.resolved(advanced: false), .models)
    }

    func test_modeSwitch_onAdvancedPage_selectsOverview() async throws {
        let w = makeWindows(advanced: true)
        w.navigation.selectedPage = .log
        w.model.settings.advancedMode = false
        let deadline = Date().addingTimeInterval(2)
        while w.navigation.selectedPage != .overview, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(w.navigation.selectedPage, .overview)
    }

    func test_showMain_setsRegular_closeSetsAccessory() {
        let w = makeWindows()
        w.show(page: .overview)
        XCTAssertEqual(NSApp.activationPolicy(), .regular)
        XCTAssertNotNil(w.window(.main))
        w.window(.main)?.close()
        XCTAssertEqual(NSApp.activationPolicy(), .accessory)
    }

    func test_mainMinSize_holdsTheModelsPage() {
        XCTAssertGreaterThanOrEqual(WindowManager.mainMinSize.width, ModelsWindow.minSize.width + DockRoot.sidebarMaxWidth)
        XCTAssertGreaterThanOrEqual(WindowManager.mainMinSize.height, ModelsWindow.minSize.height)
        XCTAssertGreaterThanOrEqual(WindowManager.mainDefaultSize.width, WindowManager.mainMinSize.width)
        XCTAssertGreaterThanOrEqual(WindowManager.mainDefaultSize.height, WindowManager.mainMinSize.height)
    }

    func test_showSettingsKind_opensMainOnSettings() {
        let w = makeWindows()
        w.show(.settings)
        XCTAssertEqual(w.navigation.selectedPage, .settings)
        XCTAssertEqual(w.window(.main)?.isVisible, true)
        w.show(.models)
        XCTAssertEqual(w.navigation.selectedPage, .models)
    }

    // MARK: Quit confirmation

    private func session(_ engine: EngineID) -> RunningSession {
        RunningSession(id: UUID(), engine: engine, model: "m", folder: nil)
    }

    func test_quitWarning_nilWhenNoSessions() {
        XCTAssertNil(AppDelegate.quitWarning(running: []))
    }

    /// Locale-independent: the test host may run in French.
    func test_quitWarning_mentionsMLXOnlyWhenPresent() throws {
        let plain = try XCTUnwrap(AppDelegate.quitWarning(running: [session(.ollama), session(.ollama)]))
        XCTAssertFalse(plain.message.isEmpty)
        XCTAssertTrue(plain.info.contains("2"))
        XCTAssertFalse(plain.info.contains("MLX"))
        let withMLX = try XCTUnwrap(AppDelegate.quitWarning(running: [session(.ollama), session(.mlx)]))
        XCTAssertTrue(withMLX.info.contains("MLX"))
        XCTAssertTrue(withMLX.info.contains("2"))
    }

    func test_quitWarning_singularForOneSession() throws {
        for engine in [EngineID.ollama, .mlx] {
            let w = try XCTUnwrap(AppDelegate.quitWarning(running: [session(engine)]))
            XCTAssertTrue(w.info.contains("1"))
            XCTAssertFalse(w.info.contains("sessions are"))
            XCTAssertFalse(w.info.contains("sessions sont"))
        }
    }
}
