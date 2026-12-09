import Foundation
import VoxScriptaCore
import VoxScriptaTranscription
import VoxScriptaPipeline

/// Which recogniser `--engine` asks for.
///
/// This existed in the help text and nowhere else: `--engine <id>` was printed
/// by `voxscripta-cli --help` and read by no code at all, while the pipeline
/// called `JobRunner.defaultEngine()` unconditionally. A documented option
/// that does nothing is worse than an undocumented one, because the person who
/// passes it believes they changed something.
///
/// It is worth having for two reasons beyond honesty. whisper.cpp is already
/// compiled into the macOS build — `WhisperEngine` has no platform gate and
/// `CWhisper` is not Apple-gated — so a Mac could always have run the same
/// recogniser Windows, Linux and Android ship, and had no way to ask. And a
/// test whose subject is not recognition should not be forced to use a
/// recogniser at all: `CrashRecoveryTests` tests resume, reclaim and rebuild
/// semantics, and on a machine without on-device speech it failed 25 times
/// because no transcript was ever produced to resume. That is a test measuring
/// the wrong thing, not a broken feature.
enum EngineChoice {

    /// The engines `--engine` accepts.
    ///
    /// Declared twice so that `mock` is not merely unreachable in a release
    /// build but absent from it: a name that exists in the binary is a name
    /// somebody finds. The same reason `EntitlementStore.debugOverride()` is
    /// compiled out rather than guarded at runtime.
    #if DEBUG
    enum Kind: String, CaseIterable { case apple, whisper, whisperkit, mock }
    #else
    enum Kind: String, CaseIterable { case apple, whisper, whisperkit }
    #endif

    /// Validates `--engine` once, before any work starts.
    ///
    /// Returns nil when nothing was asked for, which leaves the platform
    /// default in place rather than this file having an opinion about it.
    ///
    /// - Throws: naming every accepted value. An unknown engine is refused
    ///   rather than quietly replaced: someone who asked for a specific
    ///   recogniser and silently got another would measure the wrong thing
    ///   with no way to tell.
    static func parse(_ requested: String?) throws -> Kind? {
        guard let requested, !requested.isEmpty else { return nil }
        guard let kind = Kind(rawValue: requested.lowercased()) else {
            // ioFailure(path: "<args>") is how this tool already refuses an
            // unknown --format. A new error case would be more precise and
            // would also oblige every interface to word it in two languages,
            // for a message only a command line ever shows.
            throw VoxScriptaError.ioFailure(path: "<args>",
                reason: "no such engine: \(requested) — \(accepted)")
        }
        #if !canImport(Speech)
        if kind == .apple {
            throw VoxScriptaError.ioFailure(path: "<args>",
                reason: "--engine apple needs Apple's Speech framework, which this build has none of")
        }
        #endif
        return kind
    }

    /// A factory for `JobRunner`, or nil to leave its default alone.
    ///
    /// `JobRunner` takes `engineFactory` and the pipeline calls it per job, so
    /// the choice has to arrive as a closure rather than an instance — which
    /// is also why `parse` happens first: a closure cannot throw, and a bad
    /// engine name must fail before a project is created, not during it.
    static func factory(_ requested: String?)
        throws -> (@Sendable () -> any TranscriptionEngine)? {
        guard let kind = try parse(requested) else { return nil }
        return { kind.engine() }
    }

    /// The engine itself, for the one path that builds one directly.
    static func make(_ requested: String?) throws -> any TranscriptionEngine {
        guard let kind = try parse(requested) else { return JobRunner.defaultEngine() }
        return kind.engine()
    }

    /// What `--engine` takes, from the same list `parse` accepts, so the
    /// message cannot drift from the behaviour.
    static var accepted: String {
        "accepted: " + Kind.allCases.map(\.rawValue).joined(separator: ", ")
    }
}

extension EngineChoice.Kind {
    func engine() -> any TranscriptionEngine {
        switch self {
        case .apple:
            #if canImport(Speech)
            return AppleSpeechEngine()
            #else
            // `parse` refuses this before anything calls it; the branch exists
            // because the compiler needs one, not because it can be reached.
            return WhisperEngine()
            #endif
        case .whisper:
            return WhisperEngine()
        case .whisperkit:
            // Still a Phase 0 placeholder, and it says so when prepared rather
            // than when named: refusing it here would hide that the name is
            // real and the implementation is scheduled.
            return WhisperKitEngine()
        #if DEBUG
        case .mock:
            return DeterministicEngine()
        #endif
        }
    }
}

#if DEBUG
/// A recogniser that recognises nothing and is predictable about it.
///
/// For tests whose subject is the pipeline rather than speech: crash recovery,
/// cancellation, resume. It emits words derived from a chunk's position, so a
/// transcript is reproducible to the character and an assertion about resuming
/// is an assertion about resuming.
///
/// Compiled out of release builds entirely — the same reason
/// `EntitlementStore.debugOverride()` is, and enforced the same way. An engine
/// that fabricates transcripts must not be reachable in anything that ships,
/// whatever flags are passed to it.
///
/// `VOXSCRIPTA_MOCK_CHUNK_MS` sets the per-chunk delay, default 150 ms. The
/// delay is the point, not an accident: a job that finishes instantly cannot
/// be interrupted, and a crash-recovery test needs a job long enough to kill
/// in the middle of. `CancellationTests` fails on CI for exactly this reason —
/// every chunk completes before the cancellation lands, so "stopped early"
/// cannot be observed on a fast enough machine.
private actor DeterministicEngine: TranscriptionEngine {
    nonisolated let identifier = EngineID.mock
    nonisolated let modelIdentity = "deterministic"

    private let perChunk: Duration = {
        let ms = ProcessInfo.processInfo.environment["VOXSCRIPTA_MOCK_CHUNK_MS"]
            .flatMap(Int.init) ?? 150
        return .milliseconds(max(0, ms))
    }()

    func capabilities() async -> EngineCapabilities {
        EngineCapabilities(supportsWordTimestamps: true, supportedLocales: [TranscriptLanguage.defaultLocaleIdentifier])
    }

    func prepare(locale: String) async throws {}
    func release() async {}

    func transcribe(
        _ range: SampleRange,
        in canonicalFile: URL,
        options: TranscriptionOptions
    ) async throws -> [TranscriptSegment] {
        if perChunk > .zero { try await Task.sleep(for: perChunk) }

        let startTime = MediaTime(samples: range.start, sampleRate: CanonicalFormat.sampleRate)
        let duration = MediaTime(samples: range.count, sampleRate: CanonicalFormat.sampleRate)
        // Derived from the sample offset rather than a counter: the scheduler
        // may run chunks in any order and a resumed job starts partway
        // through, so a counter would renumber the same audio differently on
        // the second run and a resume test would compare two transcripts that
        // never agreed.
        let sequence = Int(startTime.seconds.rounded())

        let wordCount = max(1, Int(duration.seconds * 2))
        let step = duration.seconds / Double(wordCount)
        var words: [Word] = []
        for i in 0..<wordCount {
            let wordStart = startTime + .seconds(Double(i) * step)
            words.append(Word(text: "c\(sequence)w\(i)",
                              originalStart: wordStart,
                              originalEnd: wordStart + .seconds(step * 0.8),
                              confidence: 0.9))
        }
        return [TranscriptSegment(
            originalStart: startTime,
            originalEnd: startTime + duration,
            text: words.map(\.text).joined(separator: " "),
            words: words,
            confidence: 0.9)]
    }
}
#endif
