import Foundation
#if canImport(WinSDK)
import WinSDK
#endif
#if canImport(Android)
// For `kill`, `getpid`, `SIGKILL` and `pause` in the crash simulator below,
// which are C library symbols rather than Foundation ones. Same reason as
// AtomicFile: Foundation re-exports Glibc on Linux and nothing equivalent on
// Android. Added on the audit rather than on a compiler error, so if this
// target already built for Android the import is simply harmless.
import Android
#endif
import VoxScriptaCore
import VoxScriptaDSP
import VoxScriptaTranscription
import VoxScriptaLanguage
import VoxScriptaProject

/// A point at which the runner will deliberately kill the process.
///
/// A test affordance, not a feature. Crash recovery cannot be verified by
/// throwing an error — that unwinds cleanly and runs `defer` blocks, which is
/// precisely the case that already works. Only a real `SIGKILL` proves that what
/// reached the disk before the crash is enough to resume from.
public struct CrashPoint: Sendable, Equatable {
    public enum When: String, Sendable { case before, after }
    public let stage: StageKey
    public let when: When
    /// For the transcription stage: crash after this many chunks have committed.
    public let afterChunks: Int?

    public init(stage: StageKey, when: When = .after, afterChunks: Int? = nil) {
        self.stage = stage
        self.when = when
        self.afterChunks = afterChunks
    }
}

/// How a job should run.
public struct JobOptions: Sendable {
    public var transcription: TranscriptionOptions
    public var geometry: FrameGeometry
    public var clean: CleanParameters
    /// Polish settings, or `nil` to stop after CLEAN.
    public var polish: PolishParameters?
    /// Which language model the polish pass should use.
    public var polishBackend: PolishBackendPreference
    /// An explicit model folder, overriding whatever the app bundles.
    public var polishModelDirectory: URL?

    /// Keep the scratch audio and per-chunk results after a job finishes.
    ///
    /// §5 asks that intermediates be cleaned up automatically unless the user
    /// chooses otherwise, so the default is to reclaim them. For a six-hour
    /// recording that is about 1.4 GB of canonical PCM per project. Nothing in
    /// `Original/` or `Output/` is ever touched, and a reclaimed project stays
    /// openable — the transcripts are the result, the scratch work is not.
    public var keepIntermediates: Bool
    /// Test-only fault injection.
    public var crashPoint: CrashPoint?

    public init(
        transcription: TranscriptionOptions = .default,
        geometry: FrameGeometry = .default,
        clean: CleanParameters = .default,
        polish: PolishParameters? = .default,
        polishBackend: PolishBackendPreference = .automatic,
        polishModelDirectory: URL? = nil,
        keepIntermediates: Bool = false,
        crashPoint: CrashPoint? = nil
    ) {
        self.transcription = transcription
        self.geometry = geometry
        self.clean = clean
        self.polish = polish
        self.polishBackend = polishBackend
        self.polishModelDirectory = polishModelDirectory
        self.keepIntermediates = keepIntermediates
        self.crashPoint = crashPoint
    }
}

/// Progress across the whole pipeline.
public struct JobProgressReport: Sendable {
    public let state: JobState
    public let fraction: Double
    public let detail: String

    public init(state: JobState, fraction: Double, detail: String) {
        self.state = state
        self.fraction = fraction
        self.detail = detail
    }
}

/// Runs a project's pipeline, persisting after every stage so it can resume.
///
/// The runner owns the state machine. Each stage does its work, commits its
/// artifact atomically, records its input hash, and only then advances the job
/// state — so a crash at any instant leaves the project at a boundary the resume
/// planner can reason about.
public struct JobRunner: Sendable {
    private let engineFactory: @Sendable () -> any TranscriptionEngine
    private let gate: EntitlementStore

    /// - Parameter gate: the trial and subscription record consulted before
    ///   any work starts. Defaults to this machine's real one.
    ///
    ///   It is a parameter so a test can supply a record it owns. Without
    ///   that, every pipeline test would start failing three days after the
    ///   machine running them first ran the app — a suite that measures the
    ///   calendar rather than the code.
    public init(
        engineFactory: (@Sendable () -> any TranscriptionEngine)? = nil,
        gate: EntitlementStore = EntitlementStore()
    ) {
        self.engineFactory = engineFactory ?? Self.defaultEngine
        self.gate = gate
    }

    /// The recogniser used when the caller names none.
    ///
    /// Apple's where it exists, because it is the one the word error rates in
    /// this project were measured with, and whisper.cpp everywhere else —
    /// which was measured against it on the same audio before being relied on.
    public static let defaultEngine: @Sendable () -> any TranscriptionEngine = {
        #if canImport(Speech)
        // Checked at run time, not chosen at compile time. This was
        // `AppleSpeechEngine()` unconditionally on every Apple platform, which
        // meant a Mac where on-device recognition is unavailable could not
        // transcribe at all — it failed with `engineUnavailable` and no
        // alternative, while whisper.cpp sat in the same binary, linked and
        // unused. An older Mac, a VM, a managed machine with dictation turned
        // off: all of them.
        //
        // It also made CI structurally unable to test this project. GitHub's
        // macOS runners have no on-device recogniser, so ~38 test failures in
        // one run traced back to this single line.
        if AppleSpeechEngine.isUsableOnThisMachine { return AppleSpeechEngine() }
        return WhisperEngine()
        #else
        return WhisperEngine()
        #endif
    }

    /// The decoder used for the one pass that turns a source file into
    /// canonical 16 kHz mono float PCM.
    ///
    /// AVFoundation where it exists and FFmpeg everywhere else. Unlike the
    /// engines, these two are not an approximation of each other:
    /// `PortableDecoderTests` holds them to the same samples on the same files
    /// — 0 samples of offset, and 1.4e-5 peak difference on WAV — so which one
    /// ran is not something a later stage can tell.
    public static let defaultDecoder: @Sendable () -> any CanonicalDecoding = {
        #if canImport(AVFoundation)
        CanonicalDecoder()
        #else
        PortableDecoder()
        #endif
    }

    /// Languages worth probing: one locale per language the text stages
    /// support, restricted to models already on the machine, plus whatever the
    /// user actually chose.
    ///
    /// One per language rather than per locale — nine English variants would
    /// cost nine probes to learn the same thing. The user's own choice is
    /// always included even if its model is not installed yet, because asking
    /// for it is consent to fetch it.
    static func probeCandidates(for requested: String) async -> [String] {
        #if canImport(Speech)
        // Apple ships one model per locale, fetched on demand, so a locale with
        // nothing installed is not worth probing — and probing it would start a
        // download the user never asked for.
        let installed = await AppleSpeechEngine.installedLocaleIdentifiers()
        #else
        // whisper.cpp is a single multilingual model: every language the text
        // stages support is already on disk the moment the model is, so there
        // is nothing to filter by and nothing a probe could trigger.
        let installed = Set(TranscriptLanguage.allCases.flatMap(\.offeredLocales))
        #endif
        var candidates: [String] = [requested]
        for language in TranscriptLanguage.allCases {
            let already = candidates.contains {
                TranscriptLanguage(localeIdentifier: $0) == language
            }
            guard !already,
                  let match = language.offeredLocales.first(where: installed.contains)
            else { continue }
            candidates.append(match)
        }
        return candidates
    }

    /// Runs a job, and records what it cost.
    ///
    /// The measurement is a wrapper rather than a parameter threaded through
    /// the stages, for two reasons. `execute` has four successful exits — a
    /// project already complete, a polish-only resume, a clean-only resume and
    /// the full path — so "at the end of the run" is four places; and every
    /// stage boundary already emits a progress report, so wrapping the caller's
    /// closure observes the whole timeline without putting measurement code in
    /// the middle of the code being measured.
    ///
    /// Nothing is sent anywhere. See ``RunMeasurements`` for why the figures
    /// are written beside the project and left for the person who owns the
    /// device to read and choose to share.
    public func run(
        project: Project,
        options: JobOptions = JobOptions(),
        progress: @escaping @Sendable (JobProgressReport) -> Void = { _ in }
    ) async throws -> Transcript {
        let clock = StageClock()
        let watched: @Sendable (JobProgressReport) -> Void = { report in
            clock.note(report)
            progress(report)
        }

        let transcript = try await execute(project: project, options: options,
                                           progress: watched)

        // Read after the run rather than before: a full rebuild rewrites the
        // manifest, and the duration of the audio that was actually processed
        // is the one worth dividing by.
        let manifest = try? AtomicFile.readJSON(ProjectManifest.self,
                                                from: project.package.manifestURL)
        let audioSeconds = manifest?.source.duration.seconds ?? 0
        // What the interface had quoted before this run, so the report can say
        // whether the estimate a reader saw was their device's figure or the
        // reference one. Read before the new measurement overwrites it.
        let previous = RunMeasurements.polishRate(in: project.package)
        clock.record(
            project: project,
            audioSeconds: audioSeconds,
            engine: manifest?.engineID.rawValue,
            modelIdentity: engineFactory().modelIdentity,
            concurrency: manifest?.concurrency ?? options.transcription.concurrency,
            quotedRate: PolishSpeed.rate(measured: previous),
            quoteWasMeasuredHere: PolishSpeed.isMeasuredHere(previous))

        return transcript
    }

    private func execute(
        project: Project,
        options: JobOptions = JobOptions(),
        progress: @escaping @Sendable (JobProgressReport) -> Void = { _ in }
    ) async throws -> Transcript {
        // The paywall, before the source is even resolved.
        //
        // Here rather than in each interface. The SwiftUI app, the CLI and
        // the C ABI all come through this one method, and the first version
        // of this wall lived only in `vs_job_start` — which meant Mac and
        // iPhone, the platforms that can actually ship, were never behind it
        // at all. One gate, and nothing can forget to ask.
        try gate.require(.startJob)

        var options = resolved(options, for: project)
        let package = project.package
        let (sourceURL, release) = try project.resolveSource()
        defer { release() }

        // Built here rather than where transcription starts, because the hash
        // below needs to know which weights will be used. Construction loads
        // nothing — `prepare(locale:)` does that — so this costs nothing to
        // do early.
        let engine = engineFactory()

        let inputs = StageInputs(
            sourceContentHash: project.manifest.source.contentHash,
            frameGeometryDescription: "\(options.geometry.windowDuration.nanoseconds)"
                + ",\(options.geometry.hopDuration.nanoseconds),\(options.geometry.sampleRate)",
            silenceParameters: project.manifest.silenceParameters,
            chunkParameters: project.manifest.chunkParameters,
            engineID: project.manifest.engineID,
            // From the manifest, not the caller. These are part of the
            // transcription hash, so taking them from ambient defaults would make
            // simply reopening a project re-transcribe it.
            locale: project.manifest.locale,
            concurrency: project.manifest.concurrency,
            modelIdentity: engine.modelIdentity,
            cleanDescription: Self.describe(options.clean),
            polishDescription: Self.describe(options.polish))

        let plan = try await ResumePlanner().plan(for: project, inputs: inputs)

        switch plan {
        case .sourceMissing(let path):
            throw VoxScriptaError.sourceUnavailable(path: path)
        case .alreadyComplete:
            return try AtomicFile.readJSON(Transcript.self, from: package.transcriptURL)
        default:
            break
        }

        let startStage: StageKey
        var resumeChunks: Set<ChunkID>?
        switch plan {
        case .fullRebuild: startStage = .decode
        case .restart(let stage): startStage = stage
        case .resumeTranscription(let chunks):
            startStage = .transcription
            resumeChunks = Set(chunks)
        case .resumeMerge: startStage = .merge
        default: startStage = .decode
        }

        // Anything from the resume point onward is stale by definition.
        try await project.store.clearStageHashes(from: startStage)

        // Only POLISH is missing — a crash between cleaning and polishing leaves
        // exactly this. Everything upstream is valid, including the clean
        // transcript, so only the language model pass is redone.
        if startStage == .polish {
            let clean = try AtomicFile.readJSON(Transcript.self, from: package.cleanTranscriptURL)
            try await runPolishStage(project: project, modelIdentity: engine.modelIdentity,
                                     clean: clean,
                                     options: options, progress: progress)
            try await project.store.setState(.complete)
            progress(JobProgressReport(state: .complete, fraction: 1, detail: "Complete"))
            return try AtomicFile.readJSON(Transcript.self, from: package.transcriptURL)
        }

        // Only the CLEAN pass is missing — a crash between writing the verbatim
        // transcript and cleaning it leaves exactly this state. Everything
        // upstream is valid, so redo just the last, cheap, deterministic stage.
        if startStage == .clean {
            let verbatim = try AtomicFile.readJSON(Transcript.self, from: package.transcriptURL)
            let cleaned = try await runCleanStage(project: project,
                                                  modelIdentity: engine.modelIdentity,
                                                  verbatim: verbatim,
                                                  options: options, progress: progress)
            try await runPolishStage(project: project, modelIdentity: engine.modelIdentity,
                                     clean: cleaned,
                                     options: options, progress: progress)
            try await finish(project: project, options: options, progress: progress)
            return verbatim
        }

        // ── Decode ──────────────────────────────────────────────────────────
        if startStage <= .decode {
            try await advance(project, .analyzing, progress, 0.0, "Decoding audio")
            try crashIfRequested(options, .decode, .before)
            _ = try await Self.defaultDecoder().decode(
                url: sourceURL, to: package.canonicalAudioURL) { p in
                progress(JobProgressReport(state: .analyzing, fraction: p * 0.05, detail: "Decoding audio"))
            }
            try await project.store.setStageHash(.decode, to: inputs.hash(for: .decode))
            try crashIfRequested(options, .decode, .after)
        }

        // ── Analyze ─────────────────────────────────────────────────────────
        var features: FrameFeatures
        if startStage <= .analyze {
            try await advance(project, .analyzing, progress, 0.05, "Measuring audio")
            features = try await FrameAnalyzer().analyze(
                canonicalFile: package.canonicalAudioURL, geometry: options.geometry) { p in
                progress(JobProgressReport(state: .analyzing,
                                           fraction: 0.05 + p * 0.05, detail: "Measuring audio"))
            }
            try AtomicFile.write(features.serialized(), to: package.framesURL)
            // Peaks are cheap here and expensive later: the UI needs a waveform
            // the moment a project opens, long before it would want to re-read
            // the audio.
            if let peaks = try? WaveformPeaks.build(canonicalFile: package.canonicalAudioURL) {
                try? AtomicFile.writeJSON(peaks, to: package.peaksURL, formatting: [])
            }
            try await project.store.setStageHash(.analyze, to: inputs.hash(for: .analyze))
            try crashIfRequested(options, .analyze, .after)
        } else {
            features = try FrameFeatures.deserialized(from: try Data(contentsOf: package.framesURL))
        }

        let duration = features.duration

        // ── Silence ─────────────────────────────────────────────────────────
        var silenceMap: SilenceMap
        if startStage <= .silence {
            try await advance(project, .silenceProcessing, progress, 0.10, "Detecting silence")
            silenceMap = try SilenceDetector().detect(
                features: features, parameters: project.manifest.silenceParameters,
                sourceDuration: duration, parameterHash: inputs.hash(for: .silence))
            try AtomicFile.writeJSON(silenceMap, to: package.silenceMapURL)
            try await project.store.setStageHash(.silence, to: inputs.hash(for: .silence))
            try crashIfRequested(options, .silence, .after)
        } else {
            silenceMap = try AtomicFile.readJSON(SilenceMap.self, from: package.silenceMapURL)
        }

        // ── Chunking ────────────────────────────────────────────────────────
        var chunkPlan: ChunkPlan
        if startStage <= .chunking {
            try await advance(project, .chunking, progress, 0.11, "Planning chunks")
            chunkPlan = try ChunkPlanner().plan(
                silenceMap: silenceMap, parameters: project.manifest.chunkParameters,
                parameterHash: inputs.hash(for: .chunking))
            try AtomicFile.writeJSON(chunkPlan, to: package.chunkPlanURL)
            try await project.store.replaceChunkRecords(
                chunkPlan.chunks.map { ChunkRecord(id: $0.id, sequence: $0.sequence) })
            try await project.store.setStageHash(.chunking, to: inputs.hash(for: .chunking))
            try crashIfRequested(options, .chunking, .after)
        } else {
            chunkPlan = try AtomicFile.readJSON(ChunkPlan.self, from: package.chunkPlanURL)
        }

        // ── Language ────────────────────────────────────────────────────────
        // Settled before transcription rather than checked after it. Getting
        // this wrong does not produce a bad transcript, it produces an empty
        // one, and the cost of being sure is a fraction of a second: a
        // twenty-second sample across the installed languages, at 120× real
        // time.
        //
        // Only runs when the project has not already fixed a language. A
        // reopened project keeps the locale it was built with, because the
        // locale is part of the content hash and re-detecting could silently
        // invalidate completed work.
        //
        // Whatever the model said about the language is kept past this block,
        // because the check after transcription's engine is loaded needs it
        // and asking the same engine the same question twice would cost a
        // second encoder pass to learn the same thing.
        var heard: [LanguageLikelihood] = []
        if options.transcription.detectLanguage, project.manifest.detectedLocale == nil {
            let candidates = await Self.probeCandidates(for: options.transcription.locale)
            if candidates.count > 1 {
                try await advance(project, .transcribing, progress, 0.12, "Detecting language")
                let outcome = await LanguageProbe.detect(
                    in: package.canonicalAudioURL,
                    speech: silenceMap.speechRegions.map(\.range),
                    candidates: candidates,
                    options: options.transcription,
                    makeEngine: engineFactory)
                heard = outcome.likelihoods

                // The scores go into the progress line. A detection that
                // picks the wrong language is worse than none, so what it saw
                // has to be visible rather than buried.
                let summary = outcome.scores
                    .map { String(format: "%@ %dw×%.2f", $0.locale, $0.words, $0.confidence) }
                    .joined(separator: ", ")

                if let detected = outcome.locale {
                    options.transcription.locale = detected
                    // The text stages follow the detected language, not the
                    // one the project was created with.
                    options = Self.applyingLanguage(to: options)
                    try project.recordDetectedLocale(detected)
                    try await advance(project, .transcribing, progress, 0.13,
                                      "Language: \(detected) (\(summary))")
                } else {
                    // Inconclusive. The user's own setting stands, and the
                    // project is not marked as detected so a later run with
                    // more models installed can try again.
                    try await advance(project, .transcribing, progress, 0.13,
                                      "Language undetermined (\(summary))")
                }
            }
        }

        // Frozen once the language is settled: everything below runs
        // concurrently and must capture a value that cannot change under it.
        let crashPoint = options.crashPoint
        let transcription = options.transcription

        // ── Transcription ───────────────────────────────────────────────────
        try await advance(project, .transcribing, progress, 0.12, "Transcribing")
        // The pool. An engine whose calls overlap needs only the one instance
        // it already has; one whose calls queue needs an instance each, and
        // says how many it can afford — measured, not guessed. See
        // WhisperEngine.recommendedWorkers for the numbers.
        //
        // Capped by the caller's own concurrency setting, so asking for fewer
        // chunks in flight still means fewer, and never loads a model this
        // job will not use.
        let capabilities = await engine.capabilities()
        let slots = Swift.max(1, Swift.min(transcription.concurrency,
                                           capabilities.recommendedConcurrency))

        // Distinct instances only where one cannot serve several calls at
        // once. Apple's can, so every slot holds the same engine and none of
        // them waits; Whisper's cannot, so each slot needs a context of its
        // own — which is the whole cost of the pool, measured at about
        // 430 MB apiece on CPU.
        let extras: [any TranscriptionEngine] = capabilities.supportsConcurrentCalls
            ? []
            : (1..<slots).map { _ in engineFactory() }

        // Each distinct instance is prepared exactly once. Repeating the same
        // engine across slots must not load its model `slots` times.
        try await engine.prepare(locale: transcription.locale)
        for extra in extras {
            try await extra.prepare(locale: transcription.locale)
        }

        // ── Does the audio sound like the language we are about to claim? ───
        //
        // Asked on every job, not only when detection is on, because off is
        // the setting that needs it. Whisper's decoder, conditioned on a
        // language token it was handed rather than one it heard, does not fail
        // on a mismatch — it writes fluent text in the language it was asked
        // for. A VERBATIM transcript of words nobody said, reading perfectly.
        // Nothing after this point can see it: CLEAN and POLISH get internally
        // consistent prose, and the gauntlet checks a revision against that
        // prose rather than against the audio. See LanguageProbe.check.
        //
        // Placed here rather than up in the language section for one reason:
        // here the weights are already loaded for the transcription that
        // follows, so the check costs one encoder pass and no model load. Up
        // there it would have loaded a model early — on Apple's engine, where
        // `identifyLanguage` returns empty and the check cannot answer at all,
        // it could even have started a download to learn nothing.
        let languageCheck: LanguageProbe.MismatchCheck
        if heard.isEmpty {
            languageCheck = await LanguageProbe.check(
                in: package.canonicalAudioURL,
                speech: silenceMap.speechRegions.map(\.range),
                requested: transcription.locale,
                using: engine)
        } else {
            // Detection already asked this engine's head about this sample.
            languageCheck = LanguageProbe.check(heard, requested: transcription.locale)
        }
        if case .mismatch(let language) = languageCheck {
            // Before the first chunk, so someone watching a four-hour job
            // learns it at the start rather than at the end. The warning on
            // the transcript is the record; this is the courtesy.
            try await advance(project, .transcribing, progress, 0.12,
                              "Audio sounds like \(language), transcribing as "
                                  + transcription.locale)
        }
        defer {
            let releasing = [engine] + extras
            Task { for member in releasing { await member.release() } }
        }

        let pool: [any TranscriptionEngine] = capabilities.supportsConcurrentCalls
            ? Array(repeating: engine, count: slots)
            : [engine] + extras

        // Chunks already committed on a previous run are skipped, and their
        // results are read back from disk rather than recomputed.
        let records = try await project.store.loadChunkRecords()
        let completed = Set(records.filter { $0.state == .completed }.map(\.id))
        let skipped = Set(records.filter { $0.state == .failedPermanent || $0.state == .skipped }.map(\.id))
        let alreadyHandled = completed.union(skipped)

        var results: [ChunkTranscript] = []
        for record in records where record.state == .completed {
            let url = package.chunkResultURL(sequence: record.sequence)
            if let loaded = try? AtomicFile.readJSON(ChunkTranscript.self, from: url) {
                results.append(loaded)
            }
        }

        if resumeChunks != nil || !alreadyHandled.isEmpty || startStage <= .transcription {
            let total = chunkPlan.count
            let committedCount = Counter()

            let outcome = try await ChunkScheduler().run(
                plan: chunkPlan, canonicalFile: package.canonicalAudioURL,
                engines: pool, options: transcription,
                skipping: alreadyHandled,
                onChunkComplete: { transcript in
                    // The result file lands before the row, so a crash between
                    // them re-runs a chunk rather than losing one.
                    let sequence = transcript.sequence
                    let url = package.chunkResultURL(sequence: sequence)
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    let data = try encoder.encode(transcript)
                    var record = ChunkRecord(id: transcript.chunkID, sequence: sequence,
                                             state: .completed, attempts: 1)
                    record.completedAt = Date()
                    record.processingDuration = transcript.processingDuration
                    try await project.store.commitChunkResult(record, resultData: data, to: url)

                    let n = await committedCount.increment()
                    if let crash = crashPoint, crash.stage == .transcription,
                       let after = crash.afterChunks, n >= after {
                        Self.die("transcription after \(n) chunks")
                    }
                },
                progress: { done, _ in
                    progress(JobProgressReport(
                        state: .transcribing,
                        fraction: 0.12 + 0.68 * Double(done) / Double(max(total, 1)),
                        detail: "Transcribing chunk \(done) of \(total)"))
                })

            results.append(contentsOf: outcome.transcripts)
            for record in outcome.records where record.state != .completed {
                try await project.store.upsert(record)
            }
        }

        try await project.store.setStageHash(.transcription, to: inputs.hash(for: .transcription))
        try crashIfRequested(options, .transcription, .after)

        // ── Merge ───────────────────────────────────────────────────────────
        try await advance(project, .merging, progress, 0.82, "Assembling transcript")
        var transcript = try TranscriptMerger().merge(
            chunks: results, plan: chunkPlan, silenceMap: silenceMap,
            provenance: Provenance(
                engineID: engine.identifier,
                silenceParameterHash: inputs.hash(for: .silence),
                chunkParameterHash: inputs.hash(for: .chunking),
                concurrency: transcription.concurrency))

        // Before anything is written as a result, check it is one. A
        // recording in the wrong language does not make the engine fail — it
        // returns no words, and an empty transcript is otherwise
        // indistinguishable from success. This is the only place that
        // difference can still be seen.
        // The acoustic verdict first, because it is the stronger evidence and
        // because it is the only evidence in the case that matters. The text
        // check below reads the transcript, so a fluent transcript in the
        // wrong language looks right to it; this one listened to the audio.
        //
        // On `notes`, not on `segments[0].warnings`. The first version of this
        // put it on segment 0 because `warnings` was the only place a warning
        // could go, and CLEAN then deleted that segment for low confidence and
        // the note with it — on one recording leaving an empty CLEAN with
        // nothing to explain it. Decoding against the wrong language is what
        // produces low confidence, so the note had been pinned to the segment
        // its own condition was most likely to remove.
        if case .mismatch(let language) = languageCheck {
            transcript.notes.append(
                .languageLooksWrong(transcribedAs: transcription.locale, detected: language))
        }

        if let finding = LanguageDetection.diagnose(
            text: transcript.plainText(),
            locale: transcription.locale,
            speechDuration: silenceMap.speechDuration) {
            switch finding {
            case .noWordsRecognized(let locale, _):
                throw VoxScriptaError.noWordsRecognized(locale: locale)
            // Both of these describe the whole transcript, so both go on
            // `notes`. They no longer need a non-empty segment list to have
            // somewhere to live, which also means a transcript that is empty
            // for some other reason can still say why.
            case .tooFewWords(_, let words, let speechSeconds):
                transcript.notes.append(
                    .fewWordsForSpeech(words: words, speechSeconds: Int(speechSeconds)))
            case .languageMismatch(let locale, let detected, _):
                // Skipped when the acoustic check already said so, rather than
                // carrying the same note twice. The two agree in this case; it
                // is the case where only the acoustic one fires that this
                // whole path exists for.
                if languageCheck.isMismatch == false {
                    transcript.notes.append(
                        .languageLooksWrong(transcribedAs: locale, detected: detected))
                }
            }
        }

        try AtomicFile.writeJSON(transcript, to: package.transcriptURL)
        try AtomicFile.write(Data(transcript.plainText().utf8),
                             to: package.textURL(for: .verbatim))
        try await project.store.setStageHash(.merge, to: inputs.hash(for: .merge))
        try crashIfRequested(options, .merge, .after)

        let cleaned = try await runCleanStage(project: project,
                                                  modelIdentity: engine.modelIdentity,
                                                  verbatim: transcript,
                                              options: options, progress: progress)
        try crashIfRequested(options, .clean, .after)

        try await runPolishStage(project: project, modelIdentity: engine.modelIdentity,
                                     clean: cleaned,
                                 options: options, progress: progress)
        try crashIfRequested(options, .polish, .after)

        try await finish(project: project, options: options, progress: progress)
        return transcript
    }

    /// Marks the job complete and reclaims scratch storage.
    ///
    /// Reclaiming last, after every output is durable, so a failure here can only
    /// cost disk space rather than results.
    private func finish(
        project: Project,
        options: JobOptions,
        progress: @escaping @Sendable (JobProgressReport) -> Void
    ) async throws {
        try await project.store.setState(.complete)

        if !options.keepIntermediates {
            let freed = (try? project.reclaimDerivedStorage()) ?? 0
            if freed > 0 {
                Log.project.info("reclaimed \(freed / (1 << 20)) MB of intermediate files")
            }
        }
        progress(JobProgressReport(state: .complete, fraction: 1, detail: "Complete"))
    }

    /// The CLEAN pass: deterministic rules only, no model.
    ///
    /// Separate because it is also the whole of a clean-only resume, and because
    /// keeping it in one place makes it obvious that nothing here consults a
    /// language model.
    private func runCleanStage(
        project: Project,
        modelIdentity: String,
        verbatim: Transcript,
        options: JobOptions,
        progress: @Sendable (JobProgressReport) -> Void
    ) async throws -> Transcript {
        let package = project.package
        try await advance(project, .cleaning, progress, 0.92, "Cleaning transcript")

        let cleaned = try CleanProcessor().process(
            verbatim: verbatim, parameters: options.clean,
            silenceParameters: project.manifest.silenceParameters)

        try AtomicFile.writeJSON(cleaned.transcript, to: package.cleanTranscriptURL)
        try AtomicFile.write(Data(cleaned.transcript.plainText().utf8),
                             to: package.textURL(for: .clean))
        // The edit log ships alongside, so the pass is auditable rather than
        // merely claimed to be safe.
        try AtomicFile.writeJSON(cleaned.edits, to: package.cleanEditsURL)

        let inputs = try await stageInputs(for: project, options: options,
                                           modelIdentity: modelIdentity)
        try await project.store.setStageHash(.clean, to: inputs.hash(for: .clean))
        return cleaned.transcript
    }

    /// Rebuilds the stage input set from a project's manifest and options.
    /// Options with the manifest's stored transcription settings applied.
    ///
    /// A project's locale and concurrency belong to the project, exactly like its
    /// silence thresholds.
    private func resolved(_ options: JobOptions, for project: Project) -> JobOptions {
        var resolved = options
        resolved.transcription.locale = project.manifest.locale
        resolved.transcription.concurrency = project.manifest.concurrency

        // The text stages work in the language the audio was transcribed in,
        // derived here rather than left to each caller. The app set it from
        // its own settings and the CLI never set it at all, so every CLI run
        // polished Spanish with English prompts and validated it against
        // English lexicons — which is not a weakness of Spanish polish, it is
        // not having run Spanish polish.
        return Self.applyingLanguage(to: resolved)
    }

    /// A stable textual form of the clean settings, for the stage hash.
    ///
    /// Written out by hand rather than taken from `hashValue`, which Swift
    /// seeds per process and would therefore invalidate every stage on every
    /// launch.
    static func describe(_ p: CleanParameters) -> String {
        "\(p.language.rawValue),\(p.removeFillers),\(p.collapseRepetitions),"
            + "\(p.repairPunctuation),\(p.normalizeCapitalization),"
            + "\(p.terminateSentences),\(p.maximumStutterGap.nanoseconds),"
            // Every field, so that changing any of them re-runs the stage.
            // A parameter left out here is a setting that appears to do
            // nothing, which this file has already shipped once.
            + "\(p.confidenceFloor.map { String($0) } ?? "none")"
    }

    static func describe(_ p: PolishParameters?) -> String {
        guard let p else { return "none" }
        let t = p.thresholds
        return "\(p.language.rawValue),\(p.promptVersion),\(p.windowSize),"
            + "\(p.contextSentences),\(p.retryOnRejection),"
            + "\(t.maximumSemanticDistance),\(t.minimumLengthRatio),"
            + "\(t.maximumLengthRatio),\(t.minimumContentWordOverlap),"
            + "\(t.maximumContentWordInjection),\(t.perWindowPolarity)"
    }

    /// Points the text stages at the language of `options.transcription.locale`.
    ///
    /// Applied twice: once from the manifest, and again after the language
    /// probe, because the probe changes the locale and everything downstream
    /// has to follow it. Deriving it only the first time meant a detected
    /// Spanish recording was still polished with English prompts and
    /// validated against English lexicons.
    static func applyingLanguage(to options: JobOptions) -> JobOptions {
        var options = options
        guard let language = TranscriptLanguage(localeIdentifier: options.transcription.locale)
        else {
            // No lexicons for this language. Clean would apply another
            // language's filler list and polish would validate against the
            // wrong negations, so polish does not run.
            options.polish = nil
            return options
        }
        options.clean.language = language
        options.polish?.language = language
        options.polish?.promptVersion = PolishPrompt.version(for: language)
        // A language whose defences have not been measured does not get a
        // polish pass, whatever the caller asked for.
        if !PolishReadiness.isValidated(language) { options.polish = nil }
        return options
    }

    private func stageInputs(
        for project: Project, options: JobOptions, modelIdentity: String
    ) async throws -> StageInputs {
        StageInputs(
            sourceContentHash: project.manifest.source.contentHash,
            frameGeometryDescription: "\(options.geometry.windowDuration.nanoseconds)"
                + ",\(options.geometry.hopDuration.nanoseconds),\(options.geometry.sampleRate)",
            silenceParameters: project.manifest.silenceParameters,
            chunkParameters: project.manifest.chunkParameters,
            engineID: project.manifest.engineID,
            // From the manifest, not the caller. These are part of the
            // transcription hash, so taking them from ambient defaults would make
            // simply reopening a project re-transcribe it.
            locale: project.manifest.locale,
            concurrency: project.manifest.concurrency,
            modelIdentity: modelIdentity,
            cleanDescription: Self.describe(options.clean),
            polishDescription: Self.describe(options.polish))
    }

    /// Reads a produced variant back from a completed project.
    public static func transcript(
        _ variant: TranscriptVariant, from package: ProjectPackage
    ) throws -> Transcript {
        switch variant {
        case .verbatim: return try AtomicFile.readJSON(Transcript.self, from: package.transcriptURL)
        case .clean: return try AtomicFile.readJSON(Transcript.self, from: package.cleanTranscriptURL)
        case .polished:
            guard FileManager.default.fileExists(atPath: package.polishedTranscriptURL.path) else {
                throw VoxScriptaError.modelUnavailable(
                    .systemDefault,
                    reason: "this project has no polished transcript; the model may be unavailable")
            }
            return try AtomicFile.readJSON(Transcript.self, from: package.polishedTranscriptURL)
        }
    }

    /// Runs POLISHED, the only stage that involves a language model.
    ///
    /// It is also the only stage allowed to decline. If the model is unavailable
    /// — Apple Intelligence off, device ineligible, assets still downloading —
    /// the job still completes with verbatim and clean, and the reason is written
    /// to disk so a missing polished transcript is never unexplained.
    private func runPolishStage(
        project: Project,
        modelIdentity: String,
        clean: Transcript,
        options: JobOptions,
        progress: @escaping @Sendable (JobProgressReport) -> Void
    ) async throws {
        guard let parameters = options.polish else { return }
        let package = project.package

        try await advance(project, .polishing, progress, 0.94, "Polishing transcript")

        let resolved: ResolvedBackend
        do {
            resolved = try PolishBackendResolver.resolve(
                options.polishBackend, modelDirectory: options.polishModelDirectory)
        } catch {
            let reason = (error as? VoxScriptaError)?.errorDescription ?? error.localizedDescription
            try? AtomicFile.write(Data(reason.utf8), to: package.polishSkippedURL)
            Log.language.notice("polish skipped: \(reason, privacy: .public)")
            return
        }
        let host = resolved.host

        do {
            try await host.load()
            let polished = try await PolishProcessor().process(
                clean: clean, parameters: parameters, host: host,
                progress: { fraction in
                    progress(JobProgressReport(
                        state: .polishing, fraction: 0.94 + 0.05 * fraction,
                        detail: "Polishing transcript"))
                })
            await host.unload()

            try AtomicFile.writeJSON(polished.transcript, to: package.polishedTranscriptURL)
            try AtomicFile.write(Data(polished.transcript.plainText().utf8),
                                 to: package.textURL(for: .polished))
            try AtomicFile.writeJSON(polished.sentences, to: package.polishReportURL)
            try? FileManager.default.removeItem(at: package.polishSkippedURL)
            Log.language.info("polished with \(resolved.describedAs, privacy: .public)")

            let inputs = try await stageInputs(for: project, options: options,
                                           modelIdentity: modelIdentity)
            try await project.store.setStageHash(.polish, to: inputs.hash(for: .polish))
        } catch {
            await host.unload()
            let reason = (error as? VoxScriptaError)?.errorDescription ?? error.localizedDescription
            try? AtomicFile.write(Data(reason.utf8), to: package.polishSkippedURL)
            Log.language.notice("polish skipped: \(reason, privacy: .public)")
        }
    }

    // MARK: - Helpers

    private func advance(
        _ project: Project, _ state: JobState,
        _ progress: @Sendable (JobProgressReport) -> Void,
        _ fraction: Double, _ detail: String
    ) async throws {
        try Task.checkCancellation()
        try await project.store.setState(state)
        progress(JobProgressReport(state: state, fraction: fraction, detail: detail))
    }

    private func crashIfRequested(_ options: JobOptions, _ stage: StageKey, _ when: CrashPoint.When) throws {
        guard let crash = options.crashPoint, crash.stage == stage, crash.when == when,
              crash.afterChunks == nil else { return }
        Self.die("\(when.rawValue) \(stage.rawValue)")
    }

    /// Kills the process without unwinding.
    ///
    /// `SIGKILL` rather than `exit` or a thrown error: the point is to leave no
    /// opportunity for cleanup, flushes or `defer` blocks, because those are
    /// exactly what a real power loss does not give you.
    private static func die(_ context: String) -> Never {
        FileHandle.standardError.write(Data("voxscripta: simulated crash \(context)\n".utf8))
        #if os(Windows)
        // TerminateProcess is the closest thing Windows has to SIGKILL: it ends
        // the process without running handlers, flushes or `defer` blocks.
        TerminateProcess(GetCurrentProcess(), 1)
        while true { Sleep(INFINITE) }
        #else
        kill(getpid(), SIGKILL)
        // The kernel terminates the process asynchronously, so execution can
        // continue for a few instructions. Park here rather than falling through
        // to anything that might flush or clean up.
        while true { pause() }
        #endif
    }
}

/// Counts committed chunks across concurrent callbacks.
private actor Counter {
    private var value = 0
    func increment() -> Int { value += 1; return value }
}

extension StageKey: Comparable {
    public static func < (a: StageKey, b: StageKey) -> Bool {
        let order = StageKey.allCases
        return order.firstIndex(of: a)! < order.firstIndex(of: b)!
    }
}
