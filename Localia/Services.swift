import AppKit
import Foundation
import LocaliaCore

// App-side seams. Core types that are already protocols (Engine, CodingTool, ShellShimming) are used
// directly; these cover the concrete core types AppModel needs to fake in tests.

/// Opens a launch script in a terminal app. `TerminalLauncher` conforms.
protocol TerminalOpening: Sendable {
    func open(scriptURL: URL, in app: TerminalApp) async throws
}

extension TerminalLauncher: TerminalOpening {}

/// Measures generation speed and resident memory of a loaded model. `SpeedMeter` conforms.
protocol SpeedMeasuring: Sendable {
    func measure(engine: any Engine, model: String, loadedByLocalia: Bool) async throws -> (tps: Double, memoryGB: Double)
}

extension SpeedMeter: SpeedMeasuring {}

/// Source of llmfit rows, so tests never run llmfit.
protocol RecommendationRowsProviding: Sendable {
    func rows(profile: MachineProfile) async throws -> [LlmfitRow]
}

/// Runs the bundled (or updated) llmfit binary.
struct LlmfitRowsProvider: RecommendationRowsProviding {
    let binary: @Sendable () -> URL

    func rows(profile: MachineProfile) async throws -> [LlmfitRow] {
        try await LlmfitClient(binary: binary())
            .recommend(poolGB: 2 * profile.totalRAMGB, contextTokens: LocaliaConstants.localContextTokens)
    }
}

/// Download size lookup (bytes). `HFManifest` is the live implementation.
protocol DownloadSizing: Sendable {
    func size(repo: String, quant: String) async throws -> Int64
}

extension HFManifest: DownloadSizing {}

/// Hugging Face GGUF listings (recent from trusted providers, search), so tests never hit the network.
protocol HFCataloging: Sendable {
    func recent(_ ctx: HFCatalogContext) async throws -> [HFCatalogEntry]
    func search(_ query: String, _ ctx: HFCatalogContext) async throws -> [HFCatalogEntry]
}

extension HFCatalog: HFCataloging {}

/// Whether an MLX repo exists on the Hub (nil: could not ask), so tests never hit the network.
protocol MLXRepoChecking: Sendable {
    func exists(_ repo: String) async -> Bool?
}

extension MLXRepoResolver: MLXRepoChecking {}

/// Reads no usage at all.
struct InertUsageReader: UsageReading {
    func dailyTotals(since: Date) throws -> [DailyTotal] { [] }
    func requests(since: Date, limit: Int) throws -> [RequestRecord] { [] }
    func sessions() throws -> [SessionSummary] { [] }
    func content(for id: UUID) throws -> RecordedContent? { nil }
}

/// Everything AppModel composes. `live()` wires the real core types; tests pass fakes.
struct AppDependencies {
    var settings: SettingsStore
    var engines: [any Engine]
    /// Backing store of `EngineRegistry` (kept in sync with `settings.activeEngine`).
    var registryDefaults: UserDefaults
    /// App-only flags (onboarding done).
    var appDefaults: UserDefaults
    var tool: any CodingTool
    var shim: any ShellShimming
    var terminal: any TerminalOpening
    var availableTerminals: @Sendable () -> [TerminalApp]
    var speedMeter: any SpeedMeasuring
    var memoryGuard: MemoryGuard
    var freeMemoryGB: @Sendable () -> Double
    var rows: any RecommendationRowsProviding
    var sizes: any DownloadSizing
    var hfCatalog: any HFCataloging
    var profile: MachineProfile
    /// Replaces `~/Library/Application Support` (sessions, scripts); nil in the app.
    var appSupportBase: URL?
    /// Isolated Claude Code config for light local sessions.
    var claudeConfigDir: URL
    var llmfit: LlmfitManager
    /// Best-effort: is there a Claude login for cloud sessions (spec 6.4)? Only ever a hint.
    var hasCloudLogin: @Sendable () async -> Bool
    /// Shows an alert raised by background work (no window to attach it to).
    var notify: @MainActor (AppAlert) -> Void
    /// Codex, OpenCode, Pi: offered in local mode only.
    var localTools: [any LocalCodingTool] = []
    /// MLX candidates map to `mlx-community` repos; this says which exist.
    var mlxRepos: any MLXRepoChecking = MLXRepoResolver()
    /// The Localia proxy LaunchAgent. The inert default is never healthy, so engines are reached directly.
    var proxy: any ProxyServiceControlling = InertProxyService()
    /// The usage the proxy recorded. The inert default reads as empty, so tests never touch the real store.
    var usage: any UsageReading = InertUsageReader()
    /// How often, while local mode is on, the app asks the router where it sends requests (the menu-bar icon).
    var routePollInterval: Duration = .seconds(10)
    /// The route poll restarts a failing MLX at most this often.
    var engineRestartInterval: Duration = .seconds(60)
    /// When the route poll and the last service check disagree, the poll checks the service again at most this
    /// often.
    var proxyRecheckInterval: Duration = .seconds(30)

    @MainActor
    static func live() -> AppDependencies {
        let settingsDefaults = UserDefaults(suiteName: SettingsStore.suiteName) ?? .standard
        // The test host runs `live()` too: never settle into the developer's real defaults.
        if !AppDelegate.isRunningTests {
            settleActiveEngine(settings: settingsDefaults, app: .standard, registry: .standard)
        }
        let settings = SettingsStore(defaults: settingsDefaults)
        let shimDir = Paths.shell()
        let llmfit = LlmfitManager(bundled: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/llmfit"))
        let launcher = TerminalLauncher()
        return AppDependencies(
            settings: settings,
            engines: [OllamaEngine(), LlamaCppEngine(), MLXEngine()],
            registryDefaults: .standard,
            appDefaults: .standard,
            tool: ClaudeCodeTool(),
            shim: ShellShim(rcFiles: ShellShim.defaultRcFiles(), shimDir: shimDir),
            terminal: launcher,
            availableTerminals: { launcher.availableApps() },
            speedMeter: SpeedMeter(),
            memoryGuard: MemoryGuard(),
            freeMemoryGB: MemoryGuard.systemAvailableGB,
            rows: LlmfitRowsProvider(binary: { llmfit.binary }),
            sizes: HFManifest(),
            hfCatalog: HFCatalog(),
            profile: .current(),
            appSupportBase: nil,
            claudeConfigDir: Paths.claudeConfig(),
            llmfit: llmfit,
            hasCloudLogin: {
                // File read off the main actor; read only.
                await Task.detached(priority: .utility) {
                    let env = ProcessInfo.processInfo.environment
                    let dir = env["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
                        ?? FileManager.default.homeDirectoryForCurrentUser
                    return ClaudeCodeTool.hasCloudLogin(claudeJSON: dir.appendingPathComponent(".claude.json"),
                                                        environment: env)
                }.value
            },
            notify: { a in
                let alert = NSAlert()
                alert.messageText = a.title
                alert.informativeText = a.message
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            },
            localTools: [CodexTool(), OpenCodeTool(), PiTool()],
            proxy: ProxyServiceManager(),
            usage: UsageStoreReader.live())
    }

    /// Before anything else reads or writes the settings (the registry writes its key at launch): a first launch
    /// on a fresh Mac stores llama.cpp, a Mac where an earlier Localia ran keeps Ollama when no engine was stored.
    static func settleActiveEngine(settings: UserDefaults, app: UserDefaults, registry: UserDefaults) {
        let priorLaunch = app.bool(forKey: AppModel.onboardingDoneKey) || registry.object(forKey: EngineRegistry.defaultsKey) != nil
        SettingsStore.settleActiveEngine(in: settings, priorLaunch: priorLaunch)
    }
}

/// The llmfit binary: an update installed under `AppSupport/engines/llmfit/` wins over the bundled copy.
struct LlmfitManager: Sendable {
    let bundled: URL
    var appSupportBase: URL? = nil

    var updatedBinary: URL { Paths.engines(base: appSupportBase).appendingPathComponent("llmfit/llmfit") }

    var binary: URL {
        FileManager.default.isExecutableFile(atPath: updatedBinary.path) ? updatedBinary : bundled
    }

    func version() async -> String? {
        guard let r = try? await Shell().run(binary, ["--version"], env: nil, timeout: 10), r.status == 0 else { return nil }
        return Self.parseVersion(String(decoding: r.stdout, as: UTF8.self))
    }

    static func parseVersion(_ text: String) -> String? {
        text.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression).map { String(text[$0]) }
    }

    struct Release: Sendable { let version: String; let archive: URL; let checksum: URL }

    /// Latest GitHub release with a macOS asset for this architecture and its `.sha256` file.
    func latestRelease(session: URLSession = .shared) async throws -> Release {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/AlexsJones/llmfit/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, _) = try await session.data(for: req)
        struct R: Decodable {
            struct A: Decodable { let name: String; let browser_download_url: URL }
            let tag_name: String; let assets: [A]
        }
        let r = try JSONDecoder().decode(R.self, from: data)
        #if arch(arm64)
        let triple = "aarch64-apple-darwin"
        #else
        let triple = "x86_64-apple-darwin"
        #endif
        let name = "llmfit-\(r.tag_name)-\(triple).tar.gz"
        guard let archive = r.assets.first(where: { $0.name == name })?.browser_download_url,
              let sum = r.assets.first(where: { $0.name == name + ".sha256" })?.browser_download_url,
              let version = Self.parseVersion(r.tag_name)
        else { throw EngineError.assetNotFound(name) }
        return Release(version: version, archive: archive, checksum: sum)
    }

    /// Downloads, verifies (SHA-256) and installs the release; the bundled copy is never modified.
    func install(_ release: Release, session: URLSession = .shared) async throws {
        let (sumData, _) = try await session.data(from: release.checksum)
        guard let sha = String(decoding: sumData, as: UTF8.self)
            .split(whereSeparator: { $0 == " " || $0.isNewline }).first.map(String.init),
              sha.count == 64 else { throw EngineError.checksumNotFound(release.checksum.lastPathComponent) }
        let dir = updatedBinary.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = dir.deletingLastPathComponent().appendingPathComponent("llmfit.staging", isDirectory: true)
        let archive = dir.deletingLastPathComponent().appendingPathComponent("llmfit-update.tar.gz")
        defer { try? fm.removeItem(at: archive); try? fm.removeItem(at: staging) }
        let downloader = Downloader()
        _ = try await downloader.download(release.archive, to: archive, sha256: sha) { _, _ in }
        try? fm.removeItem(at: staging)
        try await downloader.extractTarGz(archive, into: staging)
        guard let en = fm.enumerator(at: staging, includingPropertiesForKeys: nil),
              let bin = en.compactMap({ $0 as? URL }).first(where: { $0.lastPathComponent == "llmfit" })
        else { throw EngineError.assetNotFound("llmfit binary") }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.moveItem(at: bin, to: updatedBinary)
    }
}

/// Dotted numeric version comparison ("1.1.20" < "1.2.0"); non-digits are ignored.
func isNewer(_ candidate: String, than current: String) -> Bool {
    func parts(_ s: String) -> [Int] {
        s.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }
    let a = parts(candidate), b = parts(current)
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
        if x != y { return x > y }
    }
    return false
}
