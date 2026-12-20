import XCTest
import LocaliaCore
@testable import Localia

@MainActor
final class AppModelTests: XCTestCase {
    private var base: URL!
    private var suite: String!

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("LocaliaAppTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        suite = "fr.vincentlauriat.localia.tests.\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private var notified: [AppAlert] = []

    private func makeModel(engine: FakeEngine, others: [FakeEngine] = [], tool: FakeTool = FakeTool(),
                           terminal: FakeTerminal = FakeTerminal(),
                           meter: FakeSpeedMeter = FakeSpeedMeter(), shim: FakeShim = FakeShim(),
                           rows: [LlmfitRow] = [], sizes: FakeSizes = FakeSizes(), hf: FakeHFCatalog = FakeHFCatalog(),
                           availableGB: Double = 100, heavyApps: [String] = [], claudeConfigDir: URL? = nil,
                           cloudLogin: Bool = true, localTools: [any LocalCodingTool] = [],
                           mlxRepos: FakeMLXRepos = FakeMLXRepos(),
                           proxy: any ProxyServiceControlling = InertProxyService(),
                           routePollInterval: Duration = .seconds(10),
                           engineRestartInterval: Duration = .seconds(60),
                           proxyRecheckInterval: Duration = .seconds(30),
                           configure: (SettingsStore) -> Void = { _ in }) -> AppModel {
        let defaults = UserDefaults(suiteName: suite)!
        let settings = SettingsStore(defaults: defaults)
        configure(settings)
        let deps = AppDependencies(
            settings: settings,
            engines: [engine] + others,
            registryDefaults: defaults,
            appDefaults: defaults,
            tool: tool,
            shim: shim,
            terminal: terminal,
            availableTerminals: { [.terminal] },
            speedMeter: meter,
            memoryGuard: MemoryGuard(availableGB: { availableGB }, runningHeavyApps: { heavyApps }),
            freeMemoryGB: { 10 },
            rows: FakeRows(rows: rows),
            sizes: sizes,
            hfCatalog: hf,
            profile: MachineProfile(chip: "Test", totalRAMGB: 24, gpuWorkingSetGB: 18, isAppleSilicon: true),
            appSupportBase: base,
            claudeConfigDir: claudeConfigDir ?? base.appendingPathComponent("claude-config"),
            llmfit: LlmfitManager(bundled: URL(fileURLWithPath: "/nonexistent/llmfit"), appSupportBase: base),
            hasCloudLogin: { cloudLogin },
            notify: { [weak self] in self?.notified.append($0) },
            localTools: localTools,
            mlxRepos: mlxRepos,
            proxy: proxy,
            routePollInterval: routePollInterval,
            engineRestartInterval: engineRestartInterval,
            proxyRecheckInterval: proxyRecheckInterval)
        return AppModel(deps: deps, confirmMemory: { _ in true })
    }

    // MARK: Router route (menu bar)

    private func waitUntil(_ cond: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(2)
        while !cond() {
            guard Date() < end else { return XCTFail("timed out", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    private func route(_ state: String, failure: EngineID? = nil) -> ProxyServiceManager.RouteStatus {
        .init(state: state, engine: .ollama, model: "m", reason: state == "fallback" ? "engine-down" : "primary",
              speed: "ok", engineFailure: failure)
    }

    func test_menuBarState_offWhenLocalModeOff() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        proxy.route = route("down")
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), proxy: proxy, routePollInterval: .milliseconds(5))
        XCTAssertEqual(model.menuBarState, .off, "a router in trouble does not matter while local mode is off")
        await model.setLocalMode(true)
        await waitUntil { model.menuBarState == .down }
        await model.setLocalMode(false)
        XCTAssertEqual(model.menuBarState, .off)
    }

    /// Fallback and a dead stream still answer: degraded (orange). No engine left: down (red).
    func test_menuBarState_troubleOnFallbackAndDown() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), proxy: proxy, routePollInterval: .milliseconds(5))
        await model.setLocalMode(true)
        XCTAssertEqual(model.menuBarState, .local, "no route yet (a 1.3 service, no answer): plain local")
        for (status, expected) in [(route("local"), MenuBarState.local), (route("idle"), .local),
                                   (route("fallback"), .degraded), (route("down"), .down),
                                   (route("local", failure: .mlx), .degraded),
                                   (route("fallback", failure: .mlx), .degraded),
                                   (route("down", failure: .mlx), .down), (route("local"), .local)] {
            proxy.route = status
            await waitUntil { model.route == status }
            XCTAssertEqual(model.menuBarState, expected, "\(status)")
        }
    }

    /// A router that does not answer is trouble once a poll has failed, never before the first poll (no false
    /// alarm at launch), and the icon goes back to local when it answers again.
    func test_menuBarState_troubleWhenRouterDoesNotAnswer() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        proxy.routeAnswers = false
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), proxy: proxy, routePollInterval: .milliseconds(5)) {
            $0.localModeOn = true
        }
        XCTAssertTrue(model.isLocalModeOn)
        XCTAssertEqual(proxy.routeRefreshes, 0)
        XCTAssertEqual(model.menuBarState, .local, "not polled yet: no alarm")
        await waitUntil { model.menuBarState == .down }
        XCTAssertNil(model.route)
        proxy.routeAnswers = true
        await waitUntil { model.menuBarState == .local }
        await model.setLocalMode(false)
        XCTAssertEqual(model.menuBarState, .off)
    }

    /// The service manager already knows the router is not running: trouble without waiting for a poll.
    func test_menuBarState_troubleWhenServiceUnavailable() async {
        let proxy = FakeProxyService(state: .unavailable(reason: "x"))
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), proxy: proxy)
        await model.ensureProxy()
        XCTAssertEqual(model.menuBarState, .off)
        await model.setLocalMode(true)
        XCTAssertEqual(model.menuBarState, .down)
    }

    /// The first check found the router down, then launchd brought it back: the route poll checks again, so
    /// the icon, the fallback and the shim state go back to routed without a launch or an app restart.
    func test_routePoll_recoversARouterThatComesBack() async {
        let shim = FakeShim()
        let proxy = FakeProxyService(state: .unavailable(reason: "slow start"))
        proxy.routeAnswers = false
        let engine = FakeEngine(installed: ["m1"])
        let model = makeModel(engine: engine, shim: shim, proxy: proxy, routePollInterval: .milliseconds(5)) {
            $0.localModeOn = true; $0.localModeScope = .everyClaude; $0.lastModel = "m1"
        }
        await model.startRouting()
        XCTAssertEqual(model.menuBarState, .down)
        XCTAssertEqual(shim.bases.last, engine.baseURL, "Direct while the router is down")
        proxy.stateAfterCheck = .running(version: "dev")
        proxy.routeAnswers = true
        await waitUntil { model.menuBarState == .local }
        XCTAssertEqual(model.proxyState, .running(version: "dev"))
        XCTAssertFalse(model.proxyFallbackActive)
        await waitUntil { shim.bases.last.map { ProxyURL.isRouted($0) } == true }
        await waitUntil { !proxy.pushed.isEmpty }
    }

    /// The router died for good while it counted as running: the poll checks again and the shim goes Direct.
    func test_routePoll_goesDirectWhenARunningRouterDies() async {
        let shim = FakeShim()
        let proxy = FakeProxyService(state: .unknown)
        proxy.stateAfterCheck = .running(version: "dev")
        let engine = FakeEngine(installed: ["m1"])
        let model = makeModel(engine: engine, shim: shim, proxy: proxy, routePollInterval: .milliseconds(5)) {
            $0.localModeOn = true; $0.localModeScope = .everyClaude; $0.lastModel = "m1"
        }
        await model.startRouting()
        XCTAssertEqual(shim.bases.last.map { ProxyURL.isRouted($0) }, true)
        proxy.stateAfterCheck = .unavailable(reason: "gone")
        proxy.routeAnswers = false
        await waitUntil { model.proxyState == .unavailable(reason: "gone") }
        await waitUntil { shim.bases.last == engine.baseURL }
        XCTAssertTrue(model.proxyFallbackActive)
        XCTAssertEqual(model.menuBarState, .down)
    }

    /// A check that does not change the outcome is not repeated on every poll.
    func test_routePoll_recheckIsThrottled() async throws {
        let proxy = FakeProxyService(state: .unavailable(reason: "x"))
        proxy.routeAnswers = true   // answers, yet every check still finds it unavailable
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), proxy: proxy, routePollInterval: .milliseconds(5)) {
            $0.localModeOn = true
        }
        await model.ensureProxy()
        let before = proxy.checks
        await waitUntil { proxy.checks > before }
        await waitUntil { proxy.routeRefreshes >= 10 }
        XCTAssertEqual(proxy.checks, before + 1, "at most one check per recheck interval")
    }

    /// An older router that keeps answering while every check finds it unavailable (its version never matches):
    /// each recheck that changes nothing doubles the wait before the next, so the agent is not restarted (and
    /// its streams cut) on every poll.
    func test_routePoll_recheckBacksOffWhileNothingChanges() async {
        let proxy = FakeProxyService(state: .unavailable(reason: "version"))
        proxy.routeAnswers = true
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), proxy: proxy, routePollInterval: .milliseconds(1),
                              proxyRecheckInterval: .milliseconds(1)) {
            $0.localModeOn = true
        }
        await model.ensureProxy()
        let before = proxy.checks
        let end = Date().addingTimeInterval(5)
        while proxy.routeRefreshes < 150, Date() < end { try? await Task.sleep(for: .milliseconds(1)) }
        let checks = proxy.checks - before
        XCTAssertGreaterThanOrEqual(checks, 2, "it still rechecks")
        XCTAssertLessThan(checks * 4, proxy.routeRefreshes, "checks \(checks), polls \(proxy.routeRefreshes)")
    }

    func test_routePoll_stopsWhenLocalModeOff() async throws {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        proxy.route = route("fallback")
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), proxy: proxy, routePollInterval: .milliseconds(5))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(proxy.routeRefreshes, 0, "no polling while local mode is off")
        await model.setLocalMode(true)
        await waitUntil { proxy.routeRefreshes >= 2 }
        await model.setLocalMode(false)
        XCTAssertNil(model.route, "the route is forgotten when local mode turns off")
        let count = proxy.routeRefreshes
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(proxy.routeRefreshes, count, "the poll stopped")
        XCTAssertNil(model.route)
    }

    // MARK: MLX restart from the route poll

    private func mlxRoute(_ state: String, failure: EngineID? = nil) -> ProxyServiceManager.RouteStatus {
        .init(state: state, engine: .mlx, model: "m1", reason: "primary", speed: "ok", engineFailure: failure)
    }

    private func waitForRestarts(_ engine: FakeEngine, _ n: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(2)
        while await engine.failureRestarts < n {
            guard Date() < end else { return XCTFail("timed out", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// The router finds MLX down (the server crashed): with "Start it automatically", the app restarts it once
    /// for that failure; with another policy it never does.
    func test_routeDownMLX_restartsEngineWhenPolicyAutoStart() async throws {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        proxy.route = mlxRoute("down")
        let mlx = FakeEngine(id: .mlx, installed: ["m1"])
        let model = makeModel(engine: mlx, proxy: proxy, routePollInterval: .milliseconds(5),
                              engineRestartInterval: .milliseconds(1)) {
            $0.localModeOn = true
            $0.engineDownPolicy = .autoStart
        }
        await waitForRestarts(mlx, 1)
        await waitUntil { proxy.routeRefreshes >= 6 }
        let once = await mlx.failureRestarts
        XCTAssertEqual(once, 1, "a down that lasts is one failure, not one per poll")
        await model.setLocalMode(false)

        for policy in [EngineDownPolicy.fallBackToCloud, .fail] {
            let p = FakeProxyService(state: .running(version: "dev"))
            p.route = mlxRoute("down")
            let other = FakeEngine(id: .mlx, installed: ["m1"])
            let m = makeModel(engine: other, proxy: p, routePollInterval: .milliseconds(5),
                              engineRestartInterval: .milliseconds(1)) {
                $0.localModeOn = true
                $0.engineDownPolicy = policy
            }
            await waitUntil { p.routeRefreshes >= 6 }
            let none = await other.failureRestarts
            XCTAssertEqual(none, 0, "\(policy): never restarted")
            await m.setLocalMode(false)
        }

        // Down on another engine, or MLX already answering again (a stale "down"): nothing to restart.
        let p = FakeProxyService(state: .running(version: "dev"))
        p.route = .init(state: "down", engine: .ollama, model: "m1", reason: "primary", speed: "ok", engineFailure: nil)
        let serving = FakeEngine(id: .mlx, installed: ["m1"])
        try await serving.startServing()
        let m = makeModel(engine: serving, proxy: p, routePollInterval: .milliseconds(5),
                          engineRestartInterval: .milliseconds(1)) { $0.localModeOn = true }
        await waitUntil { p.routeRefreshes >= 4 }
        p.route = mlxRoute("down")
        let seen = p.routeRefreshes
        await waitUntil { p.routeRefreshes >= seen + 4 }
        let still = await serving.failureRestarts
        XCTAssertEqual(still, 0)
        await m.setLocalMode(false)
    }

    /// A dead generation stays reported until an answer succeeds: one restart per failure, and at most one a minute
    /// even when failures come and go.
    func test_engineFailureMLX_restartsAtMostOncePerMinute() async throws {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        proxy.route = mlxRoute("local", failure: .mlx)
        let mlx = FakeEngine(id: .mlx, installed: ["m1"])
        let model = makeModel(engine: mlx, proxy: proxy, routePollInterval: .milliseconds(5)) { $0.localModeOn = true }
        await waitForRestarts(mlx, 1)
        await waitUntil { proxy.routeRefreshes >= 6 }
        proxy.route = mlxRoute("local")
        var seen = proxy.routeRefreshes
        await waitUntil { proxy.routeRefreshes >= seen + 2 }
        proxy.route = mlxRoute("local", failure: .mlx)
        seen = proxy.routeRefreshes
        await waitUntil { proxy.routeRefreshes >= seen + 6 }
        let once = await mlx.failureRestarts
        XCTAssertEqual(once, 1, "a second failure within the minute waits")
        await model.setLocalMode(false)

        // Past the interval, a new failure restarts again; a sticky one still does not.
        let p = FakeProxyService(state: .running(version: "dev"))
        p.route = mlxRoute("local", failure: .mlx)
        let quick = FakeEngine(id: .mlx, installed: ["m1"])
        let m = makeModel(engine: quick, proxy: p, routePollInterval: .milliseconds(5),
                          engineRestartInterval: .milliseconds(1)) { $0.localModeOn = true }
        await waitForRestarts(quick, 1)
        seen = p.routeRefreshes
        await waitUntil { p.routeRefreshes >= seen + 6 }
        let sticky = await quick.failureRestarts
        XCTAssertEqual(sticky, 1, "the same failure is restarted once")
        p.route = mlxRoute("local")
        seen = p.routeRefreshes
        await waitUntil { p.routeRefreshes >= seen + 2 }
        p.route = mlxRoute("local", failure: .mlx)
        await waitForRestarts(quick, 2)
        await m.setLocalMode(false)
    }

    func test_changingRetention_pushesConfig() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy)
        await model.setLogRetentionDays(30)
        XCTAssertEqual(proxy.pushed, [ProxyConfig(logContent: false, retentionDays: 30, routing: RoutingConfig(active: nil))])
        await model.setLogContent(true)
        XCTAssertEqual(proxy.pushed.last, ProxyConfig(logContent: true, retentionDays: 30, routing: RoutingConfig(active: nil)))
    }

    func test_changingSettings_whileProxyDown_pushesNothing_butTheNextCheckDoes() async {
        let proxy = FakeProxyService(state: .unavailable(reason: "off"))
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy)
        await model.setLogRetentionDays(30)
        XCTAssertTrue(proxy.pushed.isEmpty)
        proxy.state = .running(version: "dev")
        await model.restartProxy()
        XCTAssertEqual(proxy.pushed, [ProxyConfig(logContent: false, retentionDays: 30, routing: RoutingConfig(active: nil))])
        XCTAssertEqual(model.proxyState, .running(version: "dev"))
        XCTAssertFalse(model.proxyRestarting)
    }

    // MARK: Recording and retention: pending, confirmed, not confirmed

    /// REQ-01: pending until the router answers, then confirmed. The same for both settings.
    func test_logSettings_pendingUntilTheRouterAnswers() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy)
        await model.ensureProxy()
        XCTAssertEqual(model.logSettingsState, .confirmed)
        let changes: [@MainActor () async -> Void] = [{ await model.setLogContent(true) },
                                                      { await model.setLogRetentionDays(30) }]
        for change in changes {
            let before = proxy.pushed.count
            proxy.holdPushes = true
            let done = Task { await change() }
            await waitUntil { proxy.pushed.count == before + 1 }
            XCTAssertEqual(model.logSettingsState, .pending)
            proxy.releasePushes()
            await done.value
            XCTAssertEqual(model.logSettingsState, .confirmed)
        }
        XCTAssertEqual(proxy.applied?.logContent, true)
        XCTAssertEqual(proxy.applied?.retentionDays, 30)
    }

    /// REQ-02: at app start, the first check confirms the settings with no user action.
    func test_logSettings_confirmedAtStart() async {
        let proxy = FakeProxyService(state: .unknown)
        proxy.stateAfterCheck = .running(version: "dev")
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy)
        XCTAssertEqual(model.logSettingsState, .pending, "the first check has not run yet")
        await model.startRouting()
        XCTAssertEqual(model.logSettingsState, .confirmed)
    }

    /// REQ-03: refused, no token or no answer: not confirmed, and the choice stays visible.
    func test_logSettings_notConfirmedWhenThePushFails() async {
        let errors: [Error] = [ProxyServiceError.status(500), ProxyServiceError.noToken, URLError(.timedOut)]
        for error in errors {
            let proxy = FakeProxyService(state: .running(version: "dev"))
            let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy) { $0.logContent = true }
            await model.ensureProxy()
            XCTAssertEqual(model.logSettingsState, .confirmed)
            proxy.pushError = error
            await model.setLogContent(false)
            XCTAssertEqual(model.logSettingsState, .notConfirmed, "\(error)")
            XCTAssertFalse(model.settings.logContent, "the requested choice stays visible")
            XCTAssertEqual(proxy.applied?.logContent, true)
        }
    }

    /// REQ-03: the router is known to be down, at start or later: not confirmed, never left pending, even back on
    /// the value it acknowledged before.
    func test_logSettings_notConfirmedWhileTheRouterIsDown() async {
        let proxy = FakeProxyService(state: .unknown)
        proxy.stateAfterCheck = .unavailable(reason: "off")
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy)
        await model.startRouting()
        XCTAssertEqual(model.logSettingsState, .notConfirmed)

        proxy.stateAfterCheck = .running(version: "dev")
        await model.ensureProxy()
        XCTAssertEqual(model.logSettingsState, .confirmed)
        let pushes = proxy.pushed.count
        proxy.stateAfterCheck = nil
        proxy.state = .unavailable(reason: "off")
        for on in [true, false] {
            await model.setLogContent(on)
            XCTAssertEqual(model.logSettingsState, .notConfirmed)
            XCTAssertEqual(model.settings.logContent, on)
        }
        XCTAssertEqual(proxy.pushed.count, pushes, "nothing is sent to a router known to be down")
    }

    /// REQ-04: a check found the router down and the choice changed meanwhile. Once it answers, the latest choice
    /// is sent once, then confirmed and never repeated, with local mode off as well as on.
    func test_logSettings_sentOnceWhenTheRouterComesBack() async throws {
        for localMode in [false, true] {
            let proxy = FakeProxyService(state: .unavailable(reason: "off"))
            proxy.routeAnswers = false
            let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy,
                                  routePollInterval: .milliseconds(5), proxyRecheckInterval: .milliseconds(5)) {
                $0.localModeOn = localMode; $0.logContent = true; $0.logRetentionDays = 7
            }
            await model.ensureProxy()
            await model.setLogContent(false)
            await model.setLogRetentionDays(30)
            let checks = proxy.checks
            let probes = proxy.probes
            await waitUntil { proxy.probes >= probes + 3 }
            XCTAssertEqual(proxy.checks, checks, "a silent router is not checked, so never restarted")
            XCTAssertEqual(model.logSettingsState, .notConfirmed)
            XCTAssertTrue(proxy.pushed.isEmpty)

            proxy.stateAfterCheck = .running(version: "dev")
            proxy.routeAnswers = true
            proxy.answering = true
            await waitUntil { model.logSettingsState == .confirmed }
            XCTAssertEqual(proxy.applied?.logContent, false)
            XCTAssertEqual(proxy.applied?.retentionDays, 30)
            let probesOnceConfirmed = proxy.probes
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(proxy.pushed.count, 1, "local mode \(localMode)")
            XCTAssertLessThanOrEqual(proxy.probes, probesOnceConfirmed + 1, "the probe stops once confirmed")
            await model.shutdown()
        }
    }

    /// REQ-04: a refused choice is sent again until the router takes it, without a check of the service.
    func test_logSettings_refusedChoiceIsResentUntilConfirmed() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        proxy.pushError = ProxyServiceError.status(500)
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy, proxyRecheckInterval: .milliseconds(5))
        await model.setLogContent(true)
        await waitUntil { proxy.pushed.count >= 3 }
        XCTAssertNil(proxy.applied)
        proxy.pushError = nil
        await waitUntil { model.logSettingsState == .confirmed }
        XCTAssertEqual(proxy.applied?.logContent, true)
        XCTAssertEqual(proxy.checks + proxy.restarts, 0)
    }

    /// An older router that keeps answering while every check finds it unavailable: the resend goes through the
    /// growing wait, so it is not restarted on every probe.
    func test_logSettings_resendBacksOffWhileNothingChanges() async {
        let proxy = FakeProxyService(state: .unavailable(reason: "version"))
        proxy.answering = true
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy, proxyRecheckInterval: .milliseconds(5))
        await model.ensureProxy()
        let before = proxy.checks, probes = proxy.probes
        await waitUntil { proxy.probes >= probes + 40 }
        let checks = proxy.checks - before
        XCTAssertGreaterThanOrEqual(checks, 2, "it still checks")
        XCTAssertLessThan(checks * 3, proxy.probes - probes, "checks \(checks), probes \(proxy.probes - probes)")
        await model.shutdown()
    }

    /// Removing Localia from the shell unregisters the agent: a choice still waiting never registers it again.
    func test_logSettings_resendStopsWhenTheServiceIsUninstalled() async throws {
        let proxy = FakeProxyService(state: .unavailable(reason: "off"))
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy, proxyRecheckInterval: .milliseconds(5))
        await model.ensureProxy()
        await waitUntil { proxy.probes >= 1 }
        await model.removeFromShell()
        proxy.answering = true
        let checks = proxy.checks
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(proxy.checks, checks)
        XCTAssertEqual(model.logSettingsState, .notConfirmed)
    }

    /// REQ-05: on, then off while the first push waits: one push at a time, and the router ends on off.
    func test_logSettings_latestChoiceWinsWhenTwoChangesOverlap() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        proxy.holdPushes = true
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy)
        let on = Task { await model.setLogContent(true) }
        await waitUntil { proxy.pushed.count == 1 }
        let off = Task { await model.setLogContent(false) }
        await waitUntil { !model.settings.logContent }
        XCTAssertEqual(model.logSettingsState, .pending)
        proxy.releasePushes()
        await on.value
        await off.value
        XCTAssertEqual(proxy.pushed.map(\.logContent), [true, false])
        XCTAssertEqual(proxy.maxInFlight, 1)
        XCTAssertEqual(proxy.applied?.logContent, false)
        XCTAssertEqual(model.logSettingsState, .confirmed)
    }

    /// REQ-05: a routing push and a settings change overlap: the router ends on the latest of both.
    func test_logSettings_andRoutingOverlap_endOnTheLatestOfBoth() async throws {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let model = makeModel(engine: FakeEngine(installed: ["m1", "m2"]), proxy: proxy) {
            $0.lastModel = "m1"; $0.defaultModel = "m1"; $0.logContent = true
        }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        let row = try XCTUnwrap(model.installed.first { $0.name == "m2" })
        let before = proxy.pushed.count
        proxy.holdPushes = true
        let off = Task { await model.setLogContent(false) }
        await waitUntil { proxy.pushed.count == before + 1 }
        let routing = Task { await model.setDefault(row) }
        await waitUntil { model.settings.lastModel == "m2" || model.settings.defaultModel == "m2" }
        proxy.releasePushes()
        await off.value
        await routing.value
        XCTAssertEqual(proxy.maxInFlight, 1)
        XCTAssertEqual(proxy.applied?.logContent, false)
        XCTAssertEqual(proxy.applied?.routing?.active?.model, "m2")
        XCTAssertEqual(model.logSettingsState, .confirmed)
    }

    /// The same llmfit candidate on the other engines, in priority order (llama.cpp, MLX, Ollama), each with its own
    /// engine's window; MLX's loaded model is named for the router.
    func test_routingConfig_listsSameCandidateOnOtherEngines_inOrder() async {
        let llama = FakeEngine(id: .llamaCpp, installed: ["q-gguf"], contextWindow: 65536)
        let ollama = FakeEngine(installed: ["other", "q-localia"], contextWindow: 32768)
        let mlx = FakeEngine(id: .mlx, installed: ["q-mlx"], loaded: ["q-mlx"], contextWindow: 40960)
        let model = makeModel(engine: mlx, others: [llama, ollama]) {
            $0.activeEngine = .llamaCpp
            $0.lastModel = "q-gguf"
            $0.modelIDs = ["q-gguf": "org/Q", "q-localia": "org/Q", "q-mlx": "org/Q", "other": "org/O"]
        }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        let routing = await model.routingConfig()
        XCTAssertEqual(routing, RoutingConfig(
            active: TargetSpec(engine: .llamaCpp, model: "q-gguf", contextTokens: 65536),
            equivalents: [TargetSpec(engine: .mlx, model: "q-mlx", contextTokens: 40960),
                          TargetSpec(engine: .ollama, model: "q-localia", contextTokens: 32768)],
            mlxModel: "q-mlx"))
    }

    /// A served name with no candidate id (a model the user pulled themselves) is never an equivalent, even
    /// under the same name; nothing is equivalent to an active model without one.
    func test_routingConfig_skipsModelsWithoutCandidateID() async {
        let ollama = FakeEngine(installed: ["plain"])
        let llama = FakeEngine(id: .llamaCpp, installed: ["plain", "q-gguf"])
        let model = makeModel(engine: ollama, others: [llama]) {
            $0.lastModel = "plain"
            $0.modelIDs = ["q-gguf": "org/Q"]
        }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        let routing = await model.routingConfig()
        XCTAssertEqual(routing.active, TargetSpec(engine: .ollama, model: "plain", contextTokens: 32768))
        XCTAssertEqual(routing.equivalents, [])
        XCTAssertNil(routing.mlxModel)
    }

    /// Choosing another model pushes it to the router as the active one, also while local mode is on (the
    /// launch target is resolved again first).
    func test_pushAfterModelChange() async throws {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let ollama = FakeEngine(installed: ["m1", "m2"])
        let model = makeModel(engine: ollama, proxy: proxy) { $0.lastModel = "m1"; $0.defaultModel = "m1" }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        await model.setLocalMode(true)
        let row = try XCTUnwrap(model.installed.first { $0.name == "m2" })
        await model.setDefault(row)
        XCTAssertEqual(proxy.pushed.last?.routing?.active, TargetSpec(engine: .ollama, model: "m2", contextTokens: 32768))
    }

    /// The start check pushes the routing too, and a download or a delete pushes it again.
    func test_pushOnStartCheck_andAfterDownloadAndDelete() async throws {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let llama = FakeEngine(id: .llamaCpp, installed: ["g1"])
        let model = makeModel(engine: llama, proxy: proxy) {
            $0.activeEngine = .llamaCpp; $0.lastModel = "g1"; $0.modelIDs = ["g1": "org/G"]
        }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.ensureProxy()
        XCTAssertEqual(proxy.pushed.last?.routing?.active?.model, "g1")
        let pushes = proxy.pushed.count
        let row = try XCTUnwrap(model.installed.first { $0.name == "g1" })
        await model.delete(row)
        XCTAssertGreaterThan(proxy.pushed.count, pushes)
    }

    /// Settings "Restart" forces a restart of the service, not just another check.
    func test_restartProxy_forcesARestart() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy)
        await model.restartProxy()
        XCTAssertEqual(proxy.restarts, 1)
        XCTAssertEqual(proxy.checks, 0)
    }

    /// A `.running` state that no longer answers (the service died since) is checked again before a launch,
    /// and the launch follows the result: direct here.
    func test_launch_staleRunningProxy_isRechecked_andRoutesPerTheResult() async throws {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        proxy.answering = false
        proxy.stateAfterCheck = .unavailable(reason: "gone")
        let engine = FakeEngine(installed: ["m1"]), tool = FakeTool()
        let model = makeModel(engine: engine, tool: tool, proxy: proxy)
        await model.setLocalMode(true)
        await model.launch(folder: try folder())
        XCTAssertEqual(proxy.checks, 1)
        guard case let .local(_, baseURL, _, _) = tool.targets.last else { return XCTFail("\(tool.targets)") }
        XCTAssertEqual(baseURL, engine.baseURL)
        XCTAssertEqual(model.proxyState, .unavailable(reason: "gone"))
    }

    /// A proxy that answers is used as is: no check on the launch path.
    func test_launch_answeringProxy_routesThroughIt_withoutACheck() async throws {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let engine = FakeEngine(installed: ["m1"]), tool = FakeTool()
        let model = makeModel(engine: engine, tool: tool, proxy: proxy)
        await model.setLocalMode(true)
        let checksBefore = proxy.checks
        await model.launch(folder: try folder())
        XCTAssertEqual(proxy.checks, checksBefore)
        XCTAssertGreaterThanOrEqual(proxy.probes, 1)
        guard case let .local(_, baseURL, _, _) = tool.targets.last else { return XCTFail("\(tool.targets)") }
        XCTAssertEqual(baseURL.port, LocaliaConstants.proxyPort)
    }

    /// At start the shim state is written once the first router check is done, never Direct before it:
    /// a running router gives the `auto` URL, a down one the engine's own address.
    func test_startRouting_writesTheShimStateAfterTheRouterCheck() async {
        for running in [true, false] {
            let shim = FakeShim()
            let proxy = FakeProxyService(state: .unknown)
            proxy.stateAfterCheck = running ? .running(version: "dev") : .unavailable(reason: "off")
            let engine = FakeEngine(installed: ["m1"])
            let model = makeModel(engine: engine, shim: shim, proxy: proxy) {
                $0.localModeOn = true; $0.localModeScope = .everyClaude; $0.lastModel = "m1"
            }
            XCTAssertEqual(shim.bases, [], "nothing is written before start")
            await model.startRouting()
            XCTAssertEqual(proxy.checks, 1)
            XCTAssertEqual(shim.bases.count, 1, "one write, after the check: \(shim.bases)")
            XCTAssertEqual(shim.bases.first.map { ProxyURL.isRouted($0) }, running, "\(shim.bases)")
            if !running { XCTAssertEqual(shim.bases.first, engine.baseURL) }
        }
        // The check changes nothing (the state stays unknown): written anyway, so a new build's shim follows.
        let shim = FakeShim()
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), shim: shim, proxy: FakeProxyService(state: .unknown)) {
            $0.localModeOn = true; $0.localModeScope = .everyClaude
        }
        await model.startRouting()
        XCTAssertEqual(shim.bases.count, 1)
    }

    /// In "every claude" scope the shim follows the router: Direct while it is down, the routed URL (and a
    /// proxy probe) once the status poll sees it healthy, the engine's own address again when it dies.
    func test_everyClaudeScope_shimMovesToTheRouterWhenItBecomesHealthy() async {
        let shim = FakeShim()
        let proxy = FakeProxyService(state: .unavailable(reason: "starting"))
        proxy.routeAnswers = false
        let engine = FakeEngine(installed: ["m1"])
        let model = makeModel(engine: engine, shim: shim, proxy: proxy, routePollInterval: .milliseconds(5),
                              proxyRecheckInterval: .milliseconds(1)) {
            $0.localModeOn = true; $0.localModeScope = .everyClaude; $0.lastModel = "m1"
            $0.engineRoutes[.ollama] = .proxy
        }
        await model.ensureProxy()
        XCTAssertEqual(shim.bases.last, engine.baseURL, "router down: the engine's own address")
        XCTAssertNil(shim.proxyProbes.last ?? nil)
        proxy.routeAnswers = true
        proxy.stateAfterCheck = .running(version: "dev")
        await waitUntil { shim.bases.last.map { ProxyURL.isRouted($0) } == true }
        XCTAssertEqual(shim.bases.last?.port, LocaliaConstants.proxyPort)
        XCTAssertNotNil(shim.proxyProbes.last ?? nil, "a routed state carries the proxy probe")
    }

    func test_everyClaudeScope_shimMovesBackToTheEngineWhenTheRouterStopsBeingHealthy() async {
        let shim = FakeShim()
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let engine = FakeEngine(installed: ["m1"])
        let model = makeModel(engine: engine, shim: shim, proxy: proxy, routePollInterval: .milliseconds(5),
                              proxyRecheckInterval: .milliseconds(1)) {
            $0.localModeOn = true; $0.localModeScope = .everyClaude; $0.lastModel = "m1"
            $0.engineRoutes[.ollama] = .proxy
        }
        await model.startRouting()
        XCTAssertEqual(shim.bases.last?.port, LocaliaConstants.proxyPort)
        proxy.routeAnswers = false
        proxy.stateAfterCheck = .unavailable(reason: "died")
        await waitUntil { shim.bases.last == engine.baseURL }
        XCTAssertEqual(shim.bases.last, engine.baseURL)
        XCTAssertNil(shim.proxyProbes.last ?? nil)
    }

    func test_changingRoute_refreshesTheShimState() async {
        let shim = FakeShim()
        let model = makeModel(engine: FakeEngine(installed: []), shim: shim)
        await model.setScope(.everyClaude)   // the shim state is only written in this scope
        let before = shim.states.count
        await model.setRoute(.direct, for: .ollama)
        XCTAssertEqual(model.settings.engineRoutes[.ollama], .direct)
        XCTAssertEqual(shim.states.count, before + 1)
    }

    func test_erase_goesToTheService_andItsErrorSurfaces() async throws {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy)
        var announced: [ErasedProxyData] = []
        let sink = model.proxyDataErased.sink { announced.append($0) }
        defer { sink.cancel() }
        try await model.eraseProxyData(log: true, stats: false)
        XCTAssertEqual(proxy.erased.map { [$0.log, $0.stats] }, [[true, false]])
        XCTAssertEqual(announced, [ErasedProxyData(log: true, stats: false)])
        proxy.eraseError = ProxyServiceError.status(500)
        do { try await model.eraseProxyData(log: false, stats: true); XCTFail("expected a throw") } catch {
            XCTAssertEqual(error as? ProxyServiceError, .status(500))
        }
        XCTAssertEqual(announced.count, 1, "a failed erase clears nothing")
    }

    /// Refused, without a token (the router never ran) or without an answer: the sheet never says "Erased.", and
    /// erasing again works.
    func test_eraseSheet_saysErasedOnlyOnceConfirmed() async {
        let proxy = FakeProxyService(state: .running(version: "dev"))
        let model = makeModel(engine: FakeEngine(installed: []), proxy: proxy)
        for error in [ProxyServiceError.status(500), ProxyServiceError.noToken, URLError(.cannotConnectToHost),
                      URLError(.timedOut)] as [Error] {
            proxy.eraseError = error
            let outcome = await ProxyEraseSheet.erase(model, log: true, stats: true)
            XCTAssertEqual(outcome, .failed, "\(error)")
        }
        proxy.eraseError = nil
        let outcome = await ProxyEraseSheet.erase(model, log: true, stats: true)
        XCTAssertEqual(outcome, .done)
    }

    private func folder() throws -> URL {
        let f = base.appendingPathComponent("p", isDirectory: true)
        try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }

    /// llmfit-shaped rows: `count` fast, small, tool-capable Qwen models, best quality first.
    static func rows(_ count: Int, tps: Double = 40) throws -> [LlmfitRow] {
        let models = (0..<count).map { i -> [String: Any] in
            ["name": String(format: "Qwen/M%02d", i), "provider": "Qwen", "params_b": 3.0, "fit_level": "Perfect",
             "score_components": ["quality": 100.0 - Double(i)], "best_quant": "Q4_K_M",
             "memory_required_gb": 2.0, "estimated_tps": tps, "gguf_sources": [["provider": "unsloth", "repo": String(format: "unsloth/M%02d-GGUF", i)]],
             "capabilities": ["Tool Use"], "category": "Coding", "runnable": true]
        }
        let data = try JSONSerialization.data(withJSONObject: ["models": models])
        struct Envelope: Decodable { let models: [LlmfitRow] }
        return try JSONDecoder().decode(Envelope.self, from: data).models
    }

    func test_launchUsesCloudWhenLocalModeOff_andLocalWhenOn() async throws {
        let engine = FakeEngine(installed: ["m1"])
        let tool = FakeTool()
        let terminal = FakeTerminal()
        let model = makeModel(engine: engine, tool: tool, terminal: terminal)
        let folder = base.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // Local mode off: cloud target, nothing loaded, no session tracked.
        await model.launch(folder: folder)
        XCTAssertNil(model.alert)
        let firstTargets = tool.targets
        XCTAssertEqual(firstTargets.count, 1)
        guard case .cloud = firstTargets.first else { return XCTFail("expected .cloud, got \(String(describing: firstTargets.first))") }
        let loadsAfterCloud = await engine.loads
        XCTAssertEqual(loadsAfterCloud, [])
        XCTAssertEqual(terminal.opened.count, 1)

        // Local mode on: local target on the fake engine, model served and loaded, session tracked.
        await model.setLocalMode(true)
        XCTAssertTrue(model.isLocalModeOn)
        await model.launch(folder: folder)
        XCTAssertNil(model.alert)
        let targets = tool.targets
        XCTAssertEqual(targets.count, 2)
        guard case let .local(engineID, baseURL, served, window) = targets.last else {
            return XCTFail("expected .local, got \(String(describing: targets.last))")
        }
        XCTAssertEqual(engineID, .ollama)
        XCTAssertEqual(baseURL, engine.baseURL)
        XCTAssertEqual(served, "m1")
        XCTAssertEqual(window, 32768)   // the fake model's trained window
        let started = await engine.startCount
        let loads = await engine.loads
        XCTAssertGreaterThanOrEqual(started, 1)
        XCTAssertEqual(loads, ["m1"])
        XCTAssertEqual(terminal.opened.count, 2)
        let script = try String(contentsOf: terminal.opened[1].url, encoding: .utf8)
        XCTAssertTrue(script.contains("ANTHROPIC_BASE_URL"), script)
        XCTAssertTrue(script.contains("cd -- '\(folder.path)'"), script)
        // The isolated config trusts the folder (light profile): no trust prompt.
        let seedData = try Data(contentsOf: base.appendingPathComponent("claude-config/.claude.json"))
        let seed = try XCTUnwrap(JSONSerialization.jsonObject(with: seedData) as? [String: Any])
        let projects = try XCTUnwrap(seed["projects"] as? [String: Any])
        XCTAssertNotNil(projects[folder.standardizedFileURL.path], "\(projects.keys)")
        let inUse = await model.modelsInUse()
        XCTAssertEqual(inUse, [ModelKey(engine: .ollama, model: "m1")])
    }

    func test_localTool_writesItsConfigAndLaunchesOnTheLocalModel() async throws {
        let engine = FakeEngine(installed: ["m1"])
        let terminal = FakeTerminal()
        let codex = CodexTool(searchPaths: [URL(fileURLWithPath: "/usr/bin/true")])
        let model = makeModel(engine: engine, terminal: terminal, localTools: [codex])
        let folder = try folder()
        await model.refreshLocalTools()
        XCTAssertEqual(model.localTools.map(\.id), ["codex"])
        XCTAssertEqual(model.localTools.first?.path?.path, "/usr/bin/true")

        // Outside local mode the tool is refused: it has no cloud meaning.
        await model.launch(folder: folder, toolID: "codex")
        XCTAssertEqual(model.alert?.title, String(localized: "Local mode is off"))
        XCTAssertTrue(terminal.opened.isEmpty)
        model.alert = nil

        await model.setLocalMode(true)
        await model.launch(folder: folder, toolID: "codex")
        XCTAssertNil(model.alert)
        XCTAssertEqual(terminal.opened.count, 1)
        let home = Paths.tool("codex", base: base)
        let toml = try String(contentsOf: home.appendingPathComponent("config.toml"), encoding: .utf8)
        XCTAssertTrue(toml.contains(#"model = "m1""#), toml)
        XCTAssertTrue(toml.contains("base_url = \"\(engine.baseURL.absoluteString)/v1\""), toml)
        XCTAssertTrue(toml.contains("model_context_window = 32768"), toml)
        let script = try String(contentsOf: terminal.opened[0].url, encoding: .utf8)
        XCTAssertTrue(script.contains("export CODEX_HOME='\(home.path)'"), script)
        XCTAssertFalse(script.contains("ANTHROPIC"), script)
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent("claude-config/.claude.json").path))
        let inUse = await model.modelsInUse()
        XCTAssertEqual(inUse, [ModelKey(engine: .ollama, model: "m1")])
    }

    private func mlxModel(proxy: any ProxyServiceControlling, engine: FakeEngine, terminal: FakeTerminal,
                          tool: FakeTool = FakeTool()) -> AppModel {
        makeModel(engine: engine, tool: tool, terminal: terminal,
                  localTools: [CodexTool(searchPaths: [URL(fileURLWithPath: "/usr/bin/true")]),
                               OpenCodeTool(searchPaths: [URL(fileURLWithPath: "/usr/bin/true")])],
                  proxy: proxy) {
            $0.activeEngine = .mlx
        }
    }

    /// Through the router, Codex runs on MLX: the router speaks the Responses API for it. The tool gets the
    /// neutral model on the `auto` URL; the engine side (load, last model, session) keeps the real model.
    func test_launchCodexOnMLX_routed_isAllowed() async throws {
        let engine = FakeEngine(id: .mlx, installed: ["mlx-community/M-4bit"])
        let terminal = FakeTerminal()
        let model = mlxModel(proxy: FakeProxyService(state: .running(version: "dev")), engine: engine, terminal: terminal)
        await model.refreshAll()
        await model.refreshLocalTools()
        let rows = Dictionary(uniqueKeysWithValues: model.localTools.map { ($0.id, $0) })
        XCTAssertNil(model.unavailableReason(try XCTUnwrap(rows["codex"])))
        await model.setLocalMode(true)
        await model.launch(folder: try folder(), toolID: "codex")
        XCTAssertNil(model.alert)
        XCTAssertEqual(terminal.opened.count, 1)
        let toml = try String(contentsOf: Paths.tool("codex", base: base).appendingPathComponent("config.toml"), encoding: .utf8)
        XCTAssertTrue(toml.contains(#"model = "localia""#), toml)
        XCTAssertTrue(toml.range(of: #"base_url = "http://127\.0\.0\.1:11438/s/[0-9A-F-]{36}/auto/v1""#,
                                 options: .regularExpression) != nil, toml)
        let loads = await engine.loads
        XCTAssertEqual(loads, ["mlx-community/M-4bit"])
        XCTAssertEqual(model.settings.lastModel, "mlx-community/M-4bit")
        let inUse = await model.modelsInUse()
        XCTAssertEqual(inUse, [ModelKey(engine: .mlx, model: "mlx-community/M-4bit")])
        // The router reads the window the tool was launched with from the session's attribution.
        let attribs = try FileManager.default.contentsOfDirectory(at: Paths.sessions(base: base), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "attrib" }
        XCTAssertEqual(attribs.count, 1)
        let attrib = try String(contentsOf: try XCTUnwrap(attribs.first), encoding: .utf8)
        XCTAssertTrue(attrib.hasPrefix("tool=Codex\n"), attrib)
        XCTAssertTrue(attrib.hasSuffix("\ncontext=32768\n"), attrib)
    }

    /// Without the router, MLX has no Responses API: Codex is refused before anything is loaded (unreachable
    /// once settings are migrated and the router runs, but the guard stays).
    func test_launchCodexOnMLX_direct_isBlocked() async throws {
        let engine = FakeEngine(id: .mlx, installed: ["mlx-community/M-4bit"])
        let terminal = FakeTerminal()
        let model = mlxModel(proxy: InertProxyService(), engine: engine, terminal: terminal)
        await model.refreshAll()
        await model.refreshLocalTools()
        let rows = Dictionary(uniqueKeysWithValues: model.localTools.map { ($0.id, $0) })
        XCTAssertEqual(model.unavailableReason(try XCTUnwrap(rows["codex"])),
                       String(localized: "Needs the Responses API, which \(AppModel.engineName(.mlx)) does not offer"))
        XCTAssertNil(model.unavailableReason(try XCTUnwrap(rows["opencode"])))
        await model.setLocalMode(true)
        await model.launch(folder: try folder(), toolID: "codex")
        XCTAssertEqual(model.alert?.title, String(localized: "\("Codex") cannot use \(AppModel.engineName(.mlx))"))
        XCTAssertTrue(terminal.opened.isEmpty)
        let loads = await engine.loads
        XCTAssertEqual(loads, [], "nothing is loaded for a launch that cannot work")
        // On another engine Codex is offered again.
        await model.setActiveEngine(.ollama)
        XCTAssertNil(model.unavailableReason(try XCTUnwrap(rows["codex"])))
    }

    /// MLX is reached only through the router: with the router down a launch stops before loading anything
    /// and offers to restart it.
    func test_launchMLX_routerDown_showsRestartAlert() async throws {
        let engine = FakeEngine(id: .mlx, installed: ["mlx-community/M-4bit"])
        let terminal = FakeTerminal(), tool = FakeTool()
        let proxy = FakeProxyService(state: .unavailable(reason: "off"))
        let model = mlxModel(proxy: proxy, engine: engine, terminal: terminal, tool: tool)
        await model.refreshAll()
        await model.refreshLocalTools()
        await model.setLocalMode(true)
        for toolID in [nil, "opencode"] as [String?] {
            model.alert = nil
            await model.launch(folder: try folder(), toolID: toolID)
            let alert = try XCTUnwrap(model.alert, "\(String(describing: toolID))")
            XCTAssertEqual(alert.title, String(localized: "Localia's router is not running"))
            XCTAssertEqual(alert.message,
                           String(localized: "Localia's router is needed for this model. Click Restart, then try again."))
            XCTAssertEqual(alert.action?.title, String(localized: "Restart"))
            // Simple mode: no engine named, and the sentence matches the button.
            let simple = alert.simplified(heavyApps: [])
            XCTAssertEqual(simple.message, String(localized: "Click Restart, then try again."))
            XCTAssertEqual(simple.action?.title, String(localized: "Restart"))
        }
        XCTAssertTrue(terminal.opened.isEmpty)
        XCTAssertTrue(tool.targets.isEmpty)
        let loads = await engine.loads
        XCTAssertEqual(loads, [])
        let restartsBefore = proxy.restarts
        await model.alert?.action?.run()
        XCTAssertEqual(proxy.restarts, restartsBefore + 1)
    }

    func test_localTool_refusedOutsideLocalMode() async throws {
        let terminal = FakeTerminal()
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), terminal: terminal,
                              localTools: [OpenCodeTool(searchPaths: [URL(fileURLWithPath: "/usr/bin/true")])])
        XCTAssertFalse(model.isLocalModeOn)
        await model.launch(folder: try folder(), toolID: "opencode")
        XCTAssertEqual(model.alert?.title, String(localized: "Local mode is off"))
        XCTAssertTrue(terminal.opened.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Paths.tool("opencode", base: base)
            .appendingPathComponent("opencode.json").path))
    }

    func test_localTool_smallContext_warnsThenLaunchesAnyway() async throws {
        let engine = FakeEngine(installed: ["m1"], contextWindow: 4096)
        let terminal = FakeTerminal()
        let model = makeModel(engine: engine, terminal: terminal,
                              localTools: [CodexTool(searchPaths: [URL(fileURLWithPath: "/usr/bin/true")])])
        await model.setLocalMode(true)
        await model.launch(folder: try folder(), toolID: "codex")
        let alert = try XCTUnwrap(model.alert)
        XCTAssertEqual(alert.title, String(localized: "Context window too small"))
        XCTAssertTrue(terminal.opened.isEmpty)
        let unloads = await engine.unloads
        XCTAssertEqual(unloads, ["m1"], "the model loaded for the refused launch is unloaded")
        model.alert = nil
        await alert.action?.run()
        XCTAssertNil(model.alert)
        XCTAssertEqual(terminal.opened.count, 1)
    }

    func test_llamaBusy_namesTheRunningTool() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"])
        let model = makeModel(engine: llama, configure: { $0.defaultModel = "X"; $0.activeEngine = .llamaCpp })
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.setLocalMode(true)
        await model.launch(folder: try folder())
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.runningSessions.first?.tool, "Fake")
        await model.setDefault(try XCTUnwrap(model.installed.first { $0.name == "Y" }))
        XCTAssertTrue(model.alert?.message.contains("Fake") == true, model.alert?.message ?? "")
    }

    func test_localTool_notInstalled_alertsAndLaunchesNothing() async throws {
        let engine = FakeEngine(installed: ["m1"])
        let terminal = FakeTerminal()
        let pi = PiTool(searchPaths: [base.appendingPathComponent("nope/pi")], runner: FailingRunner())
        let model = makeModel(engine: engine, terminal: terminal, localTools: [pi])
        await model.setLocalMode(true)
        await model.launch(folder: try folder(), toolID: "pi")
        XCTAssertEqual(model.alert?.title, String(localized: "\("Pi") is not installed"))
        XCTAssertTrue(terminal.opened.isEmpty)
        XCTAssertNil(model.localTools.first?.path)
        XCTAssertEqual(model.localTools.first?.installPage, pi.installPage)
    }

    func test_firstLoadMeasuresSpeedOnce_underCandidateID() async throws {
        let engine = FakeEngine(installed: ["hf.co/org/M1-GGUF:Q4_K_M-localia"])
        let meter = FakeSpeedMeter(result: (tps: 42, memoryGB: 5.5))
        let model = makeModel(engine: engine, tool: FakeTool(), terminal: FakeTerminal(), meter: meter)
        model.settings.modelIDs["hf.co/org/M1-GGUF:Q4_K_M-localia"] = "org/M1"
        let folder = base.appendingPathComponent("p", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        await model.setLocalMode(true)
        await model.launch(folder: folder)
        XCTAssertNil(model.alert)
        XCTAssertEqual(meter.calls, 1)
        XCTAssertEqual(model.settings.measurements.tps["org/M1"], 42)
        XCTAssertEqual(model.settings.measurements.memoryGB["org/M1"], 5.5)

        await model.launch(folder: folder)
        XCTAssertEqual(meter.calls, 1, "a measured model is not measured again")
    }

    func test_sessionEndUnloadsModelLoadedByLocalia() async throws {
        let engine = FakeEngine(installed: ["m1"])
        let terminal = FakeTerminal()
        let model = makeModel(engine: engine, tool: FakeTool(), terminal: terminal)
        let folder = base.appendingPathComponent("p", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await model.setLocalMode(true)
        await model.launch(folder: folder)

        // The launch script writes <id>.done on exit; simulate it.
        guard let scriptURL = terminal.opened.first?.url else { return XCTFail("no terminal opened") }
        let done = scriptURL.deletingPathExtension().appendingPathExtension("done")
        try "0\n".write(to: done, atomically: true, encoding: .utf8)
        await model.pollSessions()
        let unloads = await engine.unloads
        XCTAssertEqual(unloads, ["m1"])
        let inUse = await model.modelsInUse()
        XCTAssertTrue(inUse.isEmpty)
    }

    // MARK: Fix round 1

    /// localia://start: only the current local model, only if installed, loaded once.
    func test_startURL_acceptsOnlyCurrentInstalledModel() async throws {
        let engine = FakeEngine(installed: ["m1", "m2"])
        let model = makeModel(engine: engine) { $0.lastModel = "m1" }
        await model.handleStart(model: "evil-model")
        await model.handleStart(model: "m2")   // installed, but not the current local model
        await model.handleStart(model: "")
        var loads = await engine.loads
        XCTAssertEqual(loads, [])
        await model.handleStart(model: "m1")
        await model.handleStart(model: "m1")   // already loaded: nothing more
        loads = await engine.loads
        XCTAssertEqual(loads, ["m1"])
    }

    func test_startURL_currentButNotInstalled_orMemoryShort_doesNotLoad() async throws {
        let gone = FakeEngine(installed: ["other"])
        let m1 = makeModel(engine: gone) { $0.lastModel = "m1" }
        await m1.handleStart(model: "m1")
        let goneLoads = await gone.loads
        XCTAssertEqual(goneLoads, [])

        let engine = FakeEngine(installed: ["m1"])
        let short = makeModel(engine: engine, availableGB: 0) { $0.lastModel = "m1" }
        await short.handleStart(model: "m1")
        let loads = await engine.loads
        XCTAssertEqual(loads, [], "memory warning: no silent load")
    }

    /// A model the user loaded themselves is never unloaded by Localia.
    func test_alreadyLoadedModel_isNotUnloadedAtSessionEnd_orByFreeMemory() async throws {
        let engine = FakeEngine(installed: ["m1"], loaded: ["m1"])
        let terminal = FakeTerminal()
        let meter = FakeSpeedMeter()
        let model = makeModel(engine: engine, terminal: terminal, meter: meter)
        await model.setLocalMode(true)
        await model.launch(folder: try folder())
        XCTAssertNil(model.alert)
        let loads = await engine.loads
        XCTAssertEqual(loads, [], "a model someone else loaded is never (re)loaded by Localia")
        XCTAssertEqual(meter.owned, [false], "nor given Localia's keep_alive by the speed probe")
        guard let scriptURL = terminal.opened.first?.url else { return XCTFail("no terminal opened") }
        try "0\n".write(to: scriptURL.deletingPathExtension().appendingPathExtension("done"), atomically: true, encoding: .utf8)
        await model.pollSessions()
        await model.freeMemory()
        let unloads = await engine.unloads
        XCTAssertEqual(unloads, [])
    }

    /// The ratio uses uncapped estimates: a measured model ranked past the display cap still counts.
    func test_speedRatioUsesMeasuredModelPastTheCap() async throws {
        let engine = FakeEngine(installed: ["a", "b"])
        let meter = FakeSpeedMeter(perModel: ["a": (20, 2), "b": (10, 2)])
        let model = makeModel(engine: engine, meter: meter, rows: try Self.rows(14)) {
            $0.modelIDs = ["a": "Qwen/M00", "b": "Qwen/M13"]   // M13 is the 14th: past the cap of 12
        }
        await model.refreshAll()
        await model.refreshRecommendations()
        for name in ["a", "b"] {
            let row = try XCTUnwrap(model.installed.first { $0.name == name })
            await model.measureSpeed(row)
        }
        // ratios 20/40 = 0.5 and 10/40 = 0.25 -> median 0.375 (a capped list would see only one ratio -> nil)
        XCTAssertEqual(try XCTUnwrap(model.settings.measurements.speedRatio), 0.375, accuracy: 1e-9)
    }

    /// In everyClaude scope a failed shim write is reported, not swallowed.
    func test_shimStateFailure_isReported() async throws {
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), shim: FakeShim(failWrites: true)) {
            $0.localModeScope = .everyClaude
        }
        await model.setActiveEngine(.ollama)
        XCTAssertNotNil(model.alert)
    }

    /// Download sizes come from the network only when the user clicks Download.
    func test_downloadSizeFetchedOnlyOnDownload() async throws {
        let sizes = FakeSizes()
        let engine = FakeEngine(installed: [])
        let model = makeModel(engine: engine, rows: try Self.rows(3), sizes: sizes)
        await model.refreshAll()
        await model.refreshRecommendations()
        XCTAssertEqual(sizes.calls, 0)
        let c = try XCTUnwrap(model.recommendation?.candidates.first)
        model.download(c)
        for _ in 0..<100 where !model.downloads.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(sizes.calls, 1)
        XCTAssertEqual(model.settings.modelIDs[c.id], c.id)
    }

    // MARK: - Hugging Face (1.0.2)

    static func hfEntry(_ repo: String, verdict: Fit? = .good, memoryGB: Double = 8) -> HFCatalogEntry {
        HFCatalogEntry(candidate: ModelCandidate(id: repo, displayName: repo, ggufRepo: repo, quant: "Q4_K_M",
                                                 weightsGB: 4, memoryGB: memoryGB, estimatedTPS: 22,
                                                 fit: verdict ?? .marginal, slow: false, supportsTools: true,
                                                 memoryIsMeasured: false, speedIsMeasured: false, quality: 0,
                                                 source: .huggingface, fits: verdict != nil),
                       createdAt: "2026-11-01T00:00:00.000Z", downloads: 10)
    }

    func test_hfRecent_gradedWithLlmfitSpeedConstantAndDedupedAgainstLlmfit() async throws {
        let hf = FakeHFCatalog(recent: [Self.hfEntry("bartowski/New-GGUF")])
        let model = makeModel(engine: FakeEngine(installed: []), rows: try Self.rows(3), hf: hf)
        await model.loadHFRecent()
        XCTAssertTrue(hf.contexts.isEmpty, "no llmfit rows yet: no speed constant, no request")
        XCTAssertEqual(model.hfRecentState, .waitingForLlmfit, "said, not a silent empty section")
        await model.refreshRecommendations()
        await model.loadHFRecent()
        let ctx = try XCTUnwrap(hf.contexts.first)
        XCTAssertEqual(ctx.speedConstant, 40 * 3 * 0.58, accuracy: 1e-9, "tps x weights GB, from llmfit rows")
        XCTAssertEqual(ctx.poolGB, model.profile.usablePoolGB)
        XCTAssertTrue(ctx.knownRepos.contains("unsloth/m00-gguf"))
        XCTAssertTrue(ctx.knownBases.contains("qwen/m00"))
        XCTAssertEqual(model.hfRecentState, .loaded)
        XCTAssertEqual(model.hfRecent.map(\.id), ["bartowski/New-GGUF"])
        await model.loadHFRecent()
        XCTAssertEqual(hf.contexts.count, 1, "loaded once; Refresh forces a reload")
        await model.loadHFRecent(force: true)
        XCTAssertEqual(hf.contexts.count, 2)
    }

    func test_hfOffline_onlyHFSectionsUnavailable() async throws {
        let hf = FakeHFCatalog(offline: true)
        let model = makeModel(engine: FakeEngine(installed: []), rows: try Self.rows(3), hf: hf)
        await model.refreshRecommendations()
        await model.loadHFRecent()
        await model.searchHF("qwen")
        XCTAssertEqual(model.hfRecentState, .unavailable)
        XCTAssertEqual(model.hfSearchState, .unavailable)
        XCTAssertNil(model.recommendationError)
        XCTAssertEqual(model.recommendation?.candidates.count, 3)
        XCTAssertNil(model.alert)
    }

    func test_hfSearch_trimsAndClearsOnEmptyQuery() async throws {
        let hf = FakeHFCatalog(results: [Self.hfEntry("a/Big-GGUF", verdict: nil), Self.hfEntry("b/Small-GGUF")])
        let model = makeModel(engine: FakeEngine(installed: []), rows: try Self.rows(3), hf: hf)
        await model.refreshRecommendations()
        await model.searchHF("  qwen 8b ")
        XCTAssertEqual(hf.queries, ["qwen 8b"])
        XCTAssertEqual(model.hfSearchState, .loaded)
        XCTAssertEqual(model.hfSearchResults.map(\.id), ["a/Big-GGUF", "b/Small-GGUF"])
        await model.searchHF("   ")
        XCTAssertEqual(hf.queries.count, 1)
        XCTAssertEqual(model.hfSearchState, .idle)
        XCTAssertTrue(model.hfSearchResults.isEmpty)
    }

    func test_downloadHFEntry_usesTheExistingPath() async throws {
        let engine = FakeEngine(installed: [])
        let model = makeModel(engine: engine, rows: try Self.rows(3))
        await model.refreshAll()
        let c = Self.hfEntry("bartowski/New-GGUF").candidate
        model.download(c)
        for _ in 0..<100 where !model.downloads.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        let served = try XCTUnwrap(model.settings.modelIDs.first { $0.value == c.id }?.key)
        XCTAssertEqual(model.installedName(for: c), served)
    }

    // MARK: - MLX

    func test_mlx_candidatesMapToMLXCommunity_missingOnesAreNotDownloaded() async throws {
        let repos = FakeMLXRepos(["mlx-community/M00-4bit": false, "mlx-community/M01-4bit": true])
        let sizes = FakeSizes()
        let engine = FakeEngine(id: .mlx, installed: [])
        let model = makeModel(engine: engine, rows: try Self.rows(3), sizes: sizes, mlxRepos: repos) { $0.activeEngine = .mlx }
        await model.refreshAll()
        await model.refreshRecommendations()
        let cs = try XCTUnwrap(model.recommendation?.candidates)
        XCTAssertEqual(model.mlxAvailability(cs[0]), .checking("mlx-community/M00-4bit"))

        await model.checkMLXRepo(cs[0])
        XCTAssertEqual(model.mlxAvailability(cs[0]), .missing("mlx-community/M00-4bit"))
        model.download(cs[0])
        XCTAssertTrue(model.downloads.isEmpty, "no download offered without an MLX conversion")

        await model.checkMLXRepo(cs[1])
        await model.checkMLXRepo(cs[1])
        XCTAssertEqual(repos.calls, 2, "a definite answer is not asked again")
        XCTAssertEqual(model.mlxAvailability(cs[1]), .available("mlx-community/M01-4bit"))
        model.download(cs[1])
        for _ in 0..<100 where !model.downloads.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.settings.modelIDs[cs[1].id], cs[1].id)
        XCTAssertEqual(sizes.calls, 0, "the GGUF manifest says nothing about an MLX download")

        // Hub unreachable: unknown, the download is still offered (the pull says if the repo is missing).
        await model.checkMLXRepo(cs[2])
        XCTAssertEqual(model.mlxAvailability(cs[2]), .unknown("mlx-community/M02-4bit"))
        model.download(cs[2])
        XCTAssertFalse(model.downloads.isEmpty)
    }

    func test_mlx_notAskedForOtherEngines() async throws {
        let repos = FakeMLXRepos()
        let model = makeModel(engine: FakeEngine(installed: []), rows: try Self.rows(1), mlxRepos: repos)
        await model.refreshRecommendations()
        let c = try XCTUnwrap(model.recommendation?.candidates.first)
        await model.checkMLXRepo(c)
        XCTAssertEqual(model.mlxAvailability(c), .notMLX)
        XCTAssertEqual(repos.calls, 0)
    }

    func test_download_refusesAModelThatDoesNotFit() async throws {
        let engine = FakeEngine(installed: [])
        let model = makeModel(engine: engine, rows: try Self.rows(3))
        await model.refreshAll()
        let big = Self.hfEntry("unsloth/Huge-72B-GGUF", verdict: nil).candidate
        XCTAssertFalse(big.fits)
        model.download(big)
        XCTAssertTrue(model.downloads.isEmpty)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(model.settings.defaultModel, "a too-big model never becomes the default")
        XCTAssertTrue(model.settings.modelIDs.isEmpty)
    }

    func test_memoryGuard_usesHFEstimate_thenTheOneSavedAtDownload() async throws {
        let entry = Self.hfEntry("bartowski/New-8B-GGUF", memoryGB: 10.4)
        let hf = FakeHFCatalog(results: [entry])
        let engine = FakeEngine(installed: [])
        let model = makeModel(engine: engine, rows: try Self.rows(3), hf: hf)
        await model.refreshAll()
        await model.refreshRecommendations()
        await model.searchHF("new")
        model.download(entry.candidate)
        for _ in 0..<100 where !model.downloads.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        let served = try XCTUnwrap(model.settings.modelIDs.first { $0.value == entry.id }?.key)
        XCTAssertEqual(model.requiredGB(for: served, engine: .ollama), 10.4, accuracy: 1e-9)
        XCTAssertEqual(model.wordsPerSecond(for: served)?.value ?? 0, 22 * 0.75, accuracy: 1e-9)
        await model.searchHF("")
        XCTAssertNil(model.knownCandidate(entry.id))
        XCTAssertEqual(model.requiredGB(for: served, engine: .ollama, fileSizeGB: 4.8), 10.4, accuracy: 1e-9,
                       "not the file size x 1.15 once the search is cleared")
        XCTAssertEqual(model.settings.estimatedMemoryGB[entry.id], 10.4)
    }

    func test_search_showsLlmfitRatedCandidateForAKnownRepo() async throws {
        let hf = FakeHFCatalog(results: [Self.hfEntry("UNSLOTH/M00-GGUF"), Self.hfEntry("b/Other-GGUF")])
        let model = makeModel(engine: FakeEngine(installed: []), rows: try Self.rows(3), hf: hf)
        await model.refreshRecommendations()
        await model.searchHF("m00")
        XCTAssertEqual(model.hfSearchResults.map(\.candidate.source), [.llmfit, .huggingface])
        XCTAssertEqual(model.hfSearchResults.first?.candidate.id, "Qwen/M00")
        XCTAssertEqual(model.hfSearchResults.first?.downloads, 10)
    }

    func test_searchBeforeLlmfit_saysItIsWaiting() async throws {
        let hf = FakeHFCatalog(results: [Self.hfEntry("b/Other-GGUF")])
        let model = makeModel(engine: FakeEngine(installed: []), rows: try Self.rows(3), hf: hf)
        await model.searchHF("qwen")
        XCTAssertEqual(model.hfSearchState, .waitingForLlmfit)
        XCTAssertTrue(hf.queries.isEmpty)
        XCTAssertFalse(model.catalogMayBeTruncated)
    }

    func test_searchBeforeLlmfit_runsOnceRecommendationsArrive() async throws {
        let hf = FakeHFCatalog(results: [Self.hfEntry("b/Other-GGUF")])
        let model = makeModel(engine: FakeEngine(installed: []), rows: try Self.rows(3), hf: hf)
        await model.searchHF("qwen")
        XCTAssertEqual(model.hfSearchState, .waitingForLlmfit)
        await model.refreshRecommendations()
        XCTAssertEqual(hf.queries, ["qwen"], "the waiting search ran once llmfit's rows arrived")
        XCTAssertEqual(model.hfSearchState, .loaded)
        XCTAssertEqual(model.hfSearchResults.map(\.candidate.id), ["b/Other-GGUF"])
        await model.refreshRecommendations()
        XCTAssertEqual(hf.queries, ["qwen"], "not run again by a later refresh")
    }

    func test_delete_forgetsTheSavedMemoryEstimate() async throws {
        let model = makeModel(engine: FakeEngine(installed: ["m-localia"])) {
            $0.modelIDs = ["m-localia": "Qwen/M00"]
            $0.estimatedMemoryGB = ["Qwen/M00": 5, "Qwen/M01": 6]
        }
        await model.refreshAll()
        await model.delete(try row(model, "m-localia"))
        XCTAssertNil(model.alert)
        XCTAssertNil(model.settings.modelIDs["m-localia"])
        XCTAssertEqual(model.settings.estimatedMemoryGB, ["Qwen/M01": 6])
    }

    func test_cancelledRecentLoad_keepsNothingAndReloadsNextTime() async throws {
        let hf = FakeHFCatalog(recent: [Self.hfEntry("b/New-GGUF")], delayNanos: 5_000_000_000)
        let model = makeModel(engine: FakeEngine(installed: []), rows: try Self.rows(3), hf: hf)
        await model.refreshRecommendations()
        let load = Task { await model.loadHFRecent() }
        for _ in 0..<200 where model.hfRecentState != .loading { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(model.hfRecentState, .loading)
        load.cancel()
        await load.value
        XCTAssertEqual(model.hfRecentState, .idle, "not 'unavailable offline' after a tab switch")
        XCTAssertTrue(model.hfRecent.isEmpty)
    }

    /// A stopped engine is not "nothing installed": onboarding does not come back.
    func test_engineDown_doesNotTriggerOnboarding() async throws {
        let down = makeModel(engine: FakeEngine(installed: ["m1"], failInstalled: true))
        down.finishOnboarding()
        await down.refreshAll()
        XCTAssertFalse(down.needsOnboarding)

        let empty = makeModel(engine: FakeEngine(installed: []))
        await empty.refreshAll()
        XCTAssertTrue(empty.needsOnboarding, "engine up with no model: onboarding")
    }

    /// A failure after Localia loaded the model (config isolation) unloads it again.
    func test_failureAfterLoad_unloadsTheModel() async throws {
        let engine = FakeEngine(installed: ["m1"])
        let terminal = FakeTerminal()
        let blocker = base.appendingPathComponent("not-a-dir")
        try "x".write(to: blocker, atomically: true, encoding: .utf8)
        let model = makeModel(engine: engine, terminal: terminal, claudeConfigDir: blocker.appendingPathComponent("cfg"))
        await model.setLocalMode(true)
        await model.launch(folder: try folder())
        XCTAssertNotNil(model.alert)
        XCTAssertTrue(terminal.opened.isEmpty)
        let loads = await engine.loads
        let unloads = await engine.unloads
        XCTAssertEqual(loads, ["m1"])
        XCTAssertEqual(unloads, ["m1"])
    }

    // MARK: Final review

    /// I1: llama.cpp serves one model. A launch on another model while a session runs is refused, so the
    /// running session's server is never killed, and its end never unloads anything but its own model.
    func test_llama_secondModelWhileSessionRuns_isRefused() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"])
        let terminal = FakeTerminal()
        let model = makeModel(engine: llama, terminal: terminal) { $0.defaultModel = "X"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.setLocalMode(true)
        await model.launch(folder: try folder())   // session A on X
        XCTAssertNil(model.alert)
        // Selecting Y is already refused (see test_setDefault_refusedDuringLlamaSession); force it to reach
        // the launch-time guard as well.
        await model.setDefault(try XCTUnwrap(model.installed.first { $0.name == "Y" }))
        XCTAssertEqual(model.alert?.title, String(localized: "\(AppModel.engineName(.llamaCpp)) is busy"))
        model.alert = nil
        model.settings.defaultModel = "Y"
        model.settings.lastModel = "Y"
        await model.launch(folder: try folder())   // B on Y: refused
        XCTAssertNotNil(model.alert)
        XCTAssertEqual(terminal.opened.count, 1)
        var loads = await llama.loads, unloads = await llama.unloads
        XCTAssertEqual(loads, ["X"])
        XCTAssertEqual(unloads, [])
        let inUse = await model.modelsInUse()
        XCTAssertEqual(inUse, [ModelKey(engine: .llamaCpp, model: "X")])

        // A ends: only X is unloaded; Y was never touched.
        try "0\n".write(to: terminal.opened[0].url.deletingPathExtension().appendingPathExtension("done"),
                        atomically: true, encoding: .utf8)
        await model.pollSessions()
        loads = await llama.loads; unloads = await llama.unloads
        XCTAssertEqual(loads, ["X"])
        XCTAssertEqual(unloads, ["X"])
    }

    /// I1: a load that replaces Localia's model drops the replaced key, so nothing later "unloads" it
    /// (on llama.cpp that would stop the server now serving the new model).
    func test_llama_replacedModel_isForgotten() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"])
        let terminal = FakeTerminal()
        let model = makeModel(engine: llama, terminal: terminal) { $0.defaultModel = "Y"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.measureSpeed(try XCTUnwrap(model.installed.first { $0.name == "X" }))   // Localia loads X
        await model.setLocalMode(true)
        await model.launch(folder: try folder())   // Y replaces X
        XCTAssertNil(model.alert)
        try "0\n".write(to: terminal.opened[0].url.deletingPathExtension().appendingPathExtension("done"),
                        atomically: true, encoding: .utf8)
        await model.pollSessions()
        await model.freeMemory()
        let loads = await llama.loads, unloads = await llama.unloads
        XCTAssertEqual(loads, ["X", "Y"])
        XCTAssertEqual(unloads, ["Y"], "X was replaced: it must not be unloaded again")
    }

    /// I1: no speed measurement while a session uses the engine.
    func test_measureSpeed_refusedWhileASessionUsesTheEngine() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"])
        let meter = FakeSpeedMeter()
        let model = makeModel(engine: llama, meter: meter) { $0.defaultModel = "X"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.setLocalMode(true)
        await model.launch(folder: try folder())
        XCTAssertEqual(meter.calls, 1)
        await model.measureSpeed(try XCTUnwrap(model.installed.first { $0.name == "Y" }))
        XCTAssertNotNil(model.alert)
        XCTAssertEqual(meter.calls, 1)
        let loads = await llama.loads
        XCTAssertEqual(loads, ["X"])
    }

    /// I1: a launch whose llama.cpp load is still in flight is not yet a tracked session, but it already
    /// owns the server: a measurement on another model must wait for it.
    func test_llama_measureWhileALaunchIsLoading_isRefused() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"])
        let model = makeModel(engine: llama) { $0.defaultModel = "X"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.setLocalMode(true)
        let rowY = try XCTUnwrap(model.installed.first { $0.name == "Y" })
        await llama.holdLoads()
        let f = try folder()
        let launch = Task { await model.launch(folder: f) }
        for _ in 0..<300 where await llama.loads.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        var loads = await llama.loads
        XCTAssertEqual(loads, ["X"])
        // Run it beside the launch: unfixed, its own load(Y) would be held by the gate too.
        let measure = Task { await model.measureSpeed(rowY) }
        for _ in 0..<50 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotNil(model.alert)
        await llama.releaseLoads()
        await launch.value
        await measure.value
        loads = await llama.loads
        XCTAssertEqual(loads, ["X"], "Y never replaced the server of the launch in flight")
    }

    // MARK: Pass 2

    private func waitFor(_ cond: () async -> Bool) async throws {
        for _ in 0..<300 where !(await cond()) { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    /// N1: Free Memory never stops the llama-server a launch is still loading.
    func test_freeMemory_leavesAnInFlightLaunchAlone() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X"])
        let terminal = FakeTerminal()
        let model = makeModel(engine: llama, terminal: terminal) { $0.defaultModel = "X"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.setLocalMode(true)
        await llama.holdLoads()
        let f = try folder()
        let launch = Task { await model.launch(folder: f) }
        try await waitFor { await !llama.loads.isEmpty }
        await model.freeMemory()
        let stops = await llama.stopCount, unloads = await llama.unloads
        XCTAssertEqual(stops, 0)
        XCTAssertEqual(unloads, [])
        await llama.releaseLoads()
        await launch.value
        XCTAssertNil(model.alert)
        XCTAssertEqual(terminal.opened.count, 1)
    }

    /// N2: session A ends while launch B on the same model is still starting: the model stays loaded.
    func test_sessionEnd_doesNotUnloadAModelALaunchIsStartingOn() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X"])
        let terminal = FakeTerminal()
        let model = makeModel(engine: llama, terminal: terminal) { $0.defaultModel = "X"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.setLocalMode(true)
        let f = try folder()
        await model.launch(folder: f)   // A on X, loaded by Localia
        await llama.holdStarts()
        let starts = await llama.startCount
        let launchB = Task { await model.launch(folder: f) }
        try await waitFor { await llama.startCount > starts }
        try "0\n".write(to: terminal.opened[0].url.deletingPathExtension().appendingPathExtension("done"),
                        atomically: true, encoding: .utf8)
        await model.pollSessions()
        var unloads = await llama.unloads
        XCTAssertEqual(unloads, [], "B is about to use X")
        await llama.releaseStarts()
        await launchB.value
        XCTAssertEqual(terminal.opened.count, 2)
        try "0\n".write(to: terminal.opened[1].url.deletingPathExtension().appendingPathExtension("done"),
                        atomically: true, encoding: .utf8)
        await model.pollSessions()
        unloads = await llama.unloads
        XCTAssertEqual(unloads, ["X"], "the last user gone, Localia's model is unloaded")
    }

    /// N3: while the shim's load of X runs, a Localia launch on another llama.cpp model is refused.
    func test_launchOnAnotherModel_refusedWhileTheShimLoads() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"])
        let terminal = FakeTerminal()
        let model = makeModel(engine: llama, terminal: terminal) { $0.lastModel = "X"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.setLocalMode(true)
        await llama.holdLoads()
        let start = Task { await model.handleStart(model: "X") }
        try await waitFor { await !llama.loads.isEmpty }
        model.settings.lastModel = "Y"
        let f = try folder()
        let launch = Task { await model.launch(folder: f) }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNotNil(model.alert)
        await llama.releaseLoads()
        await start.value
        await launch.value
        let loads = await llama.loads
        XCTAssertEqual(loads, ["X"])
        XCTAssertTrue(terminal.opened.isEmpty)
    }

    /// I2: heavy apps alone do not block the shim's headless start; only a real memory shortfall does.
    func test_startURL_heavyAppsAlone_stillLoads() async throws {
        let engine = FakeEngine(installed: ["m1"])
        let model = makeModel(engine: engine, heavyApps: ["Microsoft Teams"]) { $0.lastModel = "m1" }
        await model.handleStart(model: "m1")
        let loads = await engine.loads
        XCTAssertEqual(loads, ["m1"])
    }

    /// M2: a model loaded for the shell shim is not a session's: a Localia session on it does not unload
    /// it at its end. Free Memory still does.
    func test_startURLModel_isNotUnloadedBySessionEnd() async throws {
        let engine = FakeEngine(installed: ["m1"])
        let terminal = FakeTerminal()
        let model = makeModel(engine: engine, terminal: terminal) { $0.lastModel = "m1" }
        await model.handleStart(model: "m1")
        await model.setLocalMode(true)
        await model.launch(folder: try folder())
        try "0\n".write(to: terminal.opened[0].url.deletingPathExtension().appendingPathExtension("done"),
                        atomically: true, encoding: .utf8)
        await model.pollSessions()
        var unloads = await engine.unloads
        XCTAssertEqual(unloads, [])
        await model.freeMemory()
        unloads = await engine.unloads
        XCTAssertEqual(unloads, ["m1"])
    }

    /// M2: quitting while a Localia session runs neither unloads its model nor stops its engine.
    func test_shutdown_leavesLiveSessionsAlone() async throws {
        let engine = FakeEngine(installed: ["m1"])
        let model = makeModel(engine: engine)
        await model.setLocalMode(true)
        await model.launch(folder: try folder())
        await model.shutdown()
        let unloads = await engine.unloads, stops = await engine.stopCount
        XCTAssertEqual(unloads, [])
        XCTAssertEqual(stops, 0)
    }

    /// M3: chat picks a model installed on the active engine, not the other engine's default.
    func test_chatModel_isInstalledOnTheActiveEngine() async throws {
        let ollama = FakeEngine(installed: ["m1"])
        let llama = FakeEngine(id: .llamaCpp, installed: ["g1"])
        let model = makeModel(engine: ollama, others: [llama]) { $0.defaultModel = "m1"; $0.lastModel = "m1" }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        XCTAssertEqual(model.chatModel(for: .llamaCpp), "g1")
        XCTAssertEqual(model.chatModel(for: .ollama), "m1")
    }

    /// M9: Free Memory stops Localia's llama-server (even one recorded before a restart) unless a session uses it.
    func test_freeMemory_stopsOwnLlamaServerWhenIdle() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X"])
        let terminal = FakeTerminal()
        let model = makeModel(engine: llama, terminal: terminal) { $0.defaultModel = "X"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.freeMemory()
        var stops = await llama.stopCount
        XCTAssertEqual(stops, 1)
        await model.setLocalMode(true)
        await model.launch(folder: try folder())
        await model.freeMemory()
        stops = await llama.stopCount
        XCTAssertEqual(stops, 1, "a live session keeps its server")
    }

    /// I3: one action takes Localia out of the shell: local mode off, state off, rc blocks removed.
    func test_removeFromShell_turnsOffAndUninstalls() async throws {
        let shim = FakeShim()
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), shim: shim) { $0.localModeScope = .everyClaude }
        await model.setLocalMode(true)
        await model.removeFromShell()
        XCTAssertNil(model.alert)
        XCTAssertFalse(model.isLocalModeOn)
        XCTAssertEqual(model.controller.scope, .localiaOnly)
        XCTAssertEqual(shim.uninstalls, 1)
        XCTAssertEqual(shim.states.last, false)
    }

    /// Spec 6.4: no cloud login and local mode off: the cloud launch still runs, with a note that offers local mode.
    func test_cloudLaunchWithoutLogin_offersLocalMode() async throws {
        let terminal = FakeTerminal()
        let model = makeModel(engine: FakeEngine(installed: ["m1"]), terminal: terminal, cloudLogin: false)
        await model.launch(folder: try folder())
        XCTAssertEqual(terminal.opened.count, 1, "non-blocking: the cloud session still opens")
        let alert = try XCTUnwrap(model.alert)
        let action = try XCTUnwrap(alert.action)
        await action.run()
        XCTAssertTrue(model.isLocalModeOn)
    }

    // MARK: Model selection (panel rows, Models window "Set as Default")

    private func row(_ model: AppModel, _ name: String) throws -> InstalledRow {
        try XCTUnwrap(model.installed.first { $0.name == name }, "\(name) is listed")
    }

    /// Selecting another installed model makes it the launch model right away, without loading it.
    func test_setDefault_updatesLaunchModel() async throws {
        let engine = FakeEngine(installed: ["m1", "m2"])
        let model = makeModel(engine: engine) { $0.lastModel = "m1" }
        await model.refreshAll()
        await model.setLocalMode(true)
        XCTAssertEqual(model.launchModel, "m1")
        XCTAssertEqual(model.selectedModel, "m1")
        await model.setDefault(try row(model, "m2"))
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.launchModel, "m2")
        XCTAssertEqual(model.selectedModel, "m2")
        XCTAssertTrue(model.isSelected(try row(model, "m2")))
        XCTAssertFalse(model.isSelected(try row(model, "m1")))
        XCTAssertNil(model.selectingModel)
        let loads = await engine.loads
        XCTAssertEqual(loads, [], "selecting a model does not load it")
    }

    /// A model on the other engine switches the active engine too.
    func test_setDefault_onOtherEngine_switchesEngine() async throws {
        let ollama = FakeEngine(installed: ["m1"])
        let llama = FakeEngine(id: .llamaCpp, installed: ["g1"])
        let model = makeModel(engine: ollama, others: [llama]) { $0.lastModel = "m1" }
        await model.refreshAll()
        await model.setLocalMode(true)
        XCTAssertEqual(model.launchModel, "m1")
        await model.setDefault(try row(model, "g1"))
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.settings.activeEngine, .llamaCpp)
        XCTAssertEqual(model.launchModel, "g1")
        XCTAssertEqual(model.selectedModel, "g1")
    }

    /// llama.cpp serves one model: while a session uses one, selecting another llama.cpp model is refused.
    func test_setDefault_refusedDuringLlamaSession() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"])
        let model = makeModel(engine: llama) { $0.defaultModel = "X"; $0.lastModel = "X"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.setLocalMode(true)
        await model.launch(folder: try folder())
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.runningSessions.map(\.model), ["X"])

        await model.setDefault(try row(model, "Y"))
        XCTAssertEqual(model.alert?.title, String(localized: "\(AppModel.engineName(.llamaCpp)) is busy"))
        XCTAssertEqual(model.settings.defaultModel, "X")
        XCTAssertEqual(model.settings.lastModel, "X")
        XCTAssertEqual(model.launchModel, "X")
        XCTAssertNil(model.selectingModel)
    }

    /// "Start llama.cpp" in the panel: llama-server serves one model, so starting it loads the selected one.
    func test_startEngine_llama_loadsSelectedModel() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"])
        let model = makeModel(engine: llama) { $0.defaultModel = "Y"; $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.startEngine()
        XCTAssertNil(model.alert)
        let loads = await llama.loads
        XCTAssertEqual(loads, ["Y"])
        XCTAssertNil(model.busyMessage)
    }

    func test_startEngine_llama_withoutModel_explains() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: [])
        let model = makeModel(engine: llama) { $0.activeEngine = .llamaCpp }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.startEngine()
        XCTAssertEqual(model.alert?.title, String(localized: "No \(AppModel.engineName(.llamaCpp)) model"))
        let loads = await llama.loads
        XCTAssertEqual(loads, [])
    }

    // MARK: Model-first selection

    /// The same llmfit candidate on Ollama and llama.cpp: two engines, one model to pick.
    private func twoEngineModel(active: EngineID = .ollama, ollamaInstalled: [String] = ["q-localia"],
                                llamaInstalled: [String] = ["q-gguf"], ollamaForeign: Bool = false,
                                configure: @escaping (SettingsStore) -> Void = { _ in })
    -> (AppModel, FakeEngine, FakeEngine) {
        let ollama = FakeEngine(installed: ollamaInstalled, foreign: ollamaForeign)
        let llama = FakeEngine(id: .llamaCpp, installed: llamaInstalled)
        let model = makeModel(engine: ollama, others: [llama]) {
            $0.activeEngine = active
            $0.modelIDs = ["q-localia": "Qwen/Qwen3-8B", "q-gguf": "Qwen/Qwen3-8B"]
            configure($0)
        }
        return (model, ollama, llama)
    }

    func test_modelChoices_mergesSameModelAcrossEngines() async throws {
        let (model, _, _) = twoEngineModel(ollamaInstalled: ["q-localia", "plain"])
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        let choices = model.modelChoices
        XCTAssertEqual(choices.count, 2)
        let q = try XCTUnwrap(choices.first { $0.key == "id:Qwen/Qwen3-8B" })
        XCTAssertEqual(q.engines, [.llamaCpp, .ollama])
        XCTAssertEqual(q.displayName, model.friendlyName(for: "q-gguf"))
        let plain = try XCTUnwrap(choices.first { $0.entries.map(\.name) == ["plain"] })
        XCTAssertFalse(plain.hasCandidateID, "a served name without a candidate id groups by friendly name")
        XCTAssertEqual(model.activeChoice?.key, q.key, "the selected Ollama model belongs to the merged choice")
    }

    /// Running state never decides: llama.cpp comes first even while only Ollama runs, and it is started.
    func test_choose_startsPriorityEngine_evenWhenOllamaRuns() async throws {
        let (model, ollama, llama) = twoEngineModel { $0.lastModel = "q-localia" }
        try await ollama.startServing()
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        XCTAssertTrue(model.activeServing)
        await model.choose(try XCTUnwrap(model.modelChoices.first))
        XCTAssertEqual(model.settings.activeEngine, .llamaCpp)
        XCTAssertEqual(model.settings.defaultModel, "q-gguf")
        let starts = await llama.startCount
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(model.activeChoice?.key, "id:Qwen/Qwen3-8B")
    }

    // MARK: External Ollama offer

    /// llama.cpp is active on the model; Ollama.app (not started by Localia) holds a copy.
    private func offerModel(foreign: Bool = true, advanced: Bool = true, ollamaInstalled: [String] = ["q-localia"],
                            disabled: Set<EngineID> = []) async -> (AppModel, FakeEngine) {
        let (model, ollama, _) = twoEngineModel(active: .llamaCpp, ollamaInstalled: ollamaInstalled, ollamaForeign: foreign) {
            $0.advancedMode = advanced
            $0.lastModel = "q-gguf"; $0.defaultModel = "q-gguf"
            $0.disabledEngines = disabled
        }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        return (model, ollama)
    }

    func test_externalOffer_shownWhenForeignOllamaServesTheActiveModel() async throws {
        let (model, _) = await offerModel()
        let choice = try XCTUnwrap(model.activeChoice)
        XCTAssertEqual(model.externalEngineOffer, ExternalEngineOffer(engine: .ollama, choice: choice))
    }

    func test_externalOffer_absentInSimpleMode() async throws {
        let (model, _) = await offerModel(advanced: false)
        XCTAssertNil(model.externalEngineOffer)
    }

    func test_externalOffer_absentWhenModelHasNoOllamaCopy() async throws {
        let (model, _) = await offerModel(ollamaInstalled: ["other"])
        XCTAssertNotNil(model.activeChoice)
        XCTAssertNil(model.externalEngineOffer)
    }

    func test_externalOffer_absentWhenOllamaDisabled() async throws {
        let (model, _) = await offerModel(disabled: [.ollama])
        XCTAssertNil(model.externalEngineOffer)
    }

    /// Ollama answers but it is Localia's own server (live handle or pid record from a previous run).
    func test_externalOffer_absentForOwnServerRecord() async throws {
        let (model, ollama) = await offerModel(foreign: false)
        try await ollama.startServing()
        await model.refreshStatus()
        XCTAssertNil(model.externalEngineOffer)
    }

    func test_acceptExternalOffer_setsOverrideAndServesOnOllama() async throws {
        let (model, ollama) = await offerModel()
        let choice = try XCTUnwrap(model.externalEngineOffer?.choice)
        await model.acceptExternalEngineOffer()
        XCTAssertEqual(model.settings.engineOverrides[choice.key], .ollama)
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertEqual(model.settings.defaultModel, "q-localia")
        let starts = await ollama.startCount
        XCTAssertEqual(starts, 0, "the user's server is used, not started")
        XCTAssertNil(model.externalEngineOffer)
    }

    func test_dismissExternalOffer_staysHiddenUntilRelaunch() async throws {
        let (model, _) = await offerModel()
        XCTAssertNotNil(model.externalEngineOffer)
        model.dismissExternalEngineOffer()
        XCTAssertNil(model.externalEngineOffer)
        await model.refreshStatus()
        XCTAssertNil(model.externalEngineOffer, "a status poll does not bring it back")
        XCTAssertNil(model.settings.engineOverrides[try XCTUnwrap(model.activeChoice).key], "dismissing changes nothing")
    }

    func test_choose_withOverride_usesOverrideEngine() async throws {
        let (model, _, llama) = twoEngineModel {
            $0.activeEngine = .llamaCpp
            $0.engineOverrides = ["id:Qwen/Qwen3-8B": .ollama]
        }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        let choice = try XCTUnwrap(model.modelChoices.first)
        await model.choose(choice)
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertEqual(model.settings.defaultModel, "q-localia")
        // Back to Automatic: the priority engine again.
        await model.setOverride(nil, for: choice)
        XCTAssertNil(model.settings.engineOverrides[choice.key])
        XCTAssertEqual(model.settings.activeEngine, .llamaCpp)
        XCTAssertEqual(model.settings.defaultModel, "q-gguf")
        // And forced again through setOverride.
        await model.setOverride(.ollama, for: choice)
        XCTAssertEqual(model.settings.engineOverrides[choice.key], .ollama)
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        let starts = await llama.startCount
        XCTAssertEqual(starts, 1)
    }

    func test_disableActiveEngine_reresolvesToNextEngine_andSetsNotice() async throws {
        let (model, ollama, _) = twoEngineModel(active: .llamaCpp) { $0.lastModel = "q-gguf"; $0.defaultModel = "q-gguf" }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        XCTAssertNil(model.modelNotice)
        await model.setEngine(.llamaCpp, enabled: false)
        XCTAssertEqual(model.settings.disabledEngines, [.llamaCpp])
        XCTAssertEqual(model.enabledEngines, [.ollama])
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertEqual(model.settings.defaultModel, "q-localia")
        let name = model.friendlyName(for: "q-localia")
        XCTAssertEqual(model.modelNotice, String(localized: "\(AppModel.engineName(.llamaCpp)) is no longer used: \(name) now runs on \(AppModel.engineName(.ollama))."))
        let starts = await ollama.startCount
        XCTAssertEqual(starts, 1, "the model's new engine is started")
        XCTAssertEqual(model.modelChoices.flatMap(\.engines), [.ollama])
    }

    /// The model left on llama.cpp is busy: the move goes through setDefault's check and is refused, and the
    /// engine the person tried to switch off stays on (it would otherwise stay active while unchecked).
    func test_disableActiveEngine_respectsLlamaBusyCheck() async throws {
        let (model, _, _) = twoEngineModel(active: .llamaCpp, ollamaInstalled: ["m-localia"],
                                           llamaInstalled: ["X", "m-gguf"]) {
            $0.defaultModel = "X"; $0.lastModel = "X"
            $0.modelIDs = ["X": "org/X", "m-gguf": "org/M", "m-localia": "org/M"]
            $0.engineOverrides = ["id:org/M": .ollama, "id:org/X": .llamaCpp]
        }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.setLocalMode(true)
        await model.launch(folder: try folder())   // a session holds llama.cpp on X
        XCTAssertNil(model.alert)
        await model.setDefault(try row(model, "m-localia"))
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.settings.activeEngine, .ollama)

        await model.setEngine(.ollama, enabled: false)
        XCTAssertEqual(model.alert?.title, String(localized: "\(AppModel.engineName(.llamaCpp)) is busy"))
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertEqual(model.settings.defaultModel, "m-localia")
        XCTAssertEqual(model.settings.disabledEngines, [], "the refused switch-off is undone")
        XCTAssertEqual(model.settings.engineOverrides["id:org/M"], .ollama, "and so is its voided override")
        XCTAssertNil(model.modelNotice)
    }

    func test_cannotDisableLastEnabledEngine() async throws {
        let (model, _, _) = twoEngineModel { $0.lastModel = "q-localia" }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        await model.setEngine(.ollama, enabled: false)
        XCTAssertEqual(model.enabledEngines, [.llamaCpp])
        await model.setEngine(.llamaCpp, enabled: false)
        XCTAssertEqual(model.enabledEngines, [.llamaCpp], "the last engine stays on")
        XCTAssertEqual(model.settings.disabledEngines, [.ollama])
        XCTAssertEqual(model.settings.activeEngine, .llamaCpp)
    }

    func test_routingConfig_equivalentsFollowPriority_andSkipDisabled() async throws {
        let ollama = FakeEngine(installed: ["q-localia"])
        let llama = FakeEngine(id: .llamaCpp, installed: ["q-gguf"])
        let mlx = FakeEngine(id: .mlx, installed: ["q-mlx"])
        let model = makeModel(engine: ollama, others: [mlx, llama]) {
            $0.activeEngine = .ollama
            $0.lastModel = "q-localia"
            $0.modelIDs = ["q-localia": "org/Q", "q-gguf": "org/Q", "q-mlx": "org/Q"]
            $0.disabledEngines = [.mlx]
        }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        var routing = await model.routingConfig()
        XCTAssertEqual(routing.active?.engine, .ollama)
        XCTAssertEqual(routing.equivalents.map(\.engine), [.llamaCpp])
        model.settings.setEngine(.mlx, enabled: true)
        routing = await model.routingConfig()
        XCTAssertEqual(routing.equivalents.map(\.engine), [.llamaCpp, .mlx])
        XCTAssertEqual(routing.equivalents.map(\.model), ["q-gguf", "q-mlx"])
    }

    /// Update to model-first: Vincent's Ollama model also on llama.cpp moves there once, with a notice.
    func test_updateReresolution_movesOllamaToLlama_once() async throws {
        let (model, _, llama) = twoEngineModel { $0.lastModel = "q-localia"; $0.defaultModel = "q-localia" }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        XCTAssertFalse(model.settings.modelFirstMigrated)
        await model.migrateToModelFirst()
        XCTAssertEqual(model.settings.activeEngine, .llamaCpp)
        XCTAssertEqual(model.settings.defaultModel, "q-gguf")
        XCTAssertEqual(model.modelNotice, String(localized: "Localia now uses \(AppModel.engineName(.llamaCpp)), which it manages itself. \(AppModel.engineName(.ollama)) stays as a backup."))
        XCTAssertTrue(model.settings.modelFirstMigrated)
        var starts = await llama.startCount
        XCTAssertEqual(starts, 1)

        // The person goes back to Ollama by hand: a second run changes nothing.
        model.modelNotice = nil
        await model.setDefault(try row(model, "q-localia"))
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        await model.migrateToModelFirst()
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertNil(model.modelNotice)
        starts = await llama.startCount
        XCTAssertEqual(starts, 1)
    }

    /// No model chosen yet (no default, no last model): nothing moves and nothing is said, even though
    /// models are installed on both engines.
    func test_updateReresolution_noModel_noNotice() async throws {
        let (model, ollama, llama) = twoEngineModel()
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        XCTAssertNotNil(model.activeChoice, "a model is installed on the active engine")
        await model.migrateToModelFirst()
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertNil(model.modelNotice)
        XCTAssertNil(model.settings.defaultModel)
        XCTAssertTrue(model.settings.modelFirstMigrated)
        let starts = (await ollama.startCount, await llama.startCount)
        XCTAssertEqual(starts.0 + starts.1, 0)
    }

    /// One row per choice, the row of the engine the choice resolves to.
    func test_simpleModelChoices_followModelChoices() async throws {
        let (model, _, _) = twoEngineModel(ollamaInstalled: ["q-localia", "plain"]) { $0.lastModel = "q-localia" }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        let rows = model.simpleModelChoices
        XCTAssertEqual(rows.count, model.modelChoices.count)
        XCTAssertEqual(Set(rows.map { "\($0.engine.rawValue)/\($0.name)" }),
                       ["\(EngineID.llamaCpp.rawValue)/q-gguf", "\(EngineID.ollama.rawValue)/plain"])
        XCTAssertEqual(rows.map { model.friendlyName(for: $0.name) }, model.modelChoices.map(\.displayName))
    }

    /// Two quick toggles in Settings: the second waits for nothing and is ignored while the first moves the
    /// model, so the two cannot interleave and switch every engine off.
    func test_setEngine_quickSecondToggle_isIgnoredWhileTheFirstRuns() async throws {
        let (model, _, _) = twoEngineModel(active: .llamaCpp) { $0.lastModel = "q-gguf"; $0.defaultModel = "q-gguf" }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        XCTAssertEqual(model.enabledEngines, [.llamaCpp, .ollama])
        async let first: Void = model.setEngine(.llamaCpp, enabled: false)
        async let second: Void = model.setEngine(.ollama, enabled: false)
        _ = await (first, second)
        // Either toggle may start first: whichever runs disables its engine, the other is ignored.
        XCTAssertEqual(model.enabledEngines.count, 1, "exactly one engine was switched off: \(model.enabledEngines)")
        XCTAssertTrue(model.enabledEngines == [.llamaCpp] || model.enabledEngines == [.ollama],
                      "\(model.enabledEngines)")
        XCTAssertFalse(model.switchingEngines)
    }

    /// Simple mode's single Delete removes every copy Localia downloaded, and leaves the others.
    func test_deleteModel_removesEveryDeletableCopy() async throws {
        let (model, ollama, llama) = twoEngineModel(ollamaInstalled: ["q-localia", "plain"])
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        let choice = try XCTUnwrap(model.modelChoices.first { $0.key == "id:Qwen/Qwen3-8B" })
        let rows = choice.entries.compactMap { e in model.installed.first { $0.engine == e.engine && $0.name == e.name } }
        XCTAssertEqual(rows.count, 2)
        await model.deleteModel(rows)
        let gone = (await ollama.deleted, await llama.deleted)
        XCTAssertEqual(gone.0, ["q-localia"])
        XCTAssertEqual(gone.1, ["q-gguf"])
        XCTAssertNil(model.modelChoices.first { $0.key == "id:Qwen/Qwen3-8B" })
        XCTAssertNotNil(model.modelChoices.first { $0.entries.map(\.name) == ["plain"] })
    }

    /// Simple mode's Delete carries on past an alert that was already on screen before the call.
    func test_deleteModel_continuesWhenAnAlertWasAlreadyShown() async throws {
        let (model, ollama, llama) = twoEngineModel(ollamaInstalled: ["q-localia", "plain"])
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        let choice = try XCTUnwrap(model.modelChoices.first { $0.key == "id:Qwen/Qwen3-8B" })
        let rows = choice.entries.compactMap { e in model.installed.first { $0.engine == e.engine && $0.name == e.name } }
        XCTAssertEqual(rows.count, 2)
        model.alert = AppAlert(title: "Earlier", message: "Something else")
        await model.deleteModel(rows)
        let gone = (await ollama.deleted, await llama.deleted)
        XCTAssertEqual(gone.0, ["q-localia"])
        XCTAssertEqual(gone.1, ["q-gguf"])
    }

    /// The first copy cannot be deleted: the other copy is kept and the alert is that failure's.
    func test_deleteModel_stopsAtTheFirstFailure() async throws {
        let (model, ollama, llama) = twoEngineModel(ollamaInstalled: ["q-localia", "plain"])
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        let choice = try XCTUnwrap(model.modelChoices.first { $0.key == "id:Qwen/Qwen3-8B" })
        var rows = choice.entries.compactMap { e in model.installed.first { $0.engine == e.engine && $0.name == e.name } }
        rows.sort { $0.name > $1.name }   // q-localia first
        await ollama.failDelete("q-localia")
        model.alert = AppAlert(title: "Earlier", message: "Something else")
        await model.deleteModel(rows)
        let gone = (await ollama.deleted, await llama.deleted)
        XCTAssertEqual(gone.0, [])
        XCTAssertEqual(gone.1, [], "the second copy is kept")
        XCTAssertEqual(model.alert?.title, String(localized: "Could not delete the model"))
    }

    /// Simple mode never names an engine while a speed measurement starts it.
    func test_measureSpeed_simpleMode_busyMessageHasNoEngineName() async throws {
        let engine = FakeEngine(id: .llamaCpp, installed: ["X"])
        let model = makeModel(engine: engine) { $0.activeEngine = .llamaCpp; $0.advancedMode = false }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        let row = try XCTUnwrap(model.installed.first { $0.name == "X" })
        await engine.holdStarts()
        let task = Task { await model.measureSpeed(row) }
        for _ in 0..<300 where await engine.startCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        let msg = try XCTUnwrap(model.busyMessage)
        XCTAssertEqual(msg, String(localized: "Getting the model ready…"))
        for raw in ["Ollama", "llama.cpp", "MLX"] { XCTAssertFalse(msg.contains(raw), msg) }
        await engine.releaseStarts()
        await task.value
    }

    /// While an engine starts, simple mode's status never names an engine (start button and launch paths).
    private func assertSimpleStartMessage(_ run: @escaping (AppModel) async throws -> Void,
                                          file: StaticString = #filePath, line: UInt = #line) async throws {
        let engine = FakeEngine(id: .llamaCpp, installed: ["X"])
        let model = makeModel(engine: engine) { $0.defaultModel = "X"; $0.activeEngine = .llamaCpp; $0.advancedMode = false }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await engine.holdStarts()
        let task = Task { try await run(model) }
        for _ in 0..<300 where await engine.startCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        let msg = try XCTUnwrap(model.busyMessage, file: file, line: line)
        XCTAssertEqual(msg, String(localized: "Getting the model ready…"), file: file, line: line)
        for raw in ["Ollama", "llama.cpp", "MLX"] { XCTAssertFalse(msg.contains(raw), msg, file: file, line: line) }
        await engine.releaseStarts()
        try await task.value
    }

    func test_startEngine_simpleMode_busyMessageHasNoEngineName() async throws {
        try await assertSimpleStartMessage { await $0.startEngine() }
    }

    func test_launch_simpleMode_busyMessageHasNoEngineName() async throws {
        let f = try folder()
        try await assertSimpleStartMessage { model in
            await model.setLocalMode(true)
            await model.launch(folder: f)
        }
    }

    /// Advanced mode keeps naming the engine.
    func test_measureSpeed_advancedMode_busyMessageNamesTheEngine() async throws {
        let engine = FakeEngine(id: .llamaCpp, installed: ["X"])
        let model = makeModel(engine: engine) { $0.activeEngine = .llamaCpp; $0.advancedMode = true }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        let row = try XCTUnwrap(model.installed.first { $0.name == "X" })
        await engine.holdStarts()
        let task = Task { await model.measureSpeed(row) }
        for _ in 0..<300 where await engine.startCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.busyMessage, String(localized: "Starting \(AppModel.engineName(.llamaCpp))…"))
        await engine.releaseStarts()
        await task.value
    }

    /// Simple mode's chooser goes through `choose`: a click on a model whose engine (llama.cpp) is stopped
    /// starts it, so a near-novice never lands on a stopped engine.
    func test_simpleChooser_click_startsTheResolvedEngine() async throws {
        let (model, ollama, llama) = twoEngineModel(ollamaInstalled: ["q-localia", "plain"]) { $0.lastModel = "plain" }
        try await ollama.startServing()
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        let row = try XCTUnwrap(model.simpleModelChoices.first { $0.name == "q-gguf" })
        await model.chooseSimple(row)
        XCTAssertEqual(model.settings.activeEngine, .llamaCpp)
        XCTAssertEqual(model.settings.defaultModel, "q-gguf")
        let starts = await llama.startCount
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(model.isChosen(row))
    }

    /// The check follows the active model's group, even when it runs on another copy than the row shown.
    func test_simpleChooser_checksTheActiveGroup_onAnotherCopy() async throws {
        let (model, _, _) = twoEngineModel(ollamaInstalled: ["q-localia", "plain"]) { $0.lastModel = "q-localia" }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        let row = try XCTUnwrap(model.simpleModelChoices.first { $0.name == "q-gguf" })
        XCTAssertTrue(model.isChosen(row), "Ollama serves this model: its row is checked")
        let plain = try XCTUnwrap(model.simpleModelChoices.first { $0.name == "plain" })
        XCTAssertFalse(model.isChosen(plain))
    }

    /// Ollama is not running when the model-first version first starts (Vincent's update): its models cannot be
    /// read, but the stored model's candidate id finds its llama.cpp copy, so Localia moves there at once,
    /// starts llama.cpp and says so, instead of staying on a stopped Ollama with "No model yet".
    func test_updateReresolution_activeEngineDown_movesAtOnce_whenAnotherEngineHasTheModel() async throws {
        let ollama = FakeEngine(installed: ["q-localia"], failUntilStarted: true)
        let llama = FakeEngine(id: .llamaCpp, installed: ["q-gguf"])
        let model = makeModel(engine: ollama, others: [llama]) {
            $0.activeEngine = .ollama
            $0.lastModel = "q-localia"; $0.defaultModel = "q-localia"
            $0.modelIDs = ["q-localia": "Qwen/Qwen3-8B", "q-gguf": "Qwen/Qwen3-8B"]
        }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        XCTAssertNil(model.activeChoice, "Ollama's models were not readable")
        await model.migrateToModelFirst()
        XCTAssertEqual(model.settings.activeEngine, .llamaCpp)
        XCTAssertEqual(model.settings.defaultModel, "q-gguf")
        XCTAssertEqual(model.activeChoice?.key, "id:Qwen/Qwen3-8B")
        XCTAssertEqual(model.modelNotice, String(localized: "Localia now uses \(AppModel.engineName(.llamaCpp)), which it manages itself. \(AppModel.engineName(.ollama)) stays as a backup."))
        XCTAssertTrue(model.settings.modelFirstMigrated)
        let starts = await llama.startCount
        XCTAssertEqual(starts, 1)
    }

    /// Ollama is down and no other engine has the stored model: nothing to move to, so the migration waits
    /// (marker left false) and is evaluated once Ollama answers (here: it stays on Ollama, nothing said).
    func test_updateReresolution_activeEngineDown_noOtherCopy_waitsAndRetries() async throws {
        let ollama = FakeEngine(installed: ["q-localia"], failUntilStarted: true)
        let llama = FakeEngine(id: .llamaCpp, installed: ["other-gguf"])
        let model = makeModel(engine: ollama, others: [llama]) {
            $0.activeEngine = .ollama
            $0.lastModel = "q-localia"; $0.defaultModel = "q-localia"
            $0.modelIDs = ["q-localia": "Qwen/Qwen3-8B", "other-gguf": "Other/Model"]
        }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        await model.migrateToModelFirst()
        XCTAssertFalse(model.settings.modelFirstMigrated, "not evaluated: Ollama's models were not readable")
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertNil(model.modelNotice)

        try await ollama.startServing()   // Ollama comes back
        model.modelFirstPending = true    // what start() sets
        await model.refreshStatus()       // the status poll: refreshStatus, then the retry
        await model.retryModelFirstMigration()
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertNil(model.modelNotice)
        XCTAssertTrue(model.settings.modelFirstMigrated)
        XCTAssertFalse(model.modelFirstPending)
        let starts = await llama.startCount
        XCTAssertEqual(starts, 0)
    }

    /// llama.cpp already serves another model: choosing a model makes it the one served.
    func test_choose_loadsChosenModel_whenSingleModelEngineServesAnother() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"], loaded: ["X"])
        let model = makeModel(engine: llama) { $0.activeEngine = .llamaCpp; $0.defaultModel = "X"; $0.lastModel = "X" }
        try await llama.startServing()
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        XCTAssertTrue(model.activeServing)
        let y = try XCTUnwrap(model.modelChoices.first { $0.entries.map(\.name) == ["Y"] })
        await model.choose(y)
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.settings.defaultModel, "Y")
        let loads = await llama.loads
        XCTAssertEqual(loads, ["Y"])
    }

    /// The same while a session uses X: refused by the busy check, nothing changes.
    func test_choose_singleModelEngineBusy_isRefused() async throws {
        let llama = FakeEngine(id: .llamaCpp, installed: ["X", "Y"])
        let model = makeModel(engine: llama) { $0.activeEngine = .llamaCpp; $0.defaultModel = "X"; $0.lastModel = "X" }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.setLocalMode(true)
        await model.launch(folder: try folder())   // a session holds llama.cpp on X
        XCTAssertNil(model.alert)
        let y = try XCTUnwrap(model.modelChoices.first { $0.entries.map(\.name) == ["Y"] })
        let chosen = await model.choose(y)
        XCTAssertFalse(chosen)
        XCTAssertEqual(model.alert?.title, String(localized: "\(AppModel.engineName(.llamaCpp)) is busy"))
        XCTAssertEqual(model.settings.defaultModel, "X")
        let loads = await llama.loads
        XCTAssertEqual(loads, ["X"])
    }

    /// No active model (the active engine has none): switching off an unrelated engine moves nothing.
    func test_setEngine_noActiveChoice_unrelatedToggle_keepsSelection() async throws {
        let ollama = FakeEngine(installed: [])
        let llama = FakeEngine(id: .llamaCpp, installed: ["q-gguf"])
        let mlx = FakeEngine(id: .mlx, installed: [])
        let model = makeModel(engine: ollama, others: [llama, mlx]) {
            $0.activeEngine = .ollama
            $0.modelIDs = ["q-gguf": "Qwen/Qwen3-8B"]
        }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        XCTAssertNil(model.activeChoice)
        await model.setEngine(.mlx, enabled: false)
        XCTAssertEqual(model.settings.disabledEngines, [.mlx])
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertNil(model.settings.defaultModel)
        XCTAssertNil(model.modelNotice)
        let starts = await llama.startCount
        XCTAssertEqual(starts, 0)
    }

    /// Switching llama.cpp back on: the active model moves to it by priority, silently, and it is started.
    func test_enableEngine_takesOverActiveModelByPriority() async throws {
        let (model, _, llama) = twoEngineModel {
            $0.lastModel = "q-localia"; $0.defaultModel = "q-localia"
            $0.disabledEngines = [.llamaCpp]
        }
        await model.setActiveEngine(.ollama)
        await model.refreshAll()
        XCTAssertEqual(model.activeChoice?.engines, [.ollama])
        await model.setEngine(.llamaCpp, enabled: true)
        XCTAssertEqual(model.settings.disabledEngines, [])
        XCTAssertEqual(model.settings.activeEngine, .llamaCpp)
        XCTAssertEqual(model.settings.defaultModel, "q-gguf")
        XCTAssertNil(model.modelNotice)
        let starts = await llama.startCount
        XCTAssertEqual(starts, 1)
    }

    /// The only model is on the engine switched off: the empty state, on an enabled engine, said once.
    func test_disableEngine_noModelLeft_setsNotice_andMovesToEnabledEngine() async throws {
        let (model, _, _) = twoEngineModel(active: .llamaCpp, ollamaInstalled: []) {
            $0.lastModel = "q-gguf"; $0.defaultModel = "q-gguf"
        }
        await model.setActiveEngine(.llamaCpp)
        await model.refreshAll()
        await model.setEngine(.llamaCpp, enabled: false)
        XCTAssertEqual(model.settings.disabledEngines, [.llamaCpp])
        XCTAssertEqual(model.settings.activeEngine, .ollama)
        XCTAssertEqual(model.modelChoices, [])
        XCTAssertEqual(model.modelNotice, String(localized: "No installed model runs on the engines you chose."))
    }
}

// MARK: - Fakes

actor FakeEngine: Engine {
    nonisolated let id: EngineID
    nonisolated let baseURL = URL(string: "http://127.0.0.1:59999")!
    private var installed: [String]
    private(set) var loads: [String] = []
    private(set) var unloads: [String] = []
    private(set) var startCount = 0
    private(set) var stopCount = 0
    /// `restartAfterFailure()` calls (the route poll saw the engine failing).
    private(set) var failureRestarts = 0
    private var loaded: Set<String>
    private let failInstalled: Bool
    /// llama.cpp semantics: one model at a time, a load replaces it.
    private let singleModel: Bool
    private var holding = false
    private var holdingStarts = false
    private var heldStarts: [CheckedContinuation<Void, Never>] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var holdingPulls = false
    private var heldPulls: [CheckedContinuation<Void, Never>] = []
    private var state: InstallState
    /// A server Localia did not start already answers (Ollama.app): serving, but not started by us.
    private let foreign: Bool

    private let window: Int

    /// `failUntilStarted`: the model list cannot be read until `startServing` (a stopped Ollama).
    private let failUntilStarted: Bool

    init(id: EngineID = .ollama, installed: [String], loaded: Set<String> = [], failInstalled: Bool = false,
         failUntilStarted: Bool = false, foreign: Bool = false,
         state: InstallState = .installed("1.0", managedByLocalia: false), contextWindow: Int = 32768) {
        self.id = id; self.installed = installed; self.loaded = loaded; self.failInstalled = failInstalled
        self.failUntilStarted = failUntilStarted
        self.foreign = foreign
        self.window = contextWindow
        self.singleModel = id.servesOneModel
        self.state = state
    }

    func installState() async -> InstallState { state }
    private(set) var installCount = 0
    private var installMakesInstalled = false
    /// From now on `install()` leaves the engine installed (managed by Localia), as the real installers do.
    func installSucceeds() { installMakesInstalled = true }
    func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        installCount += 1
        if installMakesInstalled { state = .installed("1.0", managedByLocalia: true) }
    }
    func uninstall() async throws {}
    func isServing() async -> Bool { startCount > 0 || foreign }
    func isServedByOthers() async -> Bool { foreign }
    func startServing() async throws {
        startCount += 1
        if holdingStarts { await withCheckedContinuation { heldStarts.append($0) } }
    }
    /// Until `releaseStarts()`, startServing is counted and then suspended.
    func holdStarts() { holdingStarts = true }
    func releaseStarts() { holdingStarts = false; heldStarts.forEach { $0.resume() }; heldStarts = [] }
    func stopServing() async throws { stopCount += 1 }
    func installedModels() async throws -> [InstalledModel] {
        if failInstalled || (failUntilStarted && startCount == 0) { throw EngineError.http(0) }
        return installed.map { InstalledModel(name: $0, sizeGB: 4) }
    }
    func loadedModels() async throws -> [LoadedModel] { loaded.sorted().map { LoadedModel(name: $0, memoryGB: 4) } }
    func pull(_ c: ModelCandidate, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> String {
        if holdingPulls {
            progress(42, 100)
            await withCheckedContinuation { heldPulls.append($0) }
        }
        installed.append(c.id); return c.id
    }
    /// Until `releasePulls()`, a pull reports 42 % and then suspends (a download in progress).
    func holdPulls() { holdingPulls = true }
    func releasePulls() { holdingPulls = false; heldPulls.forEach { $0.resume() }; heldPulls = [] }
    private(set) var deleted: [String] = []
    private var failingDeletes: Set<String> = []
    /// `delete` of this model throws (it is not removed).
    func failDelete(_ modelName: String) { failingDeletes.insert(modelName) }
    func delete(_ modelName: String) async throws {
        if failingDeletes.contains(modelName) { throw EngineError.http(500) }
        deleted.append(modelName)
        installed.removeAll { $0 == modelName }
    }
    /// Until `releaseLoads()`, loads are recorded and then suspended (a slow llama-server start).
    func holdLoads() { holding = true }
    func releaseLoads() { holding = false; held.forEach { $0.resume() }; held = [] }
    func load(_ modelName: String, contextTokens: Int) async throws {
        loads.append(modelName)
        if holding { await withCheckedContinuation { held.append($0) } }
        if singleModel { loaded = [modelName] } else { loaded.insert(modelName) }
    }
    func unload(_ modelName: String) async throws { unloads.append(modelName); loaded.remove(modelName) }
    func contextWindow(_ modelName: String) async -> Int { window }
    func restartAfterFailure() async { failureRestarts += 1 }
}

extension FakeEngine: FailureRestarting {}

/// A login shell that finds nothing.
final class FailingRunner: ProcessRunning, @unchecked Sendable {
    func run(_ exe: URL, _ args: [String], env: [String: String]?, timeout: TimeInterval) async throws -> ProcessResult {
        ProcessResult(status: 1, stdout: Data(), stderr: "")
    }
}

final class FakeTool: CodingTool, @unchecked Sendable {
    let id = "fake"
    let displayName = "Fake"
    private let lock = NSLock()
    private var _targets: [LaunchTarget] = []
    var targets: [LaunchTarget] { lock.lock(); defer { lock.unlock() }; return _targets }
    private let path: URL?

    /// `path: nil` plays a Mac without Claude Code.
    init(path: URL? = URL(fileURLWithPath: "/usr/bin/true")) { self.path = path }

    func locate() async -> URL? { path }
    func install(progress: @escaping @Sendable (Double) -> Void) async throws {}
    func command(target: LaunchTarget, profile: LaunchProfile, configDir: URL?) -> ToolCommand {
        lock.lock(); _targets.append(target); lock.unlock()
        return ClaudeCodeTool(searchPaths: [URL(fileURLWithPath: "/usr/bin/true")])
            .command(target: target, profile: profile, configDir: configDir)
    }
}

final class FakeTerminal: TerminalOpening, @unchecked Sendable {
    private let lock = NSLock()
    private var _opened: [(url: URL, app: TerminalApp)] = []
    var opened: [(url: URL, app: TerminalApp)] { lock.lock(); defer { lock.unlock() }; return _opened }
    func open(scriptURL: URL, in app: TerminalApp) async throws {
        lock.withLock { _opened.append((scriptURL, app)) }
    }
}

final class FakeSpeedMeter: SpeedMeasuring, @unchecked Sendable {
    private let lock = NSLock()
    private let result: (tps: Double, memoryGB: Double)
    private let perModel: [String: (tps: Double, memoryGB: Double)]
    private var _calls = 0
    private var _owned: [Bool] = []
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    /// `loadedByLocalia` of each call.
    var owned: [Bool] { lock.lock(); defer { lock.unlock() }; return _owned }
    init(result: (tps: Double, memoryGB: Double) = (30, 4), perModel: [String: (tps: Double, memoryGB: Double)] = [:]) {
        self.result = result; self.perModel = perModel
    }
    func measure(engine: any Engine, model: String, loadedByLocalia: Bool) async throws -> (tps: Double, memoryGB: Double) {
        lock.withLock { _calls += 1; _owned.append(loadedByLocalia) }
        return perModel[model] ?? result
    }
}

final class FakeShim: ShellShimming, @unchecked Sendable {
    private let failWrites: Bool
    private let lock = NSLock()
    private var _uninstalls = 0
    private var _states: [Bool] = []
    private var _bases: [URL] = []
    private var _probes: [URL?] = []
    var uninstalls: Int { lock.lock(); defer { lock.unlock() }; return _uninstalls }
    /// `on` of each state write.
    var states: [Bool] { lock.lock(); defer { lock.unlock() }; return _states }
    /// `baseURL` of each state write.
    var bases: [URL] { lock.lock(); defer { lock.unlock() }; return _bases }
    /// `proxyProbe` of each state write (nil: the engine goes direct).
    var proxyProbes: [URL?] { lock.lock(); defer { lock.unlock() }; return _probes }
    init(failWrites: Bool = false) { self.failWrites = failWrites }
    func install() throws {}
    func uninstall() throws { lock.withLock { _uninstalls += 1 } }
    func refreshShimFiles() throws {}
    func writeState(on: Bool, baseURL: URL, model: String, contextTokens: Int, policy: EngineDownPolicy,
                    profile: LaunchProfile, engine: EngineID, proxyProbe: URL?) throws {
        if failWrites { throw ShellShimError.notWritable("state.env") }
        lock.withLock { _states.append(on); _bases.append(baseURL); _probes.append(proxyProbe) }
    }
}

struct FakeRows: RecommendationRowsProviding {
    var rows: [LlmfitRow] = []
    func rows(profile: MachineProfile) async throws -> [LlmfitRow] { rows }
}

/// Returns `recent` / `results`, or throws `URLError(.notConnectedToInternet)` when `offline`; records contexts.
final class FakeHFCatalog: HFCataloging, @unchecked Sendable {
    private let lock = NSLock()
    private var _contexts: [HFCatalogContext] = []
    private var _queries: [String] = []
    var contexts: [HFCatalogContext] { lock.withLock { _contexts } }
    var queries: [String] { lock.withLock { _queries } }
    let recent: [HFCatalogEntry]
    let results: [HFCatalogEntry]
    let offline: Bool
    let delayNanos: UInt64
    init(recent: [HFCatalogEntry] = [], results: [HFCatalogEntry] = [], offline: Bool = false, delayNanos: UInt64 = 0) {
        self.recent = recent; self.results = results; self.offline = offline; self.delayNanos = delayNanos
    }
    func recent(_ ctx: HFCatalogContext) async throws -> [HFCatalogEntry] {
        lock.withLock { _contexts.append(ctx) }
        if delayNanos > 0 { try await Task.sleep(nanoseconds: delayNanos) }
        if offline { throw URLError(.notConnectedToInternet) }
        return recent
    }
    func search(_ query: String, _ ctx: HFCatalogContext) async throws -> [HFCatalogEntry] {
        lock.withLock { _contexts.append(ctx); _queries.append(query) }
        if offline { throw URLError(.notConnectedToInternet) }
        return results
    }
}

/// Hub answers by repo; repos not listed are unreachable (nil).
final class FakeMLXRepos: MLXRepoChecking, @unchecked Sendable {
    private let lock = NSLock()
    private let answers: [String: Bool]
    private var _calls = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    init(_ answers: [String: Bool] = [:]) { self.answers = answers }
    func exists(_ repo: String) async -> Bool? {
        lock.withLock { _calls += 1 }
        return answers[repo]
    }
}

final class FakeSizes: DownloadSizing, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    func size(repo: String, quant: String) async throws -> Int64 {
        lock.withLock { _calls += 1 }
        return 1 << 30
    }
}


/// Records what AppModel asks of the proxy service. State is settable, so a test can bring the service up.
@MainActor
final class FakeProxyService: ProxyServiceControlling {
    var state: ProxyState
    var isHealthy: Bool { if case .running = state { true } else { false } }
    private(set) var pushed: [ProxyConfig] = []
    private(set) var erased: [(log: Bool, stats: Bool)] = []
    var eraseError: Error?
    var pushError: Error?
    /// Until `releasePushes()`, a push is received but its answer waits (a slow router).
    var holdPushes = false
    private var heldPushes: [CheckedContinuation<Void, Never>] = []
    private var inFlight = 0
    private(set) var maxInFlight = 0
    /// The config the router ended on: the last one it accepted.
    private(set) var applied: ProxyConfig?
    /// What a quick probe sees; nil follows `state`.
    var answering: Bool?
    /// The state a check or a restart leaves; nil keeps it.
    var stateAfterCheck: ProxyState?
    private(set) var checks = 0, restarts = 0, probes = 0
    /// What the router says it does now; `refreshRoute()` counts its calls.
    var route: ProxyServiceManager.RouteStatus?
    /// Whether the router answers the route poll; nil follows `state`.
    var routeAnswers: Bool?
    private(set) var routeRefreshes = 0
    init(state: ProxyState) { self.state = state }
    func refreshRoute() async -> Bool { routeRefreshes += 1; return routeAnswers ?? isHealthy }
    func ensureRunning() async { checks += 1; if let stateAfterCheck { state = stateAfterCheck } }
    func restart() async { restarts += 1; if let stateAfterCheck { state = stateAfterCheck } }
    func answers() async -> Bool { probes += 1; return answering ?? isHealthy }
    /// Every push received, then refused with `pushError` when there is one. `pushed` lists them all.
    func push(_ config: ProxyConfig) async throws {
        pushed.append(config)
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1 }
        if holdPushes { await withCheckedContinuation { heldPushes.append($0) } }
        if let pushError { throw pushError }
        applied = config
    }
    /// Lets the pushes held so far answer, and the next ones answer at once.
    func releasePushes() {
        holdPushes = false
        let held = heldPushes
        heldPushes = []
        held.forEach { $0.resume() }
    }
    func erase(log: Bool, stats: Bool) async throws {
        if let eraseError { throw eraseError }
        erased.append((log, stats))
    }
    func uninstall() async {}
}

final class EngineToggleRowsTests: XCTestCase {
    func test_settings_engineToggles_listInstalledEnginesInPriorityOrder() {
        let rows = EngineToggleRow.rows(installed: [.ollama, .llamaCpp], enabled: [.ollama, .llamaCpp])
        XCTAssertEqual(rows.map(\.id), [.llamaCpp, .ollama])
        XCTAssertEqual(rows.map(\.isOn), [true, true])
        XCTAssertEqual(rows[0].role, String(localized: "Managed by Localia"))
        XCTAssertEqual(rows[1].role, String(localized: "External app"))
        XCTAssertNotEqual(rows[0].role, rows[1].role)
        let all = EngineToggleRow.rows(installed: [.ollama, .mlx, .llamaCpp], enabled: [])
        XCTAssertEqual(all.map(\.id), [.llamaCpp, .mlx, .ollama])
        XCTAssertEqual(all.map(\.isOn), [false, false, false])
    }

    func test_settings_lastEnabledToggleIsDisabled() {
        let one = EngineToggleRow.rows(installed: [.llamaCpp, .ollama], enabled: [.ollama])
        XCTAssertEqual(one.map(\.isLocked), [false, true])
        let two = EngineToggleRow.rows(installed: [.llamaCpp, .ollama], enabled: [.llamaCpp, .ollama])
        XCTAssertEqual(two.map(\.isLocked), [false, false])
        // A disabled engine is never locked, even when it is the only other row.
        XCTAssertFalse(one[0].isLocked)
    }
}
