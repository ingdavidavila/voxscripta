import Foundation
import VoxScriptaCore

/// What an engine can do. The scheduler consults this instead of special-casing
/// engine identities, so adding Parakeet in V2 changes no scheduling code.
public struct EngineCapabilities: Hashable, Sendable {
    public let supportsWordTimestamps: Bool
    public let supportsDiarization: Bool
    /// Locales the engine can transcribe. Apple covers roughly 30; Whisper 100+.
    public let supportedLocales: Set<String>
    /// Longest span the engine accepts in one call, or `nil` for no limit.
    public let maximumChunkDuration: MediaTime?

    /// Whether one instance can serve several `transcribe` calls at once.
    ///
    /// This is the difference between the two shipped engines, and getting it
    /// wrong costs either correctness or throughput.
    ///
    /// ``AppleSpeechEngine`` says true: it builds its analyzer per call and
    /// awaits it, so the actor is released at every suspension and calls
    /// genuinely overlap. One instance serves the whole plan.
    ///
    /// ``WhisperEngine`` says false: `whisper_full` is a synchronous C call
    /// with no suspension inside it, so an actor method holds the actor for
    /// the entire inference. Several tasks against one instance do not run in
    /// parallel — they queue. Parallelism there needs an instance each.
    /// Whether one prepared engine can serve several locales.
    ///
    /// True when the locale is chosen per `transcribe` call, so a caller that
    /// needs more than one language — the language probe — can hold one engine
    /// instead of one per language. False is the safe answer and the default:
    /// an engine built around a locale must be rebuilt to change it.
    public let localeSelectedPerCall: Bool
    public let supportsConcurrentCalls: Bool

    /// How many calls this engine should have in flight, measured rather than
    /// assumed. Scheduling takes the smaller of this and the caller's setting.
    public let recommendedConcurrency: Int

    public init(
        supportsWordTimestamps: Bool,
        supportsDiarization: Bool = false,
        supportedLocales: Set<String>,
        maximumChunkDuration: MediaTime? = nil,
        supportsConcurrentCalls: Bool = true,
        recommendedConcurrency: Int = 4,
        localeSelectedPerCall: Bool = false
    ) {
        self.localeSelectedPerCall = localeSelectedPerCall
        self.supportsConcurrentCalls = supportsConcurrentCalls
        self.recommendedConcurrency = Swift.max(1, recommendedConcurrency)
        self.supportsWordTimestamps = supportsWordTimestamps
        self.supportsDiarization = supportsDiarization
        self.supportedLocales = supportedLocales
        self.maximumChunkDuration = maximumChunkDuration
    }
}

/// Per-run transcription settings (§29).
public struct TranscriptionOptions: Hashable, Sendable {
    public var locale: String
    public var requestWordTimestamps: Bool
    /// How many chunks may be in flight at once.
    ///
    /// Defaults to 4, set from measurement on an M5 rather than from reasoning.
    /// The expectation going in was that 1 would win — Neural Engine inference
    /// looked like a serialized resource that concurrency would only contend for.
    /// The benchmark said otherwise: transcription of an 8-minute file took
    /// 4.74 s at concurrency 1, 2.72 s at 2, and 2.14 s at 4, flattening to
    /// 1.99 s at 8 and regressing at 12.
    ///
    /// The reason is the same property that makes the Apple engine attractive for
    /// memory: it runs in a system process, which pipelines requests across
    /// clients and keeps model memory out of this app entirely. Peak footprint
    /// rose only from 11 MB to 14 MB across the same sweep.
    ///
    /// 4 is chosen over 8 because it captures all but 7% of the benefit at
    /// two-thirds of the memory.
    ///
    /// - Note: Output is deterministic at a fixed concurrency, but *not*
    ///   identical across different values — the shared service segments slightly
    ///   differently under concurrent load. Resume therefore has to reuse the
    ///   concurrency a job started with, which is why it is recorded in
    ///   ``Provenance``.
    public var concurrency: Int
    public var maxAttemptsPerChunk: Int
    /// Work out the language from the audio instead of trusting `locale`.
    ///
    /// On by default, because the alternative failed silently: a recording in
    /// a language the app was not set to produced an empty transcript that
    /// looked like a finished one. Restricted to models already installed, so
    /// detection never triggers a download.
    public var detectLanguage: Bool

    public init(
        locale: String = TranscriptLanguage.defaultLocaleIdentifier,
        requestWordTimestamps: Bool = true,
        concurrency: Int = 4,
        maxAttemptsPerChunk: Int = 3,
        detectLanguage: Bool = true
    ) {
        self.locale = locale
        self.requestWordTimestamps = requestWordTimestamps
        self.concurrency = Swift.max(1, concurrency)
        self.maxAttemptsPerChunk = Swift.max(1, maxAttemptsPerChunk)
        self.detectLanguage = detectLanguage
    }

    public static let `default` = TranscriptionOptions()
}

/// One chunk's result, before merging.
public struct ChunkTranscript: Sendable, Codable {
    public let chunkID: ChunkID
    public let sequence: Int
    public let segments: [TranscriptSegment]
    public let engineID: EngineID
    /// Wall-clock time the engine took, recorded for the benchmark harness.
    public let processingDuration: TimeInterval

    public init(
        chunkID: ChunkID,
        sequence: Int,
        segments: [TranscriptSegment],
        engineID: EngineID,
        processingDuration: TimeInterval
    ) {
        self.chunkID = chunkID
        self.sequence = sequence
        self.segments = segments
        self.engineID = engineID
        self.processingDuration = processingDuration
    }
}

/// A local speech-to-text engine.
///
/// The scheduler talks only to this protocol. `SpeechTranscriber` is the default
/// implementation and WhisperKit the multilingual alternate; adding Parakeet for
/// diarization in V2 means writing one conforming type and nothing else.
///
/// - Important: Every implementation must be fully local. There is no code path
///   in VoxScripta that sends audio off the machine, and the app ships without the
///   network entitlement so the sandbox enforces it (§26).
public protocol TranscriptionEngine: Sendable {
    var identifier: EngineID { get }

    /// Which weights this engine will actually use, as a stable string.
    ///
    /// Part of the transcription stage hash, and the reason it exists: the
    /// hash recorded `engineID` — "whisper.cpp" — and nothing about *which*
    /// model. Swapping ggml-base for ggml-small left every cached chunk
    /// looking valid, so a resumed job would mix the two models' output in
    /// one transcript and a model comparison would measure the cache.
    ///
    /// Non-isolated and cheap, because it is read before any engine is
    /// prepared and before a model is loaded. An engine that owns no weights
    /// — or whose weights are the operating system's — says so rather than
    /// returning something arbitrary.
    nonisolated var modelIdentity: String { get }

    /// What the engine can do.
    ///
    /// Async because discovery is a real query against the OS — the set of
    /// locales an engine supports is not a compile-time fact, and pretending
    /// otherwise would mean either blocking or lying about it.
    func capabilities() async -> EngineCapabilities

    /// Loads models and downloads OS-managed assets if needed.
    func prepare(locale: String) async throws

    /// Transcribes one span of the canonical audio file.
    func transcribe(
        _ range: SampleRange,
        in canonicalFile: URL,
        options: TranscriptionOptions
    ) async throws -> [TranscriptSegment]

    /// Releases model resources. Called before the language phase loads its own.
    func release() async

    /// See the default implementation below for what an empty answer means.
    func identifyLanguage(_ range: SampleRange,
                          in canonicalFile: URL) async throws -> [LanguageLikelihood]
}

/// How likely a language is, as the engine itself judges it.
///
/// Distinct from ``LanguageProbe/Score``, which counts words a transcription
/// produced. This is a model's own answer rather than an inference from how
/// much text came out, and the two are not comparable: a word count is
/// evidence about a language, a probability is a claim about it.
public struct LanguageLikelihood: Sendable, Hashable {
    public let locale: String
    /// The model's probability for this language, in `0...1`.
    public let probability: Double

    public init(locale: String, probability: Double) {
        self.locale = locale
        self.probability = probability
    }
}

public extension TranscriptionEngine {
    /// Engines with no weights of their own, and test doubles, need say
    /// nothing. An empty identity contributes nothing to the hash, which
    /// leaves those engines behaving exactly as they did.
    nonisolated var modelIdentity: String { "" }

    /// What language the engine thinks this audio is in.
    ///
    /// Empty means the engine cannot tell — not that it is unsure — and the
    /// caller should fall back to inferring it. Apple's recogniser has no
    /// language identifier, so it returns empty and ``LanguageProbe`` probes
    /// by transcribing instead; Whisper's weights carry a language head and
    /// answer directly.
    ///
    /// Defaulted rather than required so that adding it broke no engine and no
    /// test double.
    func identifyLanguage(_ range: SampleRange,
                          in canonicalFile: URL) async throws -> [LanguageLikelihood] { [] }
}
