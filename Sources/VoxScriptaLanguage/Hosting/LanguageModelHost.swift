import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import VoxScriptaCore

/// Which local backend serves the polish pass.
public enum LanguageBackend: String, Sendable, Codable, CaseIterable {
    /// Apple's on-device system model through the Foundation Models framework.
    /// No download, no bundle weight, and it runs in a system process.
    case system
    /// Any mlx-community model through `MLXLanguageModel`. Not built yet — see
    /// ``LanguageModelHost`` for why.
    case mlx
    /// A GGUF model through llama.cpp. The portable backend: it is what
    /// POLISH runs on wherever Apple's system model does not exist, which is
    /// Android, Windows and Linux.
    case llama
}

public struct LanguageModelConfiguration: Hashable, Sendable, Codable {
    public var backend: LanguageBackend
    /// Model identifier. Ignored for `.system`.
    public var modelIdentifier: String?
    /// Zero, always, for the polish pass.
    ///
    /// The backend additionally uses greedy sampling, which is a stronger
    /// guarantee than a zero temperature: no sampling happens at all, so two runs
    /// of the same window return the same text. Verified on this machine.
    public var temperature: Double
    public var maximumContextTokens: Int

    public init(
        backend: LanguageBackend = .system,
        modelIdentifier: String? = nil,
        temperature: Double = 0,
        maximumContextTokens: Int = 4096
    ) {
        self.backend = backend
        self.modelIdentifier = modelIdentifier
        self.temperature = temperature
        self.maximumContextTokens = maximumContextTokens
    }

    public static let `default` = LanguageModelConfiguration()
}

/// Sentences either side of a window, given to the model as read-only context.
public struct PolishContext: Sendable {
    public let preceding: [String]
    public let following: [String]

    public init(preceding: [String] = [], following: [String] = []) {
        self.preceding = preceding
        self.following = following
    }
}

/// Owns the loaded language model.
///
/// - Important: This protocol is where the XPC boundary goes. V1 runs the model
///   in-process; moving a large MLX model into an XPC service later requires no
///   change above this line.
public protocol LanguageModelHosting: Sendable {
    var configuration: LanguageModelConfiguration { get }
    func isReady() async -> Bool
    func load() async throws

    /// Rewrites each sentence, returning exactly as many as it was given.
    ///
    /// Cardinality is part of the contract rather than a downstream check,
    /// because a backend that can enforce it structurally should.
    func rewrite(
        sentences: [String],
        context: PolishContext,
        instructions: String,
        language: TranscriptLanguage
    ) async throws -> [String]

    func unload() async
}

#if canImport(FoundationModels)
// Everything below belongs to Apple's Foundation Models: the dynamic schema
// and the host that drives the system model. Off those platforms POLISH runs
// on ``LlamaModelHost`` instead, which conforms to the same protocol and is
// declared above, so nothing outside this file has to know which one it got.

/// Builds a schema that admits exactly `count` sentences.
///
/// The count is a runtime value, so the schema is built dynamically rather than
/// declared with `@Generable`. This matters more than it looks: a compile-time
/// schema constrains only the *shape*, and the model merged sentences freely
/// inside it — two thirds of windows were rejected for cardinality alone, and
/// each rejection cost every sentence in its window. With
/// `minimumElements == maximumElements` the framework will not let the model
/// return the wrong number at all, so the failure mode disappears rather than
/// being caught downstream.
func rewriteSchema(count: Int, language: TranscriptLanguage = .english) throws -> GenerationSchema {
    // The description is part of what the model reads, so it is written in the
    // language of the work. An English description sitting over Spanish
    // content is one more vote for answering in English.
    let description: String
    switch language {
    case .english:
        description = "Exactly \(count) rewritten sentences, one per input sentence, in the same order."
    case .spanish:
        description = "Exactamente \(count) frases reescritas, una por cada frase de entrada, en el mismo orden, en español."
    }
    let root = DynamicGenerationSchema(
        name: "RewrittenWindow",
        properties: [.init(
            name: "sentences",
            description: description,
            schema: DynamicGenerationSchema(
                arrayOf: DynamicGenerationSchema(type: String.self),
                minimumElements: count, maximumElements: count))])
    return try GenerationSchema(root: root, dependencies: [])
}

/// The Apple on-device backend.
///
/// The MLX backend named in the architecture is deliberately not built here. It
/// requires `mlx-swift-lm`, a large dependency fetched over the network at build
/// time, which would end this project's zero-dependency, offline-buildable
/// property. The system model is sufficient for the task as designed — windows of
/// three to eight sentences, a few hundred tokens — so MLX becomes a quality tier
/// for users who want a larger model, not a prerequisite. The protocol above is
/// the seam; adding it is one conforming type.
public actor LanguageModelHost: LanguageModelHosting {
    public nonisolated let configuration: LanguageModelConfiguration
    private var session: LanguageModelSession?

    public init(configuration: LanguageModelConfiguration = .default) {
        self.configuration = configuration
    }

    public func isReady() async -> Bool {
        session != nil && SystemLanguageModel.default.isAvailable
    }

    /// Whether the on-device model can run at all, and why not when it cannot.
    ///
    /// Answered from a short-lived cache, because the question is dearer than
    /// it looks and is asked more often than it needs to be.
    ///
    /// `vs_capabilities` asks it twice in one call — once directly for
    /// `systemModelAvailable`, and once more inside
    /// `PolishBackendResolver.resolve(.automatic)` — and on a machine where
    /// the model is *not* available the query is not instant. Six tests
    /// calling `vs_capabilities` on a three-core CI runner made twelve of
    /// them, and the call exceeded its thirty-second budget and returned
    /// nothing at all. The settings screen on a Mac without Apple
    /// Intelligence was paying the same cost for the same answer.
    ///
    /// Thirty seconds rather than the process's lifetime: the answer changes
    /// when somebody turns Apple Intelligence on in System Settings, and a
    /// settings screen that kept saying "unavailable" until the app was
    /// relaunched would be wrong in the one direction that matters. Half a
    /// minute is shorter than the trip to System Settings and back.
    public static func availability() -> Result<Void, VoxScriptaError> {
        if let cached = AvailabilityCache.shared.current() { return cached }
        let answer = query()
        AvailabilityCache.shared.store(answer)
        return answer
    }

    private static func query() -> Result<Void, VoxScriptaError> {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .success(())
        case .unavailable(let reason):
            let explanation = switch reason {
            case .deviceNotEligible:
                "this Mac does not support on-device language models"
            case .appleIntelligenceNotEnabled:
                "Apple Intelligence is turned off in System Settings"
            case .modelNotReady:
                "the on-device model is still downloading or preparing"
            @unknown default:
                "the on-device model is unavailable"
            }
            return .failure(.modelUnavailable(.systemDefault, reason: explanation))
        }
    }

    /// One answer, briefly remembered.
    ///
    /// A lock rather than an actor: the callers are synchronous — a resolver,
    /// a wire encoder and a settings view — and making this `await` would
    /// force every one of them to become async for a cached Bool.
    private final class AvailabilityCache: @unchecked Sendable {
        static let shared = AvailabilityCache()
        private let lock = NSLock()
        private var answer: Result<Void, VoxScriptaError>?
        private var taken: ContinuousClock.Instant?
        private let lifetime = Duration.seconds(30)

        func current() -> Result<Void, VoxScriptaError>? {
            lock.lock()
            defer { lock.unlock() }
            guard let answer, let taken,
                  taken.duration(to: .now) < lifetime else { return nil }
            return answer
        }

        func store(_ answer: Result<Void, VoxScriptaError>) {
            lock.lock()
            defer { lock.unlock() }
            self.answer = answer
            self.taken = .now
        }

        /// For tests, which must not inherit a neighbour's answer.
        func forget() {
            lock.lock()
            defer { lock.unlock() }
            answer = nil
            taken = nil
        }
    }

    /// Drops the remembered availability. Tests only.
    public static func forgetAvailability() { AvailabilityCache.shared.forget() }

    public func load() async throws {
        guard configuration.backend == .system else {
            throw VoxScriptaError.modelUnavailable(
                ModelID(backend: configuration.backend.rawValue,
                        identifier: configuration.modelIdentifier ?? "unspecified"),
                reason: "the MLX backend is not built in this version; use the system model")
        }
        if case .failure(let error) = Self.availability() { throw error }
        // A session is created per window rather than reused, so context cannot
        // accumulate across windows and push against the 4096-token limit.
        session = LanguageModelSession(instructions: "")
    }

    public func unload() async { session = nil }

    public func rewrite(
        sentences: [String],
        context: PolishContext,
        instructions: String,
        language: TranscriptLanguage = .english
    ) async throws -> [String] {
        guard !sentences.isEmpty else { return [] }
        if case .failure(let error) = Self.availability() { throw error }

        let session = LanguageModelSession(instructions: instructions)
        // Built by assignment rather than through the initializer, and that is
        // not a style choice. Apple renamed the initializer's first label
        // between SDKs — Xcode 26.6 takes `sampling:` and 27.2 takes
        // `samplingMode:` — so either spelling compiles on one machine and
        // fails on the other. CI runs 26.6 and this project is developed on
        // 27.2, which is how `swift build` passed locally while every CI run
        // since 24 November failed on this line.
        //
        // The *property* kept its name through that rename: it is `sampling`
        // in both. Assigning it is therefore the one spelling both SDKs
        // accept, and it needs no version check — there is nothing to key one
        // on anyway, since both ship the identical Swift 6.3.3 compiler and
        // differ only in the SDK.
        var options = GenerationOptions()
        // Greedy rather than a zero temperature: no sampling at all, so the
        // same window returns the same text on every run.
        options.sampling = .greedy
        options.temperature = configuration.temperature
        options.maximumResponseTokens = Self.responseBudget(for: sentences)

        do {
            let response = try await session.respond(
                to: Self.prompt(sentences: sentences, context: context, language: language),
                schema: try rewriteSchema(count: sentences.count, language: language),
                options: options)
            return try response.content.value([String].self, forProperty: "sentences")
        } catch let error as LanguageModelSession.GenerationError {
            throw Self.translate(error)
        } catch {
            throw VoxScriptaError.modelUnavailable(.systemDefault, reason: error.localizedDescription)
        }
    }

    // MARK: - Prompting

    /// Builds the window prompt.
    ///
    /// Surrounding sentences are supplied so a pronoun or a clause reference can
    /// be resolved, and are labelled explicitly as not-to-be-rewritten. Without
    /// them the model tends to expand pronouns into names it has to guess at,
    /// which the entity check then rejects.
    /// Built in the language being worked in.
    ///
    /// These labels used to be English whatever the content was, and the
    /// imperative sat immediately before the sentences — the strongest signal
    /// in the whole prompt. Spanish instructions above it were not enough: the
    /// model answered in English, every rewrite scored as unrelated text
    /// (distances of 1.3 against a 0.72 threshold, zero content words
    /// surviving), and the gauntlet correctly rejected nearly all of it. The
    /// stage looked broken when it was being asked the wrong question.
    static func prompt(sentences: [String], context: PolishContext,
                       language: TranscriptLanguage = .english) -> String {
        let labels = Labels(language)
        var parts: [String] = []
        if !context.preceding.isEmpty {
            parts.append(labels.contextBefore + "\n"
                         + context.preceding.joined(separator: "\n"))
        }
        parts.append(labels.rewrite(sentences.count) + "\n"
                     + sentences.enumerated()
                        .map { "\($0.offset + 1). \($0.element)" }
                        .joined(separator: "\n"))
        if !context.following.isEmpty {
            parts.append(labels.contextAfter + "\n"
                         + context.following.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    struct Labels {
        let contextBefore: String
        let contextAfter: String
        let rewrite: (Int) -> String

        init(_ language: TranscriptLanguage) {
            switch language {
            case .english:
                contextBefore = "CONTEXT BEFORE (do not rewrite, do not return):"
                contextAfter = "CONTEXT AFTER (do not rewrite, do not return):"
                rewrite = { "REWRITE THESE \($0) SENTENCE(S), returning exactly \($0):" }
            case .spanish:
                contextBefore = "CONTEXTO ANTERIOR (no lo reescribas, no lo devuelvas):"
                contextAfter = "CONTEXTO POSTERIOR (no lo reescribas, no lo devuelvas):"
                rewrite = { "REESCRIBE ESTAS \($0) FRASES EN ESPAÑOL, devolviendo exactamente \($0):" }
            }
        }
    }

    /// Generous but bounded: polish should be about as long as its input.
    static func responseBudget(for sentences: [String]) -> Int {
        let words = sentences.reduce(0) { $0 + $1.split(separator: " ").count }
        return Swift.max(128, Swift.min(2048, words * 3))
    }

    private static func translate(_ error: LanguageModelSession.GenerationError) -> VoxScriptaError {
        switch error {
        case .exceededContextWindowSize:
            .contextWindowExceeded(tokens: 0, limit: 4096)
        case .guardrailViolation:
            .validationRejected(reasons: ["the model's safety guardrail refused this passage"])
        default:
            .modelUnavailable(.systemDefault, reason: String(describing: error))
        }
    }
}
#endif
