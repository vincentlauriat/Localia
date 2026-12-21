import Foundation

/// One tool session, folded from its logged requests.
public struct SessionSummary: Equatable, Sendable, Identifiable {
    /// The session identifier.
    public var id: String
    public var tool: String?
    public var folder: String?
    public var engine: EngineID
    /// Distinct models, in order of first use.
    public var models: [String]
    public var start: Date
    public var end: Date
    public var requests: Int
    /// Nil when no request of the session reported the count.
    public var inputTokens: Int?
    public var outputTokens: Int?

    public init(id: String, tool: String?, folder: String?, engine: EngineID, models: [String],
                start: Date, end: Date, requests: Int, inputTokens: Int?, outputTokens: Int?) {
        self.id = id; self.tool = tool; self.folder = folder; self.engine = engine; self.models = models
        self.start = start; self.end = end; self.requests = requests
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
    }

    /// Merges the parts of each session, newest session first. A part covers the requests of one session that
    /// share engine, model, tool and folder. Its start is its first request, so the parts in start order give
    /// the first known values and the models in order of first use, as `group` does from the requests.
    static func merge(_ parts: [SessionSummary]) -> [SessionSummary] {
        Dictionary(grouping: parts, by: \.id).compactMap { _, group -> SessionSummary? in
            let ordered = group.sorted { $0.start < $1.start }
            guard var session = ordered.first else { return nil }
            for part in ordered.dropFirst() {
                session.tool = session.tool ?? part.tool
                session.folder = session.folder ?? part.folder
                for model in part.models where !session.models.contains(model) { session.models.append(model) }
                session.end = max(session.end, part.end)
                session.requests += part.requests
                session.inputTokens = sum(session.inputTokens, part.inputTokens)
                session.outputTokens = sum(session.outputTokens, part.outputTokens)
            }
            return session
        }
        .sorted { ($0.end, $0.id) > ($1.end, $1.id) }
    }

    /// Nil only when both counts are unknown.
    private static func sum(_ a: Int?, _ b: Int?) -> Int? {
        guard let a, let b else { return a ?? b }
        return a + b
    }

    /// Groups records by session, newest session first. The reference `UsageStore.sessions()` is tested against.
    public static func group(_ records: [RequestRecord]) -> [SessionSummary] {
        Dictionary(grouping: records, by: \.session).compactMap { id, group -> SessionSummary? in
            let ordered = group.sorted { $0.start < $1.start }
            guard let first = ordered.first else { return nil }
            var models: [String] = []
            for case let model? in ordered.map(\.model) where !models.contains(model) { models.append(model) }
            let inputs = ordered.compactMap(\.usage.input)
            let outputs = ordered.compactMap(\.usage.output)
            return SessionSummary(
                id: id,
                tool: ordered.lazy.compactMap(\.tool).first,
                folder: ordered.lazy.compactMap(\.folder).first,
                engine: first.engine, models: models, start: first.start,
                end: ordered.map { $0.start.addingTimeInterval(Double($0.durationMs) / 1000) }.max() ?? first.start,
                requests: ordered.count,
                inputTokens: inputs.isEmpty ? nil : inputs.reduce(0, +),
                outputTokens: outputs.isEmpty ? nil : outputs.reduce(0, +))
        }
        .sorted { ($0.end, $0.id) > ($1.end, $1.id) }
    }
}
