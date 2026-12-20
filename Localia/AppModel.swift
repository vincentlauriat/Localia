import AppKit
import Combine
import Foundation
import LocaliaCore
import Network
import os

struct AppAlert: Identifiable {
    /// A second button next to OK.
    struct Action {
        let title: String
        let run: @MainActor () async -> Void
    }

    let id = UUID()
    let title: String
    let message: String
    var action: Action? = nil
    /// What simple mode tells the user to do instead of `message` (nil: "Try again").
    var hint: SimpleHint? = nil
}

/// A model download in progress (bytes).
struct DownloadState: Equatable {
    let candidateID: String
    let displayName: String
    let engine: EngineID
    var done: Int64 = 0
    var total: Int64?
    /// Size announced by the Hugging Face manifest, fetched when the user clicked Download.
    var expectedBytes: Int64?
    var fraction: Double? { total.flatMap { $0 > 0 ? Double(done) / Double($0) : nil } }
}

/// An installed model as the Models window shows it.
/// Loading state of a Hugging Face section of the Recommended tab.
/// `waitingForLlmfit`: the speed constant comes from llmfit's rows, not read yet (or llmfit failed).
enum HFLoadState: Equatable { case idle, waitingForLlmfit, loading, loaded, unavailable }

/// A local-only coding tool (Codex, OpenCode, Pi) as the panel shows it.
struct LocalToolRow: Identifiable, Equatable {
    let id: String
    let displayName: String
    let installPage: URL
    /// Speaks only the OpenAI Responses API (Codex), which MLX does not serve.
    var needsResponsesAPI = false
    /// nil when the tool is not installed.
    var path: URL?
    var version: String?
    /// Real path and modification date of the binary when `version` was read: an upgrade changes it.
    var stamp: String?
}

struct InstalledRow: Identifiable, Equatable {
    var id: String { "\(engine.rawValue)|\(name)" }
    let engine: EngineID
    let name: String
    let displayName: String
    let sizeGB: Double
    let loaded: Bool
    /// Only models Localia downloaded may be deleted (`-localia` Ollama variants, llama.cpp GGUF files).
    let deletable: Bool
    let isDefault: Bool
}

/// What the menu-bar icon shows: local mode off, on, or on while the local AI is in trouble. Trouble comes in two
/// levels: `degraded` still answers (the router fell back to another engine, or an answer stream died on its
/// engine); `down` does not (the router does not answer or is known not to run, or it has no engine left).
enum MenuBarState: Equatable { case off, local, degraded, down }

/// Whether the router applies the recording and retention choices shown in Settings. `pending`: waiting for its
/// answer; `notConfirmed`: it refused them, did not answer, or is known not to run.
enum LogSettingsState: Equatable { case pending, confirmed, notConfirmed }

/// The parts of the recorded usage an erase removed.
struct ErasedProxyData: Equatable { let log: Bool; let stats: Bool }

/// The single place that composes the core types. Views only read its state and call its methods.
@MainActor
final class AppModel: ObservableObject {
    let settings: SettingsStore
    let controller: LocalModeController
    let registry: EngineRegistry
    let profile: MachineProfile
    let llmfit: LlmfitManager
    private let deps: AppDependencies
    /// Where the usage pages read what the proxy recorded.
    var usageReader: any UsageReading { deps.usage }
    /// Sent when the router confirms an erase, in the same main-actor turn: what shows the usage clears it at once.
    let proxyDataErased = PassthroughSubject<ErasedProxyData, Never>()
    private let tracker: SessionTracker
    private let recent: RecentFolders
    private let confirmMemory: @MainActor (MemoryWarning) async -> Bool
    private let shim: any ShellShimming
    private let proxy: any ProxyServiceControlling
    private let routing: RoutingSource

    // Status
    @Published private(set) var activeServing = false
    @Published private(set) var loaded: [LoadedModel] = []
    @Published private(set) var busyMessage: String?
    @Published var alert: AppAlert?
    /// Free memory in GiB at the last status refresh.
    @Published private(set) var freeGB: Double = 0
    /// Memory-hungry apps open at the last status refresh (MemoryGuard's list).
    @Published private(set) var heavyApps: [String] = []
    /// Served name of the model a launch would use now; nil when local mode is off.
    @Published private(set) var launchModel: String?
    /// Localia sessions still running, oldest first.
    @Published private(set) var runningSessions: [RunningSession] = []
    /// True while local mode is being switched on or off.
    @Published private(set) var switchingLocalMode = false
    /// The proxy service is unavailable: proxied engines are used directly until it runs again.
    @Published private(set) var proxyFallbackActive = false {
        didSet { routing.fallback = proxyFallbackActive }
    }
    /// What the Settings status row shows: the service state after the last check.
    @Published private(set) var proxyState: ProxyState = .unknown
    /// A check started from the Settings "Restart" button is running.
    @Published private(set) var proxyRestarting = false
    /// The recording and retention values of the last push, once the router acknowledged it (no routing in it);
    /// nil when it did not, or when the router is known not to run.
    @Published private var acknowledgedLogSettings: ProxyConfig?
    /// A push to the router is being prepared or waits for its answer.
    @Published private var sendingProxyConfig = false
    /// Where the router sends requests, polled while local mode is on; nil when off or when it did not say.
    @Published private(set) var route: ProxyServiceManager.RouteStatus?
    /// The last route poll got no answer from the router. False before the first poll, so a launch never
    /// raises a false alarm.
    @Published private(set) var routerSilent = false
    /// Selected sidebar entry of the Models window, a `ModelsSection` raw value (0 For this Mac, 1 Installed,
    /// 2 Downloads, 3 Compatible, 4 New on Hugging Face).
    @Published var modelsTab = 0
    /// Simple mode: the Models window shows the full view ("See all models…") until the app quits.
    @Published var modelsShowAll = false

    // Models
    @Published private(set) var recommendation: Recommendation?
    @Published private(set) var recommendationError: String?
    @Published private(set) var loadingRecommendations = false
    /// "New on Hugging Face": recent GGUFs of trusted providers that fit, not already listed from llmfit.
    @Published private(set) var hfRecent: [HFCatalogEntry] = []
    @Published private(set) var hfRecentState: HFLoadState = .idle
    @Published private(set) var hfSearchResults: [HFCatalogEntry] = []
    @Published private(set) var hfSearchState: HFLoadState = .idle
    /// llmfit returned as many rows as Localia asked for: its catalog may have been cut.
    @Published private(set) var catalogMayBeTruncated = false
    @Published private(set) var installed: [InstalledRow] = []
    @Published private(set) var diskUsageGB: [EngineID: Double] = [:]
    @Published private(set) var downloads: [String: DownloadState] = [:]
    /// `InstalledRow.id` of the model being made the default, while `setDefault` runs.
    @Published private(set) var selectingModel: String?
    /// True while Settings' "Engines Localia uses" applies a switch: the toggles are disabled meanwhile.
    @Published private(set) var switchingEngines = false
    /// One-time plain-words notice of the Active model card: the engine of the active model moved (update to
    /// model-first, an engine switched off). Cleared by the card once shown or dismissed.
    @Published var modelNotice: String?
    /// An Ollama that Localia did not start answers on its port (read by `refreshStatus`).
    @Published private(set) var ollamaServedByOthers = false
    /// "Not now" on the external Ollama offer: kept in memory only, so the offer returns on the next launch.
    @Published private var externalOfferDismissed = false
    /// MLX: what the Hub said about a candidate's `mlx-community` repo, by repo (absent: not asked yet).
    @Published private(set) var mlxRepoState: [String: MLXRepoState] = [:]

    // Simple mode first run
    @Published private(set) var simpleSetup: SimpleSetupPhase = .idle
    /// The steps the running (or last) first run had to do, for its single progress bar.
    @Published private(set) var simpleSetupPlan = SimpleSetupPlan()
    /// The model the first run installs.
    @Published private(set) var simpleSetupPick: ModelCandidate?

    // Installs
    @Published private(set) var engineStates: [EngineID: InstallState] = [:]
    @Published private(set) var engineInstallProgress: [EngineID: Double] = [:]
    @Published private(set) var claudePath: URL?
    @Published private(set) var claudeChecked = false
    @Published private(set) var installingClaude = false
    @Published private(set) var llmfitVersion: String?
    @Published private(set) var updatingLlmfit = false
    @Published private(set) var availableTerminals: [TerminalApp] = []
    /// Codex, OpenCode and Pi, installed or not, in `deps.localTools` order.
    @Published private(set) var localTools: [LocalToolRow] = []

    private var rows: [LlmfitRow]?
    /// Query of the Hugging Face search in flight (older results are dropped).
    private var hfSearchQuery: String?
    /// Query of a search made before llmfit's rows existed: run again once they arrive.
    private var pendingHFSearch: String?
    /// Models Localia loaded for its own sessions: unloaded when the last session using them ends.
    private var loadedByLocalia: Set<ModelKey> = []
    /// Models loaded for the shell shim (`localia://start`): no session owns them, so a session end never
    /// unloads them; Free Memory and quitting do.
    private var loadedForShim: Set<ModelKey> = []
    /// llama.cpp launches and measurements still loading: not tracked sessions yet, but they already own
    /// the server. One entry per operation (two launches may reserve the same model).
    private var llamaPending: [ModelKey] = []
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    /// Downloads cancelled by the user, so the first run can tell a cancel from a failure.
    private var cancelledDownloads: Set<String> = []
    private var pollTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    /// Polls the router's route while local mode is on.
    private var routePollTask: Task<Void, Never>?
    /// The route poll may restart MLX for the failure it shows; re-armed once a poll shows none.
    private var mlxRestartArmed = true
    private var lastMLXRestart: ContinuousClock.Instant?
    /// The route poll's own service check (`recheckProxyIfStale`): running now, when it last ran, and the wait
    /// before the next one (nil: `proxyRecheckInterval`; doubled by each check that changes nothing).
    private var proxyRecheckRunning = false
    private var lastProxyRecheck: ContinuousClock.Instant?
    private var proxyRecheckWait: Duration?
    /// The pushes being sent, one at a time (`sendProxyConfig`).
    private var sendTask: Task<Void, Never>?
    /// A push was asked for since the one in flight was made.
    private var sendRequested = false
    /// Runs while the recording and retention choices are not confirmed (`resendUntilConfirmed`).
    private var resendTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var bag: Set<AnyCancellable> = []
    /// Engines whose model list could not be read at the last refresh (e.g. Ollama not running).
    private var unreachableEngines: Set<EngineID> = []
    private var offlineAlertShown = false
    private let log = Logger(subsystem: "fr.vincentlauriat.localia", category: "app")

    init(deps: AppDependencies, confirmMemory: @escaping @MainActor (MemoryWarning) async -> Bool) {
        self.deps = deps
        self.settings = deps.settings
        self.profile = deps.profile
        self.llmfit = deps.llmfit
        self.shim = deps.shim
        self.confirmMemory = confirmMemory
        // UserDefaults is thread-safe but not marked Sendable; the registry is its only other user.
        nonisolated(unsafe) let registryDefaults = deps.registryDefaults
        let registry = EngineRegistry(engines: deps.engines, defaults: registryDefaults)
        self.registry = registry
        let bridge = ModelSourceBridge(registry: registry)
        self.proxy = deps.proxy
        let routing = RoutingSource(settings: deps.settings, proxy: deps.proxy)
        self.routing = routing
        // The controller is main-actor isolated and calls this synchronously.
        self.controller = LocalModeController(settings: deps.settings, shim: deps.shim, source: bridge,
                                              routes: { MainActor.assumeIsolated { routing.resolver } })
        self.tracker = SessionTracker(statusDir: Paths.sessions(base: deps.appSupportBase))
        self.recent = RecentFolders(store: deps.settings)
        bridge.model = self
        settings.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        controller.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        // Every way local mode changes (the switch, going offline, a reset) starts or stops the route poll.
        controller.$isOn.removeDuplicates().sink { [weak self] on in self?.pollRoute(on) }.store(in: &bag)
        Task { await registry.setActive(deps.settings.activeEngine) }
    }

    // MARK: - Lifecycle

    /// Starts background work (status polling, recommendations, offline monitor). Not called in tests.
    func start() async {
        // Before anything writes the shim state: 1.4 settings drop MLX Direct (the router serves MLX).
        settings.migrateForRouter()
        // Shells opened from now on get this build's shim function (an update may have changed it).
        do { try controller.refreshShimFiles() } catch {
            log.error("cannot refresh the shell shim: \(String(describing: error), privacy: .public)")
        }
        await registry.setActive(settings.activeEngine)
        // The model-first re-resolution runs at the end of refreshAll (it needs the engines' states and
        // installed models), before the first router push (startRouting), so that push already carries the
        // re-resolved model. While the active engine cannot be read it is retried by the status poll.
        modelFirstPending = !settings.modelFirstMigrated
        await refreshAll()
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await self?.refreshStatus()
                await self?.retryModelFirstMigration()
            }
        }
        startPathMonitor()
        Task { await startRouting() }
        Task { await refreshRecommendations() }
        // Login shells and `--version` can be slow: never on the path of the engine status.
        Task { await refreshLocalTools(refresh: true) }
    }

    /// First run, or no model at all. An engine that is merely stopped is not "nothing installed".
    var needsOnboarding: Bool {
        !deps.appDefaults.bool(forKey: Self.onboardingDoneKey) || (unreachableEngines.isEmpty && installed.isEmpty)
    }

    func finishOnboarding() { deps.appDefaults.set(true, forKey: Self.onboardingDoneKey) }

    /// In `appDefaults` since 1.0.
    nonisolated static let onboardingDoneKey = "onboardingDone"

    /// Unloads what Localia loaded and stops the servers it started (never the user's own). A model or an
    /// engine that a Localia session still uses is left running, so quitting never cuts a live session.
    func shutdown() async {
        pollTask?.cancel(); statusTask?.cancel(); routePollTask?.cancel(); resendTask?.cancel()
        pathMonitor?.cancel()
        for t in downloadTasks.values { t.cancel() }
        let inUse = Set(await busyKeys())
        for key in loadedByLocalia.union(loadedForShim) where !inUse.contains(key) {
            if let e = await registry.engine(key.engine) { try? await e.unload(key.model) }
        }
        loadedByLocalia.removeAll()
        loadedForShim.removeAll()
        for e in await registry.all where !inUse.contains(where: { $0.engine == e.id }) { try? await e.stopServing() }
    }

    // MARK: - Refresh

    func refreshAll() async {
        availableTerminals = deps.availableTerminals()
        for e in await registry.all { engineStates[e.id] = await e.installState() }
        claudePath = await deps.tool.locate()
        claudeChecked = true
        await refreshInstalled()
        await refreshStatus()
        await refreshLaunchTarget()
        llmfitVersion = await llmfit.version()
        if modelFirstPending { await migrateToModelFirst() }
    }

    /// Re-resolves the model a launch would use. Not part of the 5 s status poll: it reads the engine's model list.
    func refreshLaunchTarget() async {
        if case let .local(_, _, m, _) = await controller.launchTarget(), !m.isEmpty { launchModel = m } else { launchModel = nil }
    }

    /// Used memory in GiB: total RAM minus the free memory of the last refresh.
    var usedGB: Double { max(0, profile.totalRAMGB - freeGB) }

    /// Generation speed of a served model in words per second (about 0.75 words per token): the measured
    /// tok/s when there is one, else llmfit's estimate. Nil when neither is known.
    func wordsPerSecond(for served: String) -> (value: Double, measured: Bool)? {
        tokensPerSecond(for: served).map { ($0.value * Self.wordsPerToken, $0.measured) }
    }

    /// Generation speed of a served model in tokens per second: measured, else llmfit's estimate.
    func tokensPerSecond(for served: String) -> (value: Double, measured: Bool)? {
        let id = candidateID(for: served)
        if let tps = settings.measurements.tps[id] { return (tps, true) }
        if let c = knownCandidate(id) { return (c.estimatedTPS, false) }
        return nil
    }

    nonisolated static let wordsPerToken = 0.75

    func refreshStatus() async {
        freeGB = deps.freeMemoryGB()
        heavyApps = deps.memoryGuard.check(requiredGB: 0, profile: profile)?.heavyApps ?? []
        runningSessions = await tracker.runningSessions()
        guard let engine = await registry.active else { activeServing = false; loaded = []; return }
        ollamaServedByOthers = await registry.engine(.ollama)?.isServedByOthers() ?? false
        activeServing = await engine.isServing()
        loaded = activeServing ? ((try? await engine.loadedModels()) ?? []) : []
        if let mlx = engine as? MLXEngine, let model = await mlx.takeFailure() {
            alert = AppAlert(title: String(localized: "MLX stopped"),
                             message: String(localized: "MLX ran out of memory again with \(displayName(for: model)), so Localia stopped it. Close other apps or choose a smaller model, then start MLX again."),
                             hint: .lighterModel)
        }
    }

    func refreshInstalled() async {
        var out: [InstalledRow] = []
        var usage: [EngineID: Double] = [:]
        for e in await registry.all {
            guard case .installed = engineStates[e.id] ?? .notInstalled else { continue }
            let all: [InstalledModel]
            do {
                all = try await e.installedModels()
                unreachableEngines.remove(e.id)
            } catch {
                // Engine down: keep what was last seen instead of showing "nothing installed" and 0 on disk.
                unreachableEngines.insert(e.id)
                out += installed.filter { $0.engine == e.id }
                if let u = diskUsageGB[e.id] { usage[e.id] = u }
                continue
            }
            // An Ollama base tag that Localia pulled for a `-localia` variant shares its blobs: show the variant only.
            let names = Set(all.map(\.name))
            let models = all.filter { !names.contains($0.name + "-localia") }
            let loadedNames = Set(((try? await e.loadedModels()) ?? []).map(\.name))
            for m in models {
                out.append(InstalledRow(engine: e.id, name: m.name, displayName: displayName(for: m.name),
                                        sizeGB: m.sizeGB, loaded: loadedNames.contains(m.name),
                                        deletable: e.id.servesOneModel || m.name.hasSuffix("-localia"),
                                        isDefault: settings.defaultModel == m.name))
            }
            switch e.id {
            case .ollama: usage[e.id] = models.reduce(0) { $0 + $1.sizeGB }   // /api/tags sizes
            case .llamaCpp:
                usage[e.id] = Self.directorySizeGB(Paths.models(base: deps.appSupportBase).appendingPathComponent("gguf"))
            case .mlx:
                usage[e.id] = Self.directorySizeGB(Paths.models(base: deps.appSupportBase).appendingPathComponent("mlx"))
            }
        }
        installed = out
        diskUsageGB = usage
    }

    nonisolated static func directorySizeGB(_ dir: URL) -> Double {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        else { return 0 }
        var bytes = 0
        for case let u as URL in en {
            bytes += (try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
        }
        return Double(bytes) / 1_073_741_824
    }

    // MARK: - Recommendations

    func refreshRecommendations() async {
        loadingRecommendations = true
        defer { loadingRecommendations = false }
        do {
            let fresh = try await deps.rows.rows(profile: profile)
            rows = fresh
            catalogMayBeTruncated = LlmfitClient.mayBeTruncated(fresh)
            recommendationError = nil
            recompute()
            // A search typed while llmfit was loading can run now.
            if hfSearchState == .waitingForLlmfit, let q = pendingHFSearch { await searchHF(q) }
        } catch {
            recommendationError = describe(error)
        }
    }

    private func recompute() {
        guard let rows else { return }
        recommendation = Recommender().recommend(rows: rows, profile: profile, measurements: settings.measurements)
    }

    /// llmfit estimates without any measurement scaling (the speed ratio must be computed against these).
    private func unscaledEstimates() -> [String: Double] {
        guard let rows else { return [:] }
        // Uncapped: a measured model ranked past the display cap must still contribute to the ratio.
        let r = Recommender(maxCandidates: .max, maxUncertain: .max)
            .recommend(rows: rows, profile: profile, measurements: Measurements())
        return Dictionary((r.candidates + r.uncertain).map { ($0.id, $0.estimatedTPS) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: - Hugging Face

    /// Grading context for Hugging Face GGUFs; nil until llmfit rows give this Mac's speed constant.
    private func hfContext() -> HFCatalogContext? {
        guard let rows, let k = HFCatalog.speedConstant(rows: rows) else { return nil }
        let listed = llmfitListed
        return HFCatalogContext(poolGB: profile.usablePoolGB, speedConstant: k,
                                speedRatio: settings.measurements.speedRatio, knownRepos: Set(listed.map(\.ggufRepo)),
                                knownBases: Set(listed.map(\.id)))
    }

    /// Every candidate llmfit lists (capped lists included).
    private var llmfitListed: [ModelCandidate] {
        (recommendation?.candidates ?? []) + (recommendation?.allCompatible ?? []) + (recommendation?.uncertain ?? [])
    }

    /// A candidate shown anywhere in the Models window: llmfit first, then Hugging Face.
    func knownCandidate(_ id: String) -> ModelCandidate? {
        (llmfitListed + hfRecent.map(\.candidate) + hfSearchResults.map(\.candidate)).first { $0.id == id }
    }

    /// Loads "New on Hugging Face" once (again when `force`). Offline only marks that section unavailable.
    func loadHFRecent(force: Bool = false) async {
        guard force || [.idle, .unavailable, .waitingForLlmfit].contains(hfRecentState),
              hfRecentState != .loading else { return }
        guard let ctx = hfContext() else { hfRecentState = .waitingForLlmfit; return }
        hfRecentState = .loading
        let entries = try? await deps.hfCatalog.recent(ctx)
        // Cancelled (tab switched, window closed): partial estimates are dropped and the next visit reloads.
        if Task.isCancelled { hfRecentState = .idle; return }
        hfRecent = entries ?? []
        hfRecentState = entries == nil ? .unavailable : .loaded
    }

    /// Searches Hugging Face GGUFs (any author); an empty query clears the results.
    func searchHF(_ query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let ctx = hfContext() else {
            hfSearchQuery = nil
            hfSearchResults = []
            hfSearchState = q.isEmpty ? .idle : .waitingForLlmfit
            pendingHFSearch = q.isEmpty ? nil : q
            return
        }
        pendingHFSearch = nil
        hfSearchQuery = q
        hfSearchState = .loading
        let results = try? await deps.hfCatalog.search(q, ctx)
        guard hfSearchQuery == q else { return }   // a newer search started meanwhile
        // A repo llmfit rates is shown with llmfit's candidate (quality, its estimates) rather than Localia's.
        let rated = Dictionary(llmfitListed.map { ($0.ggufRepo.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        hfSearchResults = (results ?? []).map { e in
            rated[e.candidate.ggufRepo.lowercased()].map {
                HFCatalogEntry(candidate: $0, createdAt: e.createdAt, downloads: e.downloads)
            } ?? e
        }
        hfSearchState = results == nil ? .unavailable : .loaded
    }

    /// Served name of an installed model for this candidate on the active engine, if any.
    func installedName(for c: ModelCandidate) -> String? {
        installed.first { $0.engine == settings.activeEngine && settings.modelIDs[$0.name] == c.id }?.name
    }

    /// Candidate id of a served name (the llmfit id when Localia downloaded it, else the name itself).
    func candidateID(for served: String) -> String { settings.modelIDs[served] ?? served }

    func displayName(for served: String) -> String {
        if let id = settings.modelIDs[served] { return String(id.split(separator: "/").last ?? Substring(id)) }
        return served
    }

    /// Default model first, then the recommendation order, mapped to served names.
    fileprivate func preferredServedNames() -> [String] {
        var out: [String] = []
        if let d = settings.defaultModel { out.append(d) }
        let byID = Dictionary(settings.modelIDs.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })
        for c in (recommendation?.candidates ?? []) + (recommendation?.uncertain ?? []) {
            if let name = byID[c.id] { out.append(name) }
        }
        return out
    }

    // MARK: - Local mode

    var isLocalModeOn: Bool { controller.isOn }

    var menuBarState: MenuBarState {
        guard isLocalModeOn else { return .off }
        if case .unavailable = proxyState { return .down }
        if routerSilent { return .down }
        guard let route else { return .local }
        if route.state == "down" { return .down }
        return route.state == "fallback" || route.engineFailure != nil ? .degraded : .local
    }

    /// One loop while local mode is on: asks the router right away, then every `routePollInterval`. Turning
    /// local mode off cancels it and forgets the route. The loop never holds the model across its sleep.
    private func pollRoute(_ on: Bool) {
        routePollTask?.cancel()
        routePollTask = nil
        guard on else { route = nil; routerSilent = false; mlxRestartArmed = true; return }
        let proxy = proxy, interval = deps.routePollInterval
        routePollTask = Task { [weak self] in
            while !Task.isCancelled {
                let answered = await proxy.refreshRoute()
                guard !Task.isCancelled, self != nil else { return }
                self?.applyRoute(proxy.route, answered: answered)
                self?.recheckProxyIfStale(answered: answered)
                await self?.restartMLXIfFailing(proxy.route)
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func applyRoute(_ newRoute: ProxyServiceManager.RouteStatus?, answered: Bool) {
        if route != newRoute { route = newRoute }
        if routerSilent == answered { routerSilent = !answered }
    }

    /// The poll and the last service check disagree: the router came back after a check found it down (a slow
    /// first start, launchd's respawn delay), or it died while it counted as running. Check again, so the icon,
    /// the fallback and the shim state follow without waiting for a launch. Not before the first check (it is
    /// still running), and apart from the poll, so the menu bar keeps updating during a slow check. A check that
    /// changes nothing (an older router that keeps answering, whose version never matches) doubles the wait
    /// before the next one, up to ten `proxyRecheckInterval`s, so its streams are not cut on every poll; the
    /// wait resets once the poll and the state agree again.
    private func recheckProxyIfStale(answered: Bool) {
        guard proxyState != .unknown else { return }
        let base = deps.proxyRecheckInterval
        guard answered != proxy.isHealthy else { proxyRecheckWait = nil; return }
        let wait = proxyRecheckWait ?? base
        guard !proxyRecheckRunning, lastProxyRecheck.map({ ContinuousClock.now - $0 >= wait }) ?? true else { return }
        proxyRecheckRunning = true
        lastProxyRecheck = .now
        Task { [weak self] in
            guard let self else { return }
            let healthyBefore = self.proxy.isHealthy
            await self.ensureProxy()
            self.proxyRecheckWait = self.proxy.isHealthy == healthyBefore ? min(wait * 2, base * 10) : nil
            self.proxyRecheckRunning = false
        }
    }

    /// The router reports MLX failing (its generation died, or its server is down): with "Start it
    /// automatically", restart it once per failure (the router keeps reporting a dead generation until an answer
    /// succeeds) and at most once per `engineRestartInterval`. MLX only restarts a model Localia started and
    /// still serves, so a user who stopped it is left alone.
    private func restartMLXIfFailing(_ route: ProxyServiceManager.RouteStatus?) async {
        let dead = route?.engineFailure == .mlx
        let down = route?.state == "down" && route?.engine == .mlx
        guard dead || down else { mlxRestartArmed = true; return }
        guard mlxRestartArmed, settings.engineDownPolicy == .autoStart,
              lastMLXRestart.map({ ContinuousClock.now - $0 >= deps.engineRestartInterval }) ?? true,
              let mlx = await registry.engine(.mlx) as? any FailureRestarting else { return }
        // A "down" the router has not checked again while MLX answers once more: nothing to restart.
        if !dead, await mlx.isServing() { return }
        mlxRestartArmed = false
        lastMLXRestart = .now
        // Apart from the poll, so the menu bar keeps updating during a long reload.
        Task { [weak self] in
            await mlx.restartAfterFailure()
            await self?.refreshStatus()
            await self?.pushAfterLoadChange(on: .mlx)
        }
    }

    func setLocalMode(_ on: Bool) async {
        switchingLocalMode = true
        defer { switchingLocalMode = false }
        do { try await controller.setOn(on) } catch { show(error, title: String(localized: "Could not change local mode")) }
        await refreshLaunchTarget()
    }

    func setScope(_ scope: LocalModeScope) async {
        do { try await controller.setScope(scope) } catch { show(error, title: String(localized: "Could not change the scope")) }
    }

    /// The exact rc block `everyClaude` adds, with the files it goes into.
    func rcBlockPreview() -> String {
        guard let s = shim as? ShellShim else { return "" }
        return s.rcFiles.map { rc in
            let file = rc.lastPathComponent.contains("bash") ? "claude.bash" : "claude.zsh"
            return "~/\(rc.lastPathComponent)\n" + s.blockText(shimFile: file)
        }.joined(separator: "\n")
    }

    func setActiveEngine(_ id: EngineID) async {
        settings.activeEngine = id
        await registry.setActive(id)
        await refreshShim()
        await refreshStatus()
        await refreshLaunchTarget()
        await pushProxyConfig()
    }

    /// Policy, profile and similar settings feed the shim state.
    func settingsChanged() {
        Task { await refreshShim() }
    }

    /// At app start: the first router check, then the shim state, so open shells pick up this build's
    /// routing (the router's `auto` URL) on their next `claude`. Written only once the check has told
    /// routed from Direct: before it, the router counts as down and the state would say Direct.
    func startRouting() async {
        guard !(await ensureProxy()) else { return }
        do { try await controller.refreshShimState() } catch {
            log.error("cannot refresh the shell shim state: \(String(describing: error), privacy: .public)")
        }
    }

    /// Checks (registers, restarts) the proxy service, pushes the settings to it when it runs, and switches
    /// proxied engines to direct, visibly, when it cannot run. The shim state follows the routing.
    /// `force` (Settings "Restart") re-registers the service even when it answers.
    /// Returns whether it re-wrote the shim state (the routing changed).
    @discardableResult
    func ensureProxy(force: Bool = false) async -> Bool {
        let wasHealthy = routing.resolver.proxyHealthy
        let wasFallback = proxyFallbackActive
        if force { await proxy.restart() } else { await proxy.ensureRunning() }
        proxyState = proxy.state
        switch proxy.state {
        case .running:
            proxyFallbackActive = false
            await sendProxyConfig()
        case let .unavailable(reason):
            if !wasFallback { log.error("proxy unavailable, engines go direct: \(reason, privacy: .public)") }
            proxyFallbackActive = true
            noteRouterDown()
        case .unknown:
            break
        }
        guard routing.resolver.proxyHealthy != wasHealthy || (proxyFallbackActive && !wasFallback) else { return false }
        await refreshShim()
        return true
    }

    /// Settings "Restart": re-registers the service (unless it is off in Login Items) and pushes the settings.
    func restartProxy() async {
        proxyRestarting = true
        await ensureProxy(force: true)
        proxyRestarting = false
    }

    /// Per-engine route picker. The shim state follows, since it names which engines go through the proxy.
    func setRoute(_ route: EngineRoute, for engine: EngineID) async {
        settings.engineRoutes[engine] = route
        await refreshShim()
    }

    func setLogContent(_ on: Bool) async {
        settings.logContent = on
        await pushProxyConfig()
    }

    func setLogRetentionDays(_ days: Int) async {
        settings.logRetentionDays = days
        await pushProxyConfig()
    }

    /// What the status line of the log settings shows. Confirmed only when the router acknowledged the very values
    /// shown. Before the first check the answer is still to come: that check always settles it.
    var logSettingsState: LogSettingsState {
        if acknowledgedLogSettings == settings.proxyConfig { return .confirmed }
        let beforeFirstCheck = proxyState == .unknown && proxy.state == .unknown
        return sendingProxyConfig || beforeFirstCheck ? .pending : .notConfirmed
    }

    /// Only while the service runs: otherwise `ensureProxy` pushes the settings at its next successful check.
    private func pushProxyConfig() async {
        guard proxy.isHealthy else { return noteRouterDown() }
        await sendProxyConfig()
    }

    /// One push at a time, so the router never ends on an older config. A call made during a push waits for it,
    /// then for one more when the settings or the routing changed meanwhile.
    private func sendProxyConfig() async {
        sendRequested = true
        if let sendTask { return await sendTask.value }
        sendingProxyConfig = true
        let task = Task {
            var applied: ProxyConfig?
            while self.sendRequested {
                self.sendRequested = false
                let routing = await self.routingConfig()
                // Asked again while the routing was read: it may be out of date.
                if self.sendRequested { continue }
                let choices = self.settings.proxyConfig
                var config = choices
                config.routing = routing
                if config == applied { continue }
                // Until the answer, the router may hold the old values or these.
                if self.acknowledgedLogSettings != choices { self.acknowledgedLogSettings = nil }
                do {
                    try await self.proxy.push(config)
                    applied = config
                    self.acknowledgedLogSettings = choices
                } catch {
                    applied = nil
                    self.acknowledgedLogSettings = nil
                    self.log.error("config push failed: \(String(describing: error), privacy: .public)")
                }
            }
            self.sendTask = nil
            self.sendingProxyConfig = false
            self.resendUntilConfirmed()
        }
        sendTask = task
        await task.value
    }

    /// The router is known not to run: it applies nothing until a push reaches it again.
    private func noteRouterDown() {
        acknowledgedLogSettings = nil
        resendUntilConfirmed()
    }

    /// While the choices are not confirmed, local mode on or off: asks the router every `proxyRecheckInterval`
    /// whether it answers, and sends them once it does. A silent router is left alone (never restarted just for
    /// this). One that answers again after a check found it down goes through that check, with its growing wait.
    private func resendUntilConfirmed() {
        guard resendTask == nil, logSettingsState == .notConfirmed else { return }
        let proxy = proxy, interval = deps.proxyRecheckInterval
        resendTask = Task { [weak self] in
            while let state = self?.logSettingsState, state != .confirmed {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                // Unknown: uninstalled (`removeFromShell`), so a check would register it again.
                guard self?.logSettingsState == .notConfirmed, proxy.state != .unknown else { continue }
                let answered = await proxy.answers()
                guard !Task.isCancelled else { return }
                // Something else may have sent them during the probe.
                guard answered, self?.logSettingsState == .notConfirmed else { continue }
                if proxy.isHealthy { await self?.sendProxyConfig() } else { self?.recheckProxyIfStale(answered: true) }
            }
            if !Task.isCancelled { self?.resendTask = nil }
        }
    }

    /// What the router answers the neutral model name with: the selected model on the active engine, then the
    /// same llmfit candidate installed on each other enabled engine, in priority order (llama.cpp, MLX,
    /// Ollama). A served name with no candidate id has no equivalent; a switched-off engine is never one.
    func routingConfig() async -> RoutingConfig {
        let activeEngine = settings.activeEngine
        var active: TargetSpec?
        var equivalents: [TargetSpec] = []
        // A stopped engine is not "no model" (as for launches): its last-used model stays the active one.
        let stoppedEngineModel = unreachableEngines.contains(activeEngine) ? settings.lastModel : nil
        if let model = selectedModel ?? stoppedEngineModel, !model.isEmpty {
            active = TargetSpec(engine: activeEngine, model: model,
                                contextTokens: await contextTokens(engine: activeEngine, model: model))
            if let id = settings.modelIDs[model] {
                let enabled = enabledEngines
                for engine in EngineID.priority where engine != activeEngine && enabled.contains(engine) {
                    for row in installed where row.engine == engine && settings.modelIDs[row.name] == id {
                        equivalents.append(TargetSpec(engine: engine, model: row.name,
                                                      contextTokens: await contextTokens(engine: engine, model: row.name)))
                    }
                }
            }
        }
        let mlxLoaded = try? await registry.engine(.mlx)?.loadedModels()
        return RoutingConfig(active: active, equivalents: equivalents, mlxModel: mlxLoaded?.first?.name)
    }

    /// The engine's window for the model; `localContextTokens` (what launches load with) when it gives none.
    private func contextTokens(engine id: EngineID, model: String) async -> Int {
        guard let engine = await registry.engine(id) else { return LocaliaConstants.localContextTokens }
        let window = await engine.contextWindow(model)
        return window > 0 ? window : LocaliaConstants.localContextTokens
    }

    /// llama.cpp and MLX serve one model: loading or unloading one changes what the router may reach there.
    private func pushAfterLoadChange(on engine: EngineID) async {
        if engine.servesOneModel { await pushProxyConfig() }
    }

    /// Settings "Erase…": returns once the router confirmed it, and announces it; throws the service's error.
    func eraseProxyData(log: Bool, stats: Bool) async throws {
        try await proxy.erase(log: log, stats: stats)
        proxyDataErased.send(ErasedProxyData(log: log, stats: stats))
    }

    /// In `everyClaude` scope a failed write would leave `claude` pointing at the old state: say so.
    private func refreshShim() async {
        do { try await controller.refreshShimState() } catch {
            show(error, title: String(localized: "Could not update local mode for every claude"))
        }
    }

    /// The router follows the model in use: the launch target is resolved again (it names the selected
    /// model while local mode is on), then pushed.
    private func noteModelUsed(_ model: String) async {
        do { try await controller.noteModelUsed(model) } catch {
            show(error, title: String(localized: "Could not update local mode for every claude"))
        }
        await refreshLaunchTarget()
        await pushProxyConfig()
    }

    // MARK: - Launch

    func recentFolders() -> [URL] { recent.items }

    func modelsInUse() async -> Set<ModelKey> { await tracker.modelsStillInUse() }

    /// Finds Codex, OpenCode and Pi in parallel and reads their versions. A version is read again only when
    /// the binary changed (real path or modification date). `refresh` forces the login-shell lookup for
    /// tools a recent lookup did not find (startup); the panel opening does not.
    func refreshLocalTools(refresh: Bool = false) async {
        let old = Dictionary(localTools.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let tools = deps.localTools
        let rows = await withTaskGroup(of: (Int, LocalToolRow).self) { group in
            for (i, tool) in tools.enumerated() {
                let previous = old[tool.id]
                group.addTask {
                    let path = await tool.locate(refresh: refresh)
                    let stamp = path.map(Self.binaryStamp)
                    var version = previous?.stamp == stamp ? previous?.version : nil
                    if let path, version == nil { version = await tool.version(at: path) }
                    return (i, LocalToolRow(id: tool.id, displayName: tool.displayName, installPage: tool.installPage,
                                            needsResponsesAPI: tool.needsResponsesAPI,
                                            path: path, version: version, stamp: stamp))
                }
            }
            var out: [(Int, LocalToolRow)] = []
            for await r in group { out.append(r) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        localTools = rows
    }

    /// Why `tool` cannot run on the active engine (the panel shows its row disabled), nil when it can. The
    /// router speaks the Responses API for every engine: only a direct engine without it is a reason.
    func unavailableReason(_ tool: LocalToolRow) -> String? {
        guard tool.needsResponsesAPI, !settings.activeEngine.servesResponsesAPI,
              !routing.resolver.proxyHealthy else { return nil }
        return String(localized: "Needs the Responses API, which \(Self.engineName(settings.activeEngine)) does not offer")
    }

    nonisolated static func binaryStamp(_ url: URL) -> String {
        let real = url.resolvingSymlinksInPath()
        let date = (try? FileManager.default.attributesOfItem(atPath: real.path)[.modificationDate]) as? Date
        return "\(real.path)|\(date?.timeIntervalSince1970 ?? 0)"
    }

    /// What the tool is given: through the router, its `auto` URL and the neutral model with the real
    /// window; direct, the target itself.
    private func toolTarget(_ target: LaunchTarget, _ routedBase: URL?) -> LaunchTarget {
        guard let routedBase, case let .local(engine, _, _, window) = target else { return target }
        return .local(engine: engine, baseURL: routedBase, model: ProxyURL.neutralModel, contextTokens: window)
    }

    /// `toolID` nil launches Claude Code; otherwise one of `deps.localTools`, which run in local mode only.
    /// `allowSmallContext` skips the context-window check (the alert's "Launch Anyway").
    func launch(folder: URL, toolID: String? = nil, allowSmallContext: Bool = false) async {
        let localTool = toolID.flatMap { id in deps.localTools.first { $0.id == id } }
        let tool: any CodingTool = localTool ?? deps.tool
        var found = await tool.locate()
        // A tool installed since the last lookup: ask the login shell again before saying it is missing.
        if found == nil, let localTool { found = await localTool.locate(refresh: true) }
        guard found != nil else {
            if let localTool {
                await refreshLocalTools()
                alert = AppAlert(title: String(localized: "\(localTool.displayName) is not installed"),
                                 message: String(localized: "Install it from its website, then try again."))
            } else {
                claudePath = nil
                alert = AppAlert(title: String(localized: "Claude Code is not installed"),
                                 message: String(localized: "Install it from the welcome window or Settings, then try again."),
                                 hint: .installClaude)
            }
            return
        }
        var target = await controller.launchTarget()
        if let localTool, case .cloud = target {
            alert = AppAlert(title: String(localized: "Local mode is off"),
                             message: String(localized: "\(localTool.displayName) runs only with a local model. Turn on local mode, then try again."))
            return
        }
        let sessionID = UUID()
        if case .local = target {
            if case .unknown = proxy.state {
                // The first proxy check may still be running: wait for it rather than route direct by default.
                await ensureProxy()
            } else if await proxy.answers() != proxy.isHealthy {
                // The state is stale (the service died, or came back since): check again (which restarts a
                // silent service once), then route per the result.
                await ensureProxy()
            }
        }
        // Decided once, so the tool's URL cannot change while the model loads. Through the router the tool
        // gets its `auto` URL and the neutral model; `target` keeps the real model for the engine side.
        var routedBase: URL?
        if case let .local(_, url, _, _) = controller.routed(target, session: sessionID.uuidString),
           ProxyURL.isRouted(url) {
            routedBase = url
        }
        if let localTool, localTool.needsResponsesAPI, routedBase == nil,
           case let .local(engineID, _, _, _) = target, !engineID.servesResponsesAPI {
            let engine = Self.engineName(engineID)
            alert = AppAlert(title: String(localized: "\(localTool.displayName) cannot use \(engine)"),
                             message: String(localized: "\(localTool.displayName) needs the Responses API, which \(engine) does not offer. Switch to Ollama or llama.cpp to use it."))
            return
        }
        if routedBase == nil, case .local(.mlx, _, _, _) = target {
            // MLX has no Direct choice: only the router speaks Anthropic and Responses to mlx_lm.server, so
            // with the router down, offer to restart it.
            alert = AppAlert(title: String(localized: "Localia's router is not running"),
                             message: String(localized: "Localia's router is needed for this model. Click Restart, then try again."),
                             action: .init(title: String(localized: "Restart")) { [weak self] in
                                 await self?.restartProxy()
                             },
                             hint: .restartRouter)
            return
        }
        // Held until the session is tracked (or the launch gives up), so nothing replaces the model meanwhile.
        var reserved: ModelKey?
        defer { if let reserved { release(reserved) } }
        var configDir: URL?
        var session: ModelKey?
        /// Set when this launch made Localia load the model, so a later failure can unload it again.
        var loadedNow: ModelKey?
        if case let .local(engineID, _, model, _) = target {
            guard !model.isEmpty, let engine = await registry.engine(engineID) else {
                alert = AppAlert(title: String(localized: "No local model"),
                                 message: String(localized: "Download a model in the Models window first."),
                                 hint: .setUp)
                return
            }
            if let other = await llamaConflict(engine: engineID, model: model) {
                alert = await llamaBusyAlert(other)
                return
            }
            let key = ModelKey(engine: engineID, model: model)
            if engineID.servesOneModel { reserved = key; llamaPending.append(key) }
            do {
                let outcome = try await prepareLocal(engine: engine, model: model)
                guard outcome != .cancelled else { return }
                if outcome == .loadedByLocalia { loadedNow = key }
                if localTool == nil, settings.launchProfile == .light {
                    configDir = try ClaudeConfigIsolation(dir: deps.claudeConfigDir)
                        .prepare(apiKey: ClaudeCodeTool.apiKey, trustedFolder: folder)
                }
            } catch {
                busyMessage = nil
                await undoLoad(loadedNow)
                show(error, title: String(localized: "Could not start the local model"))
                return
            }
            await noteModelUsed(model)
            session = key
            // Resolved before the engine was up; now that the model is loaded, read the window it really got.
            if case let .local(id, baseURL, m, _) = target {
                target = .local(engine: id, baseURL: baseURL, model: m, contextTokens: await engine.contextWindow(m))
            }
            if let localTool, !allowSmallContext, case let .local(_, _, m, window) = target,
               window < Self.minimumToolContext {
                busyMessage = nil
                await undoLoad(loadedNow)
                alert = AppAlert(
                    title: String(localized: "Context window too small"),
                    message: String(localized: "\(displayName(for: m)) gets a context window of \(window) tokens. \(localTool.displayName) needs at least \(Self.minimumToolContext) for its instructions and tools, so it would fail. Choose a model downloaded by Localia, which sets a larger window, or launch anyway."),
                    action: .init(title: String(localized: "Launch Anyway")) { [weak self] in
                        await self?.launch(folder: folder, toolID: toolID, allowSmallContext: true)
                    })
                return
            }
            if let localTool {
                do {
                    configDir = try localTool.prepareConfig(target: toolTarget(target, routedBase), folder: folder,
                                                            dir: Paths.tool(localTool.id, base: deps.appSupportBase))
                } catch {
                    busyMessage = nil
                    await undoLoad(loadedNow)
                    show(error, title: String(localized: "Could not write the \(localTool.displayName) settings"))
                    return
                }
            }
        }
        let command = tool.command(target: toolTarget(target, routedBase), profile: settings.launchProfile,
                                   configDir: configDir)
        do {
            let url: URL
            do {
                // The proxy tells sessions apart by this record; a failure must not block the launch.
                if session != nil {
                    do {
                        var window = LocaliaConstants.localContextTokens
                        if case let .local(_, _, _, w) = target { window = w }
                        try SessionAttribution.write(session: sessionID, tool: tool.displayName, folder: folder,
                                                     contextTokens: window, dir: Paths.sessions(base: deps.appSupportBase))
                    } catch {
                        log.error("Could not record the session attribution: \(error.localizedDescription)")
                    }
                }
                let script = try LaunchScriptBuilder().script(folder: folder, command: command, sessionID: sessionID,
                                                              statusDir: Paths.sessions(base: deps.appSupportBase))
                url = try TerminalLauncher.writeScript(script, sessionID: sessionID, base: deps.appSupportBase)
            } catch {
                await undoLoad(loadedNow)   // no session will ever end to unload it
                throw error
            }
            if let session {
                await tracker.begin(id: sessionID, engine: session.engine, model: session.model, folder: folder,
                                    tool: tool.displayName)
            }
            do { try await deps.terminal.open(scriptURL: url, in: settings.terminalApp) } catch {
                // No window opened: end the session record so its model can be unloaded.
                try? "1\n".write(to: url.deletingPathExtension().appendingPathExtension("done"),
                                 atomically: true, encoding: .utf8)
                await pollSessions()
                throw error
            }
            recent.add(folder)
            if session != nil { startPolling() }
            if localTool == nil, case .cloud = target, !(await deps.hasCloudLogin()) { alert = noCloudLoginAlert() }
        } catch {
            show(error, title: String(localized: "Could not open the terminal"))
        }
        busyMessage = nil
        await refreshStatus()
    }

    enum LoadOutcome: Equatable { case cancelled, loadedByLocalia, alreadyLoaded }

    /// llama.cpp and MLX serve one model at a time: loading another one would stop the server a session uses.
    /// Returns that session's model when `model` would replace it.
    private func llamaConflict(engine: EngineID, model: String) async -> ModelKey? {
        guard engine.servesOneModel else { return nil }
        return await busyKeys().first { $0.engine == engine && $0.model != model }
    }

    /// Models of tracked sessions plus llama.cpp / MLX loads in flight, minus one reservation of `own`.
    private func busyKeys(excluding own: ModelKey? = nil) async -> [ModelKey] {
        var pending = llamaPending
        if let own, let i = pending.firstIndex(of: own) { pending.remove(at: i) }
        return Array(await tracker.modelsStillInUse()) + pending
    }

    private func release(_ key: ModelKey) {
        if let i = llamaPending.firstIndex(of: key) { llamaPending.remove(at: i) }
    }

    /// Codex, OpenCode and Pi send several thousand tokens of instructions and tool schemas.
    static let minimumToolContext = 16384

    /// llama.cpp and MLX run one model at a time. Names the engine, and the tool of the session holding it
    /// when a running session does (a launch still loading has none yet).
    private func llamaBusyAlert(_ other: ModelKey) async -> AppAlert {
        let engine = Self.engineName(other.engine)
        let name = displayName(for: other.model)
        let tool = await tracker.runningSessions()
            .first { $0.engine == other.engine && $0.model == other.model }?.tool
        let message = tool.map {
            String(localized: "\(engine) runs one model at a time, and a \($0) session is using \(name). Wait for that session to end, or end it, then try again.")
        } ?? String(localized: "\(engine) runs one model at a time, and another session is using \(name). Wait for that session to end, or end it, then try again.")
        return AppAlert(title: String(localized: "\(engine) is busy"), message: message, hint: .closeOtherSession)
    }

    /// Spec 6.4. Detection is best effort (a GUI app does not see keys exported in the shell rc), so this
    /// is a note after the launch, never a reason to stop it.
    private func noCloudLoginAlert() -> AppAlert {
        AppAlert(title: String(localized: "Cloud mode needs a Claude login"),
                 message: String(localized: "No Claude login was found on this Mac, so Claude Code may ask you to log in. To work without an account, switch to local mode."),
                 action: .init(title: String(localized: "Switch to Local Mode")) { [weak self] in
                     await self?.setLocalMode(true)
                 },
                 hint: .cloudLogin)
    }

    private func engineInUse(_ id: EngineID, excluding own: ModelKey? = nil) async -> Bool {
        await busyKeys(excluding: own).contains { $0.engine == id }
    }

    /// After a load, Localia's models of this engine that are no longer resident (llama.cpp replaced them)
    /// are forgotten, so nothing later "unloads" them and stops the model that replaced them.
    private func forgetReplaced(on engine: any Engine) async {
        guard let resident = try? await engine.loadedModels() else { return }
        let names = Set(resident.map(\.name))
        loadedByLocalia = loadedByLocalia.filter { $0.engine != engine.id || names.contains($0.model) }
        loadedForShim = loadedForShim.filter { $0.engine != engine.id || names.contains($0.model) }
    }

    /// What the status shows while an engine starts: simple mode never names an engine.
    func startingMessage(for engine: EngineID) -> String {
        isSimpleMode ? String(localized: "Getting the model ready…")
                     : String(localized: "Starting \(Self.engineName(engine))…")
    }

    /// Starts the engine, warns about memory, loads the model and measures it the first time.
    private func prepareLocal(engine: any Engine, model: String) async throws -> LoadOutcome {
        busyMessage = startingMessage(for: engine.id)
        let outcome = try await loadWithMemoryCheck(engine: engine, model: model)
        guard outcome != .cancelled else { return outcome }
        // Not while another session uses the engine: the figure would be wrong and the probe would slow it down.
        if settings.measurements.tps[candidateID(for: model)] == nil,
           !(await engineInUse(engine.id, excluding: ModelKey(engine: engine.id, model: model))) {
            await measure(engine: engine, model: model)
        }
        busyMessage = nil
        return outcome
    }

    /// Starts serving, then shows the memory warning and loads the model, unless it is already resident.
    /// A resident model (e.g. loaded by the user) is neither reloaded (that would override its keep_alive)
    /// nor recorded as Localia's, so it is never unloaded.
    private func loadWithMemoryCheck(engine: any Engine, model: String) async throws -> LoadOutcome {
        try await engine.startServing()
        if ((try? await engine.loadedModels()) ?? []).contains(where: { $0.name == model }) { return .alreadyLoaded }
        if let warning = deps.memoryGuard.check(requiredGB: requiredGB(for: model, engine: engine.id), profile: profile) {
            busyMessage = nil
            guard await confirmMemory(warning) else { return .cancelled }
        }
        busyMessage = String(localized: "Loading \(displayName(for: model))…")
        try await engine.load(model, contextTokens: LocaliaConstants.localContextTokens)
        busyMessage = nil
        await forgetReplaced(on: engine)
        loadedByLocalia.insert(ModelKey(engine: engine.id, model: model))
        await pushAfterLoadChange(on: engine.id)
        return .loadedByLocalia
    }

    /// Unloads a model this launch loaded when the launch failed before any session could own it.
    private func undoLoad(_ key: ModelKey?) async {
        guard let key, loadedByLocalia.contains(key),
              !(await busyKeys(excluding: key).contains(key)),   // another session or launch on it
              let e = await registry.engine(key.engine) else { return }
        do { try await e.unload(key.model) } catch {
            log.error("unload after failed launch: \(String(describing: error), privacy: .public)")
        }
        loadedByLocalia.remove(key)
        await pushAfterLoadChange(on: key.engine)
    }

    /// Measured memory, else the estimate of a listed candidate, else the estimate saved at download,
    /// else the file size plus a margin.
    func requiredGB(for model: String, engine: EngineID, fileSizeGB: Double? = nil) -> Double {
        let id = candidateID(for: model)
        if let m = settings.measurements.memoryGB[id] { return m }
        if let c = knownCandidate(id) { return c.memoryGB }
        if let m = settings.estimatedMemoryGB[id] { return m }
        let size = fileSizeGB ?? installed.first { $0.engine == engine && $0.name == model }?.sizeGB ?? 0
        return size * 1.15
    }

    /// Records under the llmfit candidate id, with the speed ratio computed against UNSCALED estimates.
    private func measure(engine: any Engine, model: String) async {
        busyMessage = String(localized: "Measuring speed…")
        defer { busyMessage = nil }
        let key = ModelKey(engine: engine.id, model: model)
        let owned = loadedByLocalia.contains(key) || loadedForShim.contains(key)
        guard let r = try? await deps.speedMeter.measure(engine: engine, model: model, loadedByLocalia: owned) else { return }
        settings.record(model: candidateID(for: model), tps: r.tps, memoryGB: r.memoryGB,
                        unscaledEstimates: unscaledEstimates())
        recompute()
    }

    // MARK: - Sessions

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                await self.pollSessions()
                if await self.tracker.modelsStillInUse().isEmpty { self.pollTask = nil; return }
            }
        }
    }

    /// Unloads a finished session's model once no other session uses it (and only if Localia loaded it).
    func pollSessions() async {
        let finished = await tracker.pollFinished()
        guard !finished.isEmpty else { return }
        let inUse = Set(await busyKeys())   // a launch still starting on the model counts as a user
        for f in finished {
            let key = ModelKey(engine: f.engine, model: f.model)
            guard !inUse.contains(key), loadedByLocalia.contains(key),
                  let e = await registry.engine(f.engine) else { continue }
            try? await e.unload(f.model)
            loadedByLocalia.remove(key)
            await pushAfterLoadChange(on: f.engine)
        }
        await refreshStatus()
    }

    // MARK: - Menu actions

    /// `ollama run <model>`, `llama-cli -m <file> -cnv` or `mlx_lm.chat --model <dir>`, in the user's terminal.
    func chat() async {
        guard let engine = await registry.active else { return }
        await refreshInstalled()
        guard let model = chatModel(for: engine.id) else {
            alert = AppAlert(title: String(localized: "No local model"),
                             message: String(localized: "Download a model in the Models window first."))
            return
        }
        do {
            let command: ToolCommand
            switch engine {
            case let o as OllamaEngine:
                try await o.startServing()
                guard let cli = await o.cliBinary() else { throw EngineError.notInstalled }
                command = ToolCommand(executable: cli, arguments: ["run", model], environment: [:], unsetEnvironment: [])
            case let l as LlamaCppEngine:
                guard let cli = await l.cliBinary(), let file = await l.modelFileURL(model) else {
                    throw EngineError.notInstalled
                }
                command = ToolCommand(executable: cli, arguments: ["-m", file.path, "-cnv"],
                                      environment: [:], unsetEnvironment: [])
            case let m as MLXEngine:
                guard let cli = await m.cliBinary(), let dir = await m.modelDirectory(model) else {
                    throw EngineError.notInstalled
                }
                command = ToolCommand(executable: cli, arguments: ["--model", dir.path],
                                      environment: ["HF_HUB_OFFLINE": "1"], unsetEnvironment: [])
            default:
                throw EngineError.notInstalled
            }
            let id = UUID()
            let script = try LaunchScriptBuilder().script(folder: FileManager.default.homeDirectoryForCurrentUser,
                                                          command: command, sessionID: id,
                                                          statusDir: Paths.sessions(base: deps.appSupportBase))
            let url = try TerminalLauncher.writeScript(script, sessionID: id, base: deps.appSupportBase)
            try await deps.terminal.open(scriptURL: url, in: settings.terminalApp)
        } catch {
            show(error, title: String(localized: "Could not open the chat"))
        }
    }

    /// The loaded, default or last model when it is installed on `engine`, else its first installed model.
    func chatModel(for engine: EngineID) -> String? {
        let names = installed.filter { $0.engine == engine }.map(\.name)
        let loadedHere = engine == settings.activeEngine ? loaded.first?.name : nil
        return [settings.lastModel, settings.defaultModel, loadedHere].compactMap { $0 }.first(where: names.contains)
            ?? names.first
    }

    /// Takes Localia out of the user's shell before the app is deleted: local mode off (state written off,
    /// so open shells go back to the cloud) and the rc blocks removed. Safe to run more than once.
    func removeFromShell() async {
        do {
            if controller.isOn { try await controller.setOn(false) }
            try await controller.setScope(.localiaOnly)
        } catch {
            show(error, title: String(localized: "Could not remove Localia from your shell"))
        }
        // Deleting the app afterwards must leave no LaunchAgent behind: no resend may register it again.
        resendTask?.cancel()
        resendTask = nil
        await proxy.uninstall()
        acknowledgedLogSettings = nil
    }

    /// Unloads every model Localia loaded that no session still uses, and stops Localia's own llama-server
    /// (also one recorded before an app restart) when no session uses it: it holds its model while it runs.
    func freeMemory() async {
        let inUse = Set(await busyKeys())   // sessions and launches / measurements still loading
        for key in loadedByLocalia.union(loadedForShim) where !inUse.contains(key) {
            if let e = await registry.engine(key.engine) { try? await e.unload(key.model) }
            loadedByLocalia.remove(key)
            loadedForShim.remove(key)
        }
        for e in await registry.all where e.id.servesOneModel && !inUse.contains(where: { $0.engine == e.id }) {
            try? await e.stopServing()
        }
        await refreshStatus()
        await pushProxyConfig()
    }

    /// Ollama starts its server. llama-server and mlx_lm.server serve exactly one model, so starting them loads
    /// the selected model (as a launch would); without an installed model there is nothing to start.
    func startEngine() async {
        guard let e = await registry.active else { return }
        do {
            if e.id.servesOneModel {
                guard let m = selectedModel, installed.contains(where: { $0.engine == e.id && $0.name == m }) else {
                    let name = Self.engineName(e.id)
                    alert = AppAlert(title: String(localized: "No \(name) model"),
                                     message: String(localized: "\(name) starts with a model. Download one in Models, then start it again."))
                    await refreshStatus()
                    return
                }
                if let other = await llamaConflict(engine: e.id, model: m) {
                    alert = await llamaBusyAlert(other)
                    await refreshStatus()
                    return
                }
                let key = ModelKey(engine: e.id, model: m)
                llamaPending.append(key)
                defer { release(key) }
                busyMessage = startingMessage(for: e.id)
                _ = try await loadWithMemoryCheck(engine: e, model: m)
                busyMessage = nil
            } else {
                try await e.startServing()
            }
        } catch {
            busyMessage = nil
            show(error, title: String(localized: "Could not start the engine"))
        }
        await refreshStatus()
    }

    func stopEngine() async {
        guard let e = await registry.active else { return }
        if await engineInUse(e.id) {
            alert = AppAlert(title: String(localized: "Engine in use"),
                             message: String(localized: "A Claude Code session still uses this engine."))
            return
        }
        for key in loadedByLocalia.union(loadedForShim) where key.engine == e.id {
            try? await e.unload(key.model)
            loadedByLocalia.remove(key)
            loadedForShim.remove(key)
        }
        try? await e.stopServing()
        await refreshStatus()
        await pushAfterLoadChange(on: e.id)
        if activeServing {
            alert = AppAlert(title: String(localized: "Engine left running"),
                             message: String(localized: "This server was not started by Localia, so it was left running."))
        }
    }

    /// `localia://start?model=<name>` (sent by the shell shim): no UI. Any app or web page can open this URL,
    /// so only the current local model is accepted, and only if it is installed on the active engine.
    func handle(url: URL) {
        guard url.scheme == "localia", url.host == "start" else { return }
        let model = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "model" }?.value ?? ""
        Task { await handleStart(model: model) }
    }

    func handleStart(model: String) async {
        let log = self.log
        // A shim `claude` is about to use the proxy: make sure it runs (not on the model load's path).
        Task { await ensureProxy() }
        var allowed = Set([settings.lastModel].compactMap { $0 })
        if case let .local(_, _, current, _) = await controller.launchTarget() { allowed.insert(current) }
        guard !model.isEmpty, allowed.contains(model) else {
            log.notice("localia://start ignored: model is not the current local model")
            return
        }
        guard let engine = await registry.active else { log.error("localia://start: no active engine"); return }
        do {
            try await engine.startServing()
            guard let entry = try await engine.installedModels().first(where: { $0.name == model }) else {
                log.notice("localia://start ignored: model not installed on the active engine")
                return
            }
            if try await engine.loadedModels().contains(where: { $0.name == model }) { return }
            if let other = await llamaConflict(engine: engine.id, model: model) {
                log.notice("localia://start: not loading, a session uses \(other.model, privacy: .public) on \(Self.engineName(engine.id), privacy: .public)")
                return
            }
            // The shim's load owns the one-model server while it runs, like a launch does.
            let key = ModelKey(engine: engine.id, model: model)
            if engine.id.servesOneModel { llamaPending.append(key) }
            defer { if engine.id.servesOneModel { release(key) } }
            let needed = requiredGB(for: model, engine: engine.id, fileSizeGB: entry.sizeGB)
            // Headless: only a real shortfall stops the load. Heavy apps alone are worth a log line, not a block.
            if let w = deps.memoryGuard.check(requiredGB: needed, profile: profile) {
                if w.notEnoughMemory {
                    log.notice("localia://start: not loading, memory short (needs \(w.requiredGB) GB, free \(w.availableGB) GB)")
                    return
                }
                log.notice("localia://start: heavy apps open (\(w.heavyApps.joined(separator: ", "), privacy: .public))")
            }
            try await engine.load(model, contextTokens: LocaliaConstants.localContextTokens)
            await forgetReplaced(on: engine)
            loadedForShim.insert(key)
            await pushAfterLoadChange(on: engine.id)
        } catch {
            log.error("localia://start failed: \(String(describing: error), privacy: .public)")
        }
        await refreshStatus()
    }

    // MARK: - Models window actions

    func download(_ c: ModelCandidate) {
        // A search result too big for this Mac is never downloaded (it could become the default model).
        guard c.fits, downloads[c.id] == nil else { return }
        let engineID = settings.activeEngine
        // MLX downloads only a conversion known to exist (the row says so otherwise).
        // MLX never downloads a conversion the Hub said does not exist.
        if case .missing = mlxAvailability(c) { return }
        downloads[c.id] = DownloadState(candidateID: c.id, displayName: c.displayName, engine: engineID)
        downloadTasks[c.id] = Task { [weak self] in
            guard let self else { return }
            do {
                guard let engine = await self.registry.engine(engineID) else { throw EngineError.notInstalled }
                // The size is fetched only now, on the user's click (no network while browsing the list).
                if engineID != .mlx, let bytes = try? await self.deps.sizes.size(repo: c.ggufRepo, quant: c.quant) {
                    self.downloads[c.id]?.expectedBytes = bytes
                }
                if engineID == .ollama { try await engine.startServing() }
                let name = try await engine.pull(c) { done, total in
                    Task { @MainActor [weak self] in
                        self?.downloads[c.id]?.done = done
                        self?.downloads[c.id]?.total = total
                    }
                }
                self.settings.modelIDs[name] = c.id
                // Kept for the memory guard once the candidate leaves the lists (HF search cleared, catalog changed).
                self.settings.estimatedMemoryGB[c.id] = c.memoryGB
                if self.settings.defaultModel == nil { self.settings.defaultModel = name }
            } catch {
                if !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    self.show(error, title: String(localized: "Download failed"), hint: .checkConnection)
                }
            }
            self.downloads[c.id] = nil
            self.downloadTasks[c.id] = nil
            await self.refreshInstalled()
            await self.pushProxyConfig()
        }
    }

    enum MLXRepoState: Equatable { case exists, missing, unknown }

    /// How the active engine would get this candidate: MLX needs an `mlx-community` conversion.
    /// `unknown`: the Hub could not be asked (offline, rate limited); the download itself then says if it is missing.
    enum MLXAvailability: Equatable { case notMLX, checking(String), available(String), unknown(String), missing(String?) }

    func mlxAvailability(_ c: ModelCandidate) -> MLXAvailability {
        guard settings.activeEngine == .mlx else { return .notMLX }
        guard let repo = MLXRepo.repo(for: c) else { return .missing(nil) }
        switch mlxRepoState[repo] {
        case .exists?: return .available(repo)
        case .missing?: return .missing(repo)
        case .unknown?: return .unknown(repo)
        case nil: return .checking(repo)
        }
    }

    /// Asks the Hub whether the candidate's MLX conversion exists (MLX engine only). A definite answer is kept;
    /// an unknown one is asked again next time the row appears.
    func checkMLXRepo(_ c: ModelCandidate) async {
        guard settings.activeEngine == .mlx, let repo = MLXRepo.repo(for: c),
              [nil, .unknown].contains(mlxRepoState[repo]) else { return }
        switch await deps.mlxRepos.exists(repo) {
        case true?: mlxRepoState[repo] = .exists
        case false?: mlxRepoState[repo] = .missing
        case nil: mlxRepoState[repo] = .unknown
        }
    }

    func cancelDownload(_ id: String) {
        guard let task = downloadTasks[id] else { return }
        cancelledDownloads.insert(id)
        task.cancel()
    }

    /// Returns once the download of `id` has ended (installed, failed or cancelled); at once when none runs.
    func waitForDownload(_ id: String) async {
        await downloadTasks[id]?.value
    }

    /// Returns false when this delete failed (an alert says why); a row that is not deletable is skipped.
    @discardableResult
    func delete(_ row: InstalledRow) async -> Bool {
        guard row.deletable, let e = await registry.engine(row.engine) else { return true }
        if await tracker.modelsStillInUse().contains(ModelKey(engine: row.engine, model: row.name)) {
            alert = AppAlert(title: String(localized: "Model in use"),
                             message: String(localized: "A Claude Code session still uses this model."))
            return false
        }
        var deleted = true
        do {
            try await e.delete(row.name)
            loadedByLocalia.remove(ModelKey(engine: row.engine, model: row.name))
            loadedForShim.remove(ModelKey(engine: row.engine, model: row.name))
            if let id = settings.modelIDs[row.name] {
                settings.modelIDs[row.name] = nil
                // The saved estimate goes with the last served name of that model.
                if !settings.modelIDs.values.contains(id) { settings.estimatedMemoryGB[id] = nil }
            }
            if settings.defaultModel == row.name { settings.defaultModel = nil }
            if settings.lastModel == row.name { settings.lastModel = nil }
        } catch {
            deleted = false
            show(error, title: String(localized: "Could not delete the model"))
        }
        await refreshInstalled()
        await pushProxyConfig()
        return deleted
    }

    /// Simple mode's single Delete for a model: every copy Localia downloaded goes; stops at the first refusal
    /// (a session still uses it) or error, which shows its alert. An alert already on screen does not stop it.
    func deleteModel(_ rows: [InstalledRow]) async {
        for row in rows where row.deletable {
            if !(await delete(row)) { return }
        }
    }

    /// Makes `row` the model launches and chat use (reached through `choose`, the update migration and the
    /// engine switches), switching the active engine when it lives on another one. Nothing is loaded here.
    /// Refused when llama.cpp would have to serve another model than the one a session uses. Returns false
    /// when refused.
    @discardableResult
    func setDefault(_ row: InstalledRow) async -> Bool {
        if let other = await llamaConflict(engine: row.engine, model: row.name) {
            alert = await llamaBusyAlert(other)
            return false
        }
        selectingModel = row.id
        defer { selectingModel = nil }
        settings.defaultModel = row.name
        if row.engine != settings.activeEngine { await setActiveEngine(row.engine) }
        await noteModelUsed(row.name)
        await refreshInstalled()
        await refreshLaunchTarget()
        return true
    }

    /// Served name of the model a launch or chat would use on the active engine: what a local launch resolves,
    /// else the last or default model when installed there, else what chat picks.
    var selectedModel: String? {
        let active = settings.activeEngine
        let names = installed.filter { $0.engine == active }.map(\.name)
        if let m = launchModel, names.contains(m) { return m }
        return [settings.lastModel, settings.defaultModel].compactMap { $0 }.first(where: names.contains)
            ?? chatModel(for: active)
    }

    // MARK: - Model-first selection

    /// Installed engines (install state `.installed`, running or not) the person has not switched off.
    var enabledEngines: Set<EngineID> { enabledEngines(disabled: settings.disabledEngines) }

    private func enabledEngines(disabled: Set<EngineID>) -> Set<EngineID> {
        let installedEngines = Set(engineStates.compactMap { id, state -> EngineID? in
            if case .installed = state { return id }
            return nil
        })
        return installedEngines.subtracting(disabled)
    }

    /// The models the person picks from: installed models grouped across the enabled engines, each with its
    /// engines in priority order.
    var modelChoices: [ModelChoice] { modelChoices(enabled: enabledEngines) }

    private func modelChoices(enabled: Set<EngineID>) -> [ModelChoice] {
        // The stored candidate id only: `candidateID(for:)` falls back to the served name, which would give
        // every row an id and break the friendly-name grouping (and the router-equivalent rule).
        let entries = installed.map {
            ModelEntry(engine: $0.engine, name: $0.name, candidateID: settings.modelIDs[$0.name],
                       friendlyName: friendlyName(for: $0.name))
        }
        return ModelChoices.group(entries, enabled: enabled)
    }

    /// The choice holding the selected model on the active engine.
    var activeChoice: ModelChoice? {
        let active = settings.activeEngine
        guard let model = selectedModel else { return nil }
        return modelChoices.first { $0.entries.contains { $0.engine == active && $0.name == model } }
    }

    /// The entry a choice runs on: the advanced-mode override when it is enabled and has the model, else the
    /// first enabled engine in priority order.
    func resolvedEntry(_ choice: ModelChoice, enabled: Set<EngineID>? = nil) -> ModelEntry? {
        ModelChoices.resolve(choice, enabled: enabled ?? enabledEngines, override: settings.engineOverrides[choice.key])
    }

    private func row(for entry: ModelEntry) -> InstalledRow? {
        installed.first { $0.engine == entry.engine && $0.name == entry.name }
    }

    /// Picks a model: its engine is resolved, the model made the default (`setDefault`, with its llama.cpp
    /// busy check), and the engine started when it does not run. Returns false when nothing changed (refused,
    /// or nothing to run it on).
    @discardableResult
    func choose(_ choice: ModelChoice) async -> Bool {
        guard let entry = resolvedEntry(choice) else { return false }
        return await use(entry)
    }

    private func use(_ entry: ModelEntry) async -> Bool {
        guard let row = row(for: entry), await setDefault(row) else { return false }
        await serveSelected(entry)
        return true
    }

    /// Makes the engine serve `entry`: started when it does not run; llama.cpp / MLX serving another model
    /// load this one (`startEngine`: busy check, reservation and memory check, as a launch).
    private func serveSelected(_ entry: ModelEntry) async {
        await refreshStatus()
        let servesIt = !entry.engine.servesOneModel || loaded.contains { $0.name == entry.name }
        if !activeServing || !servesIt { await startEngine() }
    }

    /// Advanced mode only: an Ollama started outside Localia serves a copy of the active model while another
    /// engine runs it. Accepting makes Ollama the model's engine; simple mode keeps the priority engine.
    var externalEngineOffer: ExternalEngineOffer? {
        guard !isSimpleMode, !externalOfferDismissed, ollamaServedByOthers,
              enabledEngines.contains(.ollama), settings.activeEngine != .ollama,
              let choice = activeChoice, choice.engines.contains(.ollama) else { return nil }
        return ExternalEngineOffer(engine: .ollama, choice: choice)
    }

    func acceptExternalEngineOffer() async {
        guard let offer = externalEngineOffer else { return }
        await setOverride(offer.engine, for: offer.choice)
    }

    func dismissExternalEngineOffer() { externalOfferDismissed = true }

    /// Advanced mode "Engine" menu: `nil` is Automatic (priority order). The model is chosen again at once;
    /// a refused move (llama.cpp busy) keeps the previous override.
    func setOverride(_ engine: EngineID?, for choice: ModelChoice) async {
        let previous = settings.engineOverrides[choice.key]
        settings.engineOverrides[choice.key] = engine
        if !(await choose(choice)) { settings.engineOverrides[choice.key] = previous }
    }

    /// Settings "Engines Localia uses". The last enabled engine cannot be switched off. The active model is
    /// re-resolved on the new set of engines before the switch is stored: if the move is refused (llama.cpp
    /// busy), the switch does not happen, so a switched-off engine is never left active. A switch arriving while
    /// another is applied is ignored (Settings disables the toggles meanwhile).
    func setEngine(_ id: EngineID, enabled: Bool) async {
        // One switch at a time: a second toggle during the awaits below would read a stale engine set.
        guard !switchingEngines else { return }
        switchingEngines = true
        defer { switchingEngines = false }
        let disabled = enabled ? settings.disabledEngines.subtracting([id]) : settings.disabledEngines.union([id])
        guard disabled != settings.disabledEngines else { return }
        let nowEnabled = enabledEngines(disabled: disabled)
        if !enabled, nowEnabled.isEmpty { return }

        let oldEngine = settings.activeEngine
        let oldKey = activeChoice?.key
        let oldModel = selectedModel
        let choices = modelChoices(enabled: nowEnabled)
        // Overrides on the engine switched off do not count any more (the store voids them below).
        let overrides = settings.engineOverrides.filter { enabled || $0.value != id }
        func resolve(_ c: ModelChoice) -> ModelEntry? {
            ModelChoices.resolve(c, enabled: nowEnabled, override: overrides[c.key])
        }
        var notice: String?
        var target: ModelEntry?
        var moved = false
        if let key = oldKey, let same = choices.first(where: { $0.key == key }) {
            target = resolve(same)
        } else if oldKey != nil || !nowEnabled.contains(oldEngine), let first = choices.first {
            // The active model has no enabled engine left (or there was none, on an engine switched off).
            target = resolve(first)
        } else if !choices.isEmpty {
            // No active model on an engine that stays on: an unrelated switch moves nothing.
        } else if !enabled, !nowEnabled.contains(oldEngine) {
            notice = String(localized: "No installed model runs on the engines you chose.")
        }
        if let t = target, t.engine != oldEngine || t.name != oldModel {
            guard let row = row(for: t), await setDefault(row) else { return }
            moved = true
            if !enabled, oldEngine == id {
                notice = String(localized: "\(Self.engineName(id)) is no longer used: \(t.friendlyName) now runs on \(Self.engineName(t.engine)).")
            }
        }
        settings.setEngine(id, enabled: enabled)
        if target == nil, !nowEnabled.contains(settings.activeEngine),
           let next = EngineID.priority.first(where: nowEnabled.contains) {
            await setActiveEngine(next)   // no model left anywhere: the empty state, on an enabled engine
        }
        if let notice { modelNotice = notice }
        if moved, let t = target { await serveSelected(t) }
        await pushProxyConfig()
    }

    /// Set by `start()` while the one-time re-resolution has not been evaluated yet.
    var modelFirstPending = false
    private var modelFirstRunning = false

    /// Status poll: once the active engine answers again, its models are read and the migration retried.
    func retryModelFirstMigration() async {
        guard modelFirstPending else { return }
        guard !settings.modelFirstMigrated else { modelFirstPending = false; return }
        if unreachableEngines.contains(settings.activeEngine) {
            guard activeServing else { return }
            await refreshInstalled()
        }
        await migrateToModelFirst()
    }

    /// Once, on the first launch of the model-first version: the active model is re-resolved by the priority
    /// rule (no override is made from the old engine). When its engine moves, the new engine is started and
    /// the card says so once. Nothing happens when no model was chosen yet.
    ///
    /// When the active engine is down (a stopped Ollama at the first launch), its models cannot be read: the
    /// model is found from its stored name through its candidate id, and moved at once when an enabled engine
    /// of higher priority has it. Otherwise the marker is left unset, so the move is not lost: it is tried
    /// again by the status poll and at the next launch.
    func migrateToModelFirst() async {
        guard !settings.modelFirstMigrated, !modelFirstRunning else { return }
        let stored = [settings.lastModel, settings.defaultModel].compactMap { $0 }.first { !$0.isEmpty }
        let oldEngine = settings.activeEngine
        var choice = activeChoice
        if stored != nil, engineStates.isEmpty { return }
        if let stored, unreachableEngines.contains(oldEngine) {
            guard let found = storedChoice(stored), let entry = resolvedEntry(found),
                  Self.rank(entry.engine) < Self.rank(oldEngine), !unreachableEngines.contains(entry.engine)
            else { return }
            choice = found
        }
        modelFirstRunning = true
        defer {
            modelFirstRunning = false
            settings.modelFirstMigrated = true
            modelFirstPending = false
        }
        guard stored != nil, let choice, let entry = resolvedEntry(choice) else { return }
        guard entry.engine != oldEngine, await choose(choice) else { return }
        modelNotice = String(localized: "Localia now uses \(Self.engineName(entry.engine)), which it manages itself. \(Self.engineName(oldEngine)) stays as a backup.")
    }

    /// The choice holding the copies of a stored served name, by its candidate id (none without one).
    private func storedChoice(_ name: String) -> ModelChoice? {
        guard let id = settings.modelIDs[name], !id.isEmpty else { return nil }
        let key = ModelChoices.key(candidateID: id, friendlyName: "")
        return modelChoices.first { $0.key == key }
    }

    private static func rank(_ engine: EngineID) -> Int { EngineID.priority.firstIndex(of: engine) ?? Int.max }

    /// Whether `row` is the selected model (same engine and name).
    func isSelected(_ row: InstalledRow) -> Bool {
        row.engine == settings.activeEngine && row.name == selectedModel
    }

    /// Loads the model and measures it (again).
    func measureSpeed(_ row: InstalledRow) async {
        guard let e = await registry.engine(row.engine) else { return }
        if await engineInUse(row.engine) {
            alert = AppAlert(title: String(localized: "Engine in use"),
                             message: String(localized: "A Claude Code session is using this engine. Measure the speed once it has ended."))
            return
        }
        let key = ModelKey(engine: row.engine, model: row.name)
        if row.engine.servesOneModel { llamaPending.append(key) }
        defer { if row.engine.servesOneModel { release(key) } }
        do {
            busyMessage = startingMessage(for: e.id)
            if try await loadWithMemoryCheck(engine: e, model: row.name) != .cancelled {
                await measure(engine: e, model: row.name)
            }
        } catch {
            show(error, title: String(localized: "Could not measure the speed"))
        }
        busyMessage = nil
        await refreshInstalled()
        await refreshStatus()
    }

    // MARK: - Simple mode first run

    /// Simple mode's one-click setup. Only what is missing is done, so an existing user's setup is never
    /// changed:
    /// - a model already on the active engine: nothing is downloaded or selected, local mode is left alone;
    /// - models only on another engine: one of them is selected (the default one first), no download;
    /// - no model at all: the active engine (Ollama unless the user chose another) is installed if needed, the
    ///   recommendation's pick is downloaded, made the model Claude uses (unless the user picked another one
    ///   meanwhile) and local mode is turned on, last, once everything else worked.
    /// Claude Code is installed when missing. Every step is the existing install / download path; a failure
    /// stops the run with one plain sentence, and the cancelled download of the pick stops it quietly.
    func runSimpleSetup() async {
        if case .running = simpleSetup { return }
        alert = nil   // an older alert is not this run's failure
        simpleSetupPick = nil
        // An engine that is merely stopped still has its models: start it and read them again before deciding
        // anything (like `needsOnboarding`). Still unreachable: stop here, never download over a real setup.
        if !unreachableEngines.isEmpty {
            simpleSetup = .running(.engine)
            for id in unreachableEngines {
                if let e = await registry.engine(id) { try? await e.startServing() }
            }
            await refreshInstalled()
            guard unreachableEngines.isEmpty else {
                alert = nil
                simpleSetup = .failed(SimpleIssue(hint: .tryAgain, heavyApps: heavyApps))
                return
            }
        }
        let engineID = settings.activeEngine
        let onActive = installed.contains { $0.engine == engineID }
        let elsewhere = installed.filter { $0.engine != engineID }
        let needModel = !onActive && elsewhere.isEmpty
        simpleSetupPlan = SimpleSetupPlan(engine: needModel && !isEngineInstalled(engineID),
                                          claude: claudePath == nil, model: needModel)
        simpleSetup = .running(.engine)
        if simpleSetupPlan.engine {
            await installEngine(engineID)
            guard isEngineInstalled(settings.activeEngine), alert == nil else { return failSimpleSetup(.checkConnection) }
        }
        if simpleSetupPlan.claude {
            simpleSetup = .running(.claude)
            await installClaude()
            guard claudePath != nil, alert == nil else { return failSimpleSetup(.checkConnection) }
        }
        if !needModel {
            if !onActive {
                let row = elsewhere.first { $0.name == settings.defaultModel } ?? elsewhere[0]
                await setDefault(row)
                if alert != nil { return failSimpleSetup(.tryAgain) }
            }
            finishSimpleSetup()
            return
        }

        simpleSetup = .running(.model)
        if recommendation == nil { await refreshRecommendations() }
        guard let r = recommendation, let pick = SimplePicks.firstRunPick(r) else {
            return failSimpleSetup(recommendation?.emptyReason != nil ? .noModelFits : .tryAgain,
                                   detail: recommendationError)
        }
        simpleSetupPick = pick
        let defaultBefore = settings.defaultModel
        cancelledDownloads.remove(pick.id)
        if installedName(for: pick) == nil {
            if downloads[pick.id] == nil { download(pick) }
            // `download` refuses a model that does not fit or has no MLX version: nothing started.
            guard downloads[pick.id] != nil else {
                let refused = !pick.fits || mlxAvailability(pick).isMissing
                return failSimpleSetup(refused ? .noModelFits : .tryAgain)
            }
            await waitForDownload(pick.id)
            if cancelledDownloads.remove(pick.id) != nil {
                alert = nil
                simpleSetup = .cancelled
                return
            }
            guard let name = installedName(for: pick), alert == nil else { return failSimpleSetup(.checkConnection) }
            // The download makes it the default only when there was none: the user's own pick meanwhile stays.
            guard settings.defaultModel == defaultBefore || settings.defaultModel == name else {
                return finishSimpleSetup()
            }
        }
        if let name = installedName(for: pick),
           let row = installed.first(where: { $0.engine == settings.activeEngine && $0.name == name }) {
            await setDefault(row)
            if alert != nil { return failSimpleSetup(.tryAgain) }
        }
        if !isLocalModeOn {
            await setLocalMode(true)
            if alert != nil { return failSimpleSetup(.tryAgain) }
        }
        finishSimpleSetup()
    }

    private func finishSimpleSetup() {
        finishOnboarding()
        simpleSetup = .done
    }

    /// True while the first run works: its steps' own alerts are turned into its single plain sentence, so
    /// windows must not present them.
    var isSimpleSetupRunning: Bool {
        if case .running = simpleSetup { return true }
        return false
    }

    private func failSimpleSetup(_ hint: SimpleHint, detail: String? = nil) {
        let technical = alert.map { "\($0.title): \($0.message)" } ?? detail
        alert = nil
        simpleSetup = .failed(SimpleIssue(hint: hint, heavyApps: heavyApps, detail: technical))
    }

    func isEngineInstalled(_ id: EngineID) -> Bool {
        if case .installed = engineStates[id] ?? .notInstalled { return true }
        return false
    }

    // MARK: - Installs and updates

    func installEngine(_ id: EngineID) async {
        guard let e = await registry.engine(id) else { return }
        engineInstallProgress[id] = 0
        do {
            try await e.install { p in Task { @MainActor [weak self] in self?.engineInstallProgress[id] = p } }
        } catch {
            show(error, title: String(localized: "Could not install \(Self.engineName(id))"), hint: .checkConnection)
        }
        engineInstallProgress[id] = nil
        engineStates[id] = await e.installState()
        if case .installed = engineStates[id] ?? .notInstalled,
           case .notInstalled = engineStates[settings.activeEngine] ?? .notInstalled {
            await setActiveEngine(id)
        }
        await refreshInstalled()
    }

    /// Re-runs `install()` when a newer release exists, and only when no session uses the engine.
    func updateEngine(_ id: EngineID) async {
        guard let e = await registry.engine(id),
              case let .installed(current, managed) = engineStates[id] ?? .notInstalled, managed else { return }
        if await tracker.modelsStillInUse().contains(where: { $0.engine == id }) {
            alert = AppAlert(title: String(localized: "Engine in use"),
                             message: String(localized: "A Claude Code session still uses this engine."))
            return
        }
        guard let latest = await Self.latestEngineRelease(id) else {
            alert = AppAlert(title: String(localized: "Update check failed"),
                             message: String(localized: "Could not reach GitHub. Try again later."))
            return
        }
        guard isNewer(latest, than: current) else {
            alert = AppAlert(title: String(localized: "Up to date"),
                             message: String(localized: "\(Self.engineName(id)) \(current) is the latest version."))
            return
        }
        loadedByLocalia = loadedByLocalia.filter { $0.engine != id }
        loadedForShim = loadedForShim.filter { $0.engine != id }
        try? await e.stopServing()
        await installEngine(id)
    }

    func uninstallEngine(_ id: EngineID) async {
        guard let e = await registry.engine(id) else { return }
        if await tracker.modelsStillInUse().contains(where: { $0.engine == id }) {
            alert = AppAlert(title: String(localized: "Engine in use"),
                             message: String(localized: "A Claude Code session still uses this engine."))
            return
        }
        loadedByLocalia = loadedByLocalia.filter { $0.engine != id }
        loadedForShim = loadedForShim.filter { $0.engine != id }
        do { try await e.uninstall() } catch {
            show(error, title: String(localized: "Could not uninstall \(Self.engineName(id))"))
        }
        engineStates[id] = await e.installState()
        await refreshInstalled()
        await refreshStatus()
    }

    nonisolated static func latestEngineRelease(_ id: EngineID) async -> String? {
        let url: URL
        switch id {
        case .ollama: url = URL(string: "https://api.github.com/repos/ollama/ollama/releases/latest")!
        case .llamaCpp: url = URL(string: "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=5")!
        // mlx-lm is pinned to a tested version: it changes with Localia updates, never on its own.
        case .mlx: return MLXEngine.mlxLMVersion
        }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let one = obj as? [String: Any] { return one["tag_name"] as? String }
        return (obj as? [[String: Any]])?.compactMap { $0["tag_name"] as? String }
            .first { $0.range(of: #"^b\d+$"#, options: .regularExpression) != nil }
    }

    func installClaude() async {
        installingClaude = true
        defer { installingClaude = false }
        do { try await deps.tool.install { _ in } } catch {
            show(error, title: String(localized: "Could not install Claude Code"), hint: .checkConnection)
        }
        claudePath = await deps.tool.locate()
    }

    func updateLlmfit() async {
        updatingLlmfit = true
        defer { updatingLlmfit = false }
        do {
            let release = try await llmfit.latestRelease()
            if let current = llmfitVersion, !isNewer(release.version, than: current) {
                alert = AppAlert(title: String(localized: "Up to date"),
                                 message: String(localized: "llmfit \(current) is the latest version."))
                return
            }
            try await llmfit.install(release)
            llmfitVersion = await llmfit.version()
            await refreshRecommendations()
            // A new llmfit changes this Mac's speed constant: re-rate New on Hugging Face.
            await loadHFRecent(force: true)
        } catch {
            show(error, title: String(localized: "Could not update llmfit"))
        }
    }

    // MARK: - Offline monitor

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor [weak self] in
                guard let self, offline, self.settings.autoLocalWhenOffline, !self.controller.isOn else { return }
                do { try await self.controller.setOn(true) } catch {
                    // Background change: there may be no window, so notify once per app run.
                    guard !self.offlineAlertShown else { return }
                    self.offlineAlertShown = true
                    self.deps.notify(AppAlert(title: String(localized: "Offline, but local mode could not start"),
                                              message: self.describe(error)))
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "fr.vincentlauriat.localia.path"))
        pathMonitor = monitor
    }

    // MARK: - Helpers

    nonisolated static func engineName(_ id: EngineID) -> String {
        switch id {
        case .ollama: "Ollama"
        case .llamaCpp: "llama.cpp"
        case .mlx: "MLX"
        }
    }

    private func show(_ error: Error, title: String, hint: SimpleHint? = nil) {
        alert = AppAlert(title: title, message: describe(error), hint: hint)
    }

    func describe(_ error: Error) -> String {
        switch error {
        case LocalModeError.noEngine: return String(localized: "No engine is installed.")
        case LocalModeError.noModelInstalled: return String(localized: "No model is installed for the active engine.")
        case LocalModeError.engineUnreachable:
            return String(localized: "The engine does not answer and no model was used before. Start the engine first.")
        case EngineError.notInstalled: return String(localized: "The engine is not installed.")
        case EngineError.serverDidNotStart: return String(localized: "The engine did not start in time.")
        case let EngineError.server(m): return m
        case let EngineError.http(code): return String(localized: "The server answered HTTP \(String(code)).")
        case let EngineError.assetNotFound(what): return String(localized: "Not found: \(what)")
        case let EngineError.checksumNotFound(what): return String(localized: "No checksum published for \(what).")
        case let CodingToolError.installFailed(status, stderr):
            return String(localized: "The command failed (status \(String(status))). \(stderr)")
        default: return error.localizedDescription
        }
    }
}

/// `LocalModelSource` for the controller: the registry's active engine and AppModel's preference order.
private final class ModelSourceBridge: LocalModelSource, @unchecked Sendable {
    let registry: EngineRegistry
    @MainActor weak var model: AppModel?

    init(registry: EngineRegistry) { self.registry = registry }

    func activeEngine() async -> (any Engine)? { await registry.active }
    func preferredModels() async -> [String] {
        await MainActor.run { model?.preferredServedNames() ?? [] }
    }
}

/// What `LocalModeController` routes with: the per-engine choice, healthy only while the proxy runs and
/// no fallback is active.
@MainActor
final class RoutingSource {
    private let settings: SettingsStore
    private let proxy: any ProxyServiceControlling
    var fallback = false

    init(settings: SettingsStore, proxy: any ProxyServiceControlling) {
        self.settings = settings
        self.proxy = proxy
    }

    var resolver: RouteResolver {
        RouteResolver(routes: settings.engineRoutes, proxyHealthy: !fallback && proxy.isHealthy)
    }
}

/// "Ollama is already running on this Mac. Use it for <model>?": the engine to offer and the model it is for.
struct ExternalEngineOffer: Equatable {
    let engine: EngineID
    let choice: ModelChoice
}
