import Foundation
import VoxScriptaCore
import VoxScriptaDSP
import VoxScriptaTranscription
import VoxScriptaLanguage
import VoxScriptaProject
import VoxScriptaPipeline
import VoxScriptaLanguage
import VoxScriptaExport
import VoxScriptaBench

/// Headless driver for the pipeline.
///
/// This exists so every stage can be exercised, tested and benchmarked without the
/// app — which is what makes the crash-recovery suite possible (Phase 3 drives
/// `SIGKILL` at each state through this binary) and keeps the benchmark harness
/// free of UI timing noise.
///
/// Argument parsing is hand-rolled rather than pulled from a package, so the whole
/// scaffold builds offline with no dependency resolution. If the surface grows past
/// a handful of flags, swift-argument-parser is the natural replacement.
@main
struct CLI {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            exit(EXIT_FAILURE)
        }
        args.removeFirst()

        do {
            switch command {
            case "analyze":   try await runAnalyze(args)
            case "transcribe": try await runTranscribe(args)
            case "bench":     try await runBench(args)
            case "bench-polish": try await runPolishBenchmark(args)
            case "wer":       try runWER(args)
            case "accuracy":  try await runAccuracy(args)
            case "run":       try await runProject(args)
            case "export":    try runExport(args)
            case "render-audio": try await runRenderAudio(args)
            case "clean":     try await runClean(args)
            case "version", "--version", "-v":
                print("voxscripta \(VoxScripta.version)")
            case "help", "--help", "-h":
                printUsage()
            default:
                FileHandle.standardError.write(Data("Unknown command: \(command)\n\n".utf8))
                printUsage()
                exit(EXIT_FAILURE)
            }
        } catch let error as VoxScriptaError {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    // MARK: - Commands

    /// Decode, analyse, detect silence, and emit a chunk plan.
    static func runAnalyze(_ args: [String]) async throws {
        let opts = Options(args)
        guard let path = opts.positional.first else {
            throw VoxScriptaError.ioFailure(path: "<none>", reason: "no input file given")
        }
        let url = URL(filePath: path)
        let json = opts.flag("json")

        var parameters = SilenceParameters.default
        if let v = opts.value("silence-threshold").flatMap(Float.init) { parameters.marginDB = v }
        if let v = opts.value("min-silence").flatMap(Double.init) {
            parameters.minSilenceDuration = .seconds(v)
        }
        if let v = opts.value("pad-lead").flatMap(Double.init) { parameters.padLead = .seconds(v) }
        if let v = opts.value("pad-trail").flatMap(Double.init) { parameters.padTrail = .seconds(v) }

        var chunkParameters = ChunkParameters.default
        if let v = opts.value("chunk-max").flatMap(Double.init) {
            chunkParameters.maxDuration = .seconds(v)
            chunkParameters.targetDuration = .seconds(v * 0.8)
            chunkParameters.minDuration = .seconds(v * 0.4)
        }

        let scratch = URL(filePath: NSTemporaryDirectory())
            .appending(path: "voxscripta-analyze-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let canonical = scratch.appending(path: "canonical.f32")

        let decoder = JobRunner.defaultDecoder()
        let format = try await decoder.probe(url: url)
        let clock = ContinuousClock()

        if !json { log("Analyzing \(url.lastPathComponent)…") }

        let decodeTime = try await clock.measure {
            _ = try await decoder.decode(url: url, to: canonical) { p in
                if !json { progressBar("Decoding", p) }
            }
        }
        if !json { endProgress() }

        var features: FrameFeatures!
        let analyzeTime = try await clock.measure {
            features = try await FrameAnalyzer().analyze(canonicalFile: canonical, geometry: .default) { p in
                if !json { progressBar("Measuring", p) }
            }
        }
        if !json { endProgress() }

        let hash = "\(parameters.hashValue)"
        let duration = features.duration

        var map: SilenceMap!
        let silenceTime = try clock.measure {
            map = try SilenceDetector().detect(
                features: features, parameters: parameters,
                sourceDuration: duration, parameterHash: hash)
        }

        var plan: ChunkPlan!
        let planTime = try clock.measure {
            plan = try ChunkPlanner().plan(
                silenceMap: map, parameters: chunkParameters, parameterHash: hash)
        }

        let footprint = (try? MemoryFootprint.current()) ?? 0

        if json {
            try emitJSON(url: url, format: format, map: map, plan: plan, footprint: footprint)
        } else {
            report(url: url, format: format, map: map, plan: plan, footprint: footprint,
                   timings: [("decode", decodeTime), ("measure", analyzeTime),
                             ("silence", silenceTime), ("plan", planTime)])
        }
    }

    // MARK: - Output

    private static func emitJSON(
        url: URL, format: AudioFormatDescription,
        map: SilenceMap, plan: ChunkPlan, footprint: Int64
    ) throws {
        struct Output: Encodable {
            struct Region: Encodable { let start: Double; let end: Double; let meanDB: Float }
            struct Chunk: Encodable {
                let sequence: Int
                let originalStart: Double
                let originalEnd: Double
                let processedStart: Double
                let processedEnd: Double
                let boundary: String
                let overlapLead: Double
            }
            let file: String
            let sourceSampleRate: Double
            let sourceChannels: Int
            let duration: Double
            let speechDuration: Double
            let speechFraction: Double
            let speechRegions: [Region]
            let chunks: [Chunk]
            let hardCuts: Int
            let peakFootprintBytes: Int64
        }

        let out = Output(
            file: url.lastPathComponent,
            sourceSampleRate: format.sampleRate,
            sourceChannels: format.channelCount,
            duration: map.sourceDuration.seconds,
            speechDuration: map.speechDuration.seconds,
            speechFraction: map.speechFraction,
            speechRegions: map.speechRegions.map {
                .init(start: $0.range.start.seconds, end: $0.range.end.seconds,
                      meanDB: $0.meanEnergyDB)
            },
            chunks: plan.chunks.map {
                .init(sequence: $0.sequence,
                      originalStart: $0.originalRange.start.seconds,
                      originalEnd: $0.originalRange.end.seconds,
                      processedStart: $0.processedRange.start.seconds,
                      processedEnd: $0.processedRange.end.seconds,
                      boundary: boundaryLabel($0.boundaryKind),
                      overlapLead: $0.overlapLead.seconds)
            },
            hardCuts: plan.hardCutCount,
            peakFootprintBytes: footprint
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(out), as: UTF8.self))
    }

    private static func report(
        url: URL, format: AudioFormatDescription,
        map: SilenceMap, plan: ChunkPlan, footprint: Int64,
        timings: [(String, Duration)]
    ) {
        let pct = Int((map.speechFraction * 100).rounded())
        print("""

        \(url.lastPathComponent)
          source      \(Int(format.sampleRate)) Hz, \(format.channelCount == 1 ? "mono" : "\(format.channelCount) ch")
          duration    \(map.sourceDuration)
          speech      \(map.speechDuration)  (\(pct)% of the recording)
          regions     \(map.speechRegions.count)
          chunks      \(plan.count)  (\(plan.hardCutCount) hard cut\(plan.hardCutCount == 1 ? "" : "s"))
          footprint   \(footprint / (1 << 20)) MB
        """)

        print("\n  chunks")
        for chunk in plan.chunks.prefix(20) {
            let kind = boundaryLabel(chunk.boundaryKind)
            let overlap = chunk.overlapLead > .zero
                ? "  +\(String(format: "%.1f", chunk.overlapLead.seconds))s overlap" : ""
            print(String(format: "    %3d  %@ → %@   %@%@",
                         chunk.sequence, "\(chunk.originalRange.start)",
                         "\(chunk.originalRange.end)", kind, overlap))
        }
        if plan.count > 20 { print("    … \(plan.count - 20) more") }

        print("\n  timings")
        for (name, d) in timings {
            print(String(format: "    %-10@ %.3fs", name as NSString, d.elapsedSeconds))
        }
        print("")
    }

    /// One label for a boundary, shared by the JSON and human output paths.
    private static func boundaryLabel(_ kind: BoundaryKind) -> String {
        switch kind {
        case .silence(let gap): "silence \(String(format: "%.2f", gap.seconds))s"
        case .hardCut: "hard cut"
        case .endOfMedia: "end of media"
        }
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    private static func progressBar(_ label: String, _ fraction: Double) {
        let width = 24
        let filled = Int(fraction * Double(width))
        let bar = String(repeating: "█", count: filled)
            + String(repeating: "░", count: width - filled)
        let line = String(format: "\r  %@ %@ %3d%%", label as NSString, bar as NSString,
                          Int(fraction * 100))
        FileHandle.standardError.write(Data(line.utf8))
    }

    private static func endProgress() {
        FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
    }

    /// The whole pipeline, ending in one merged transcript.
    static func runTranscribe(_ args: [String]) async throws {
        let opts = Options(args)
        guard let path = opts.positional.first else {
            throw VoxScriptaError.ioFailure(path: "<none>", reason: "no input file given")
        }
        let result = try await runPipeline(url: URL(filePath: path), opts: opts, quiet: opts.flag("json"))

        if let output = opts.value("out") {
            try result.transcript.plainText().write(to: URL(filePath: output),
                                                    atomically: true, encoding: .utf8)
            log("Wrote \(output)")
        } else {
            print(result.transcript.plainText())
        }

        if !opts.flag("json") {
            let gaps = result.transcript.segments.filter { $0.warnings.contains(.transcriptionGap) }
            log("")
            log("  segments   \(result.transcript.segments.count)")
            log("  words      \(result.transcript.wordCount)")
            if !gaps.isEmpty { log("  gaps       \(gaps.count) chunk(s) could not be transcribed") }
            log("  total      \(String(format: "%.1fs", result.totalSeconds))")
        }
    }

    /// Transcribes a recording and compares it word by word to a known script.
    ///
    /// The point of this command is the word-by-word list rather than the
    /// rate. Every other accuracy figure in this project comes from
    /// synthesized speech, where the speaker reads the script exactly and any
    /// difference is the recogniser's. A person misreads, hesitates, and says
    /// "the" where the page says "a" — so a rate alone cannot be acted on,
    /// because it mixes two causes with different remedies. The list can:
    /// "quarter → courter" is the engine, "a → the" is the reader.
    static func runAccuracy(_ args: [String]) async throws {
        let opts = Options(args)
        guard opts.positional.count == 2 else {
            throw VoxScriptaError.ioFailure(
                path: "<args>",
                reason: "usage: voxscripta-cli accuracy <recording> <reference.txt> "
                      + "[--locale es-ES] [--json]")
        }
        let audio = URL(filePath: opts.positional[0])
        let referenceURL = URL(filePath: opts.positional[1])
        let reference = try String(contentsOf: referenceURL, encoding: .utf8)
        let locale = opts.value("locale") ?? TranscriptLanguage.defaultLocaleIdentifier
        let language = TranscriptLanguage(localeIdentifier: locale) ?? .english
        let json = opts.flag("json")

        let result = try await runPipeline(url: audio, opts: opts, quiet: json)
        let hypothesis = result.transcript.plainText()

        let wer = WordErrorRate.measure(reference: reference, hypothesis: hypothesis,
                                        language: language)
        let cer = CharacterErrorRate.measure(reference: reference, hypothesis: hypothesis,
                                             language: language)
        let operations = Alignment.align(reference: reference, hypothesis: hypothesis,
                                         language: language)

        if json {
            struct Report: Encodable {
                let locale: String
                let audioSeconds: Double
                let wallSeconds: Double
                let wer: WERResult
                let cer: CERResult
                let differences: [String]
                let hypothesis: String
            }
            let report = Report(
                locale: locale, audioSeconds: result.duration.seconds,
                wallSeconds: result.totalSeconds, wer: wer, cer: cer,
                differences: Alignment.differences(operations).map { "\($0.kind): \($0.text)" },
                hypothesis: hypothesis)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
            return
        }

        print("")
        print("REAL SPEECH · \(audio.lastPathComponent) · \(locale)")
        // `duration` is the recording; `totalSeconds` is how long the
        // pipeline took. Reporting the second as the first made a 122-second
        // file read as 1.8 seconds of audio.
        print(String(format: "  %.1fs of audio, %d reference words, transcribed in %.1fs",
                     result.duration.seconds, wer.referenceWords, result.totalSeconds))
        print("")
        print(String(format: "  word error rate      %5.2f%%   (S%d D%d I%d)",
                     wer.rate * 100, wer.substitutions, wer.deletions, wer.insertions))
        print(String(format: "  character error rate %5.2f%%",
                     cer.rate * 100))
        // The gap between the two is diagnostic, and saying so beats expecting
        // the reader to remember: a high word rate with a low character rate
        // is spelling, the reverse is hearing.
        if wer.rate > 0, cer.rate > 0 {
            let ratio = wer.rate / cer.rate
            print(String(format: "  ratio %.1f×  — %@", ratio,
                         ratio > 4 ? "near-misses: mostly spelling and word boundaries"
                                   : "whole words wrong: mostly mishearing"))
        }

        let differences = Alignment.differences(operations)
        print("")
        if differences.isEmpty {
            print("  no differences at all.")
        } else {
            print("  every difference, in order. A misreading looks like a")
            print("  plausible other word; a mishearing usually does not:")
            print("")
            for difference in differences {
                print("    \(difference.kind.prefix(3))  \(difference.text)")
            }
        }
        print("")
        print("  Compare against Docs/ARCHITECTURE.md, which reports 1.3% English")
        print("  and 0.7% Spanish on these same passages read by a synthesizer.")
    }

    /// Runs the pipeline repeatedly across concurrency settings and reports timings.
    static func runBench(_ args: [String]) async throws {
        let opts = Options(args)
        guard let path = opts.positional.first else {
            throw VoxScriptaError.ioFailure(path: "<none>", reason: "no input file given")
        }
        let url = URL(filePath: path)

        let levels = (opts.value("concurrency") ?? "1,2,4")
            .split(separator: ",").compactMap { Int($0) }
        var reports: [BenchmarkReport] = []

        for level in levels {
            log("── concurrency \(level) ─────────────────────────────")
            var o = opts
            o.set("concurrency", String(level))
            let result = try await runPipeline(url: url, opts: o, quiet: true)

            let stages = result.timings.map { name, seconds in
                StageMeasurement(
                    stage: name, wallTime: seconds, peakFootprint: result.peakFootprint,
                    realTimeFactor: seconds > 0 ? result.duration.seconds / seconds : nil)
            }
            let report = BenchmarkReport(
                sourceDuration: result.duration,
                sourceByteSize: result.sourceBytes,
                engineID: .appleSpeech, modelID: nil, concurrency: level,
                stages: stages, totalWallTime: result.totalSeconds,
                peakFootprint: result.peakFootprint, hardware: hardwareName())
            reports.append(report)

            let rtf = result.totalSeconds > 0 ? result.duration.seconds / result.totalSeconds : 0
            log(String(format: "   total %.1fs   %.1f× real time   peak %d MB",
                       result.totalSeconds, rtf, result.peakFootprint / (1 << 20)))
            for (name, seconds) in result.timings {
                log(String(format: "     %-12@ %7.2fs", name as NSString, seconds))
            }
        }

        if opts.flag("json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(reports), as: UTF8.self))
        } else if reports.count > 1 {
            log("")
            log("  fastest: concurrency \(reports.min { $0.totalWallTime < $1.totalWallTime }.map(\.concurrency) ?? 1)")
        }
    }

    /// Compares a transcript against a known reference.
    static func runWER(_ args: [String]) throws {
        let opts = Options(args)
        guard opts.positional.count == 2 else {
            throw VoxScriptaError.ioFailure(
                path: "<args>", reason: "usage: voxscripta-cli wer <reference.txt> <hypothesis.txt>")
        }
        let reference = try String(contentsOf: URL(filePath: opts.positional[0]), encoding: .utf8)
        let hypothesis = try String(contentsOf: URL(filePath: opts.positional[1]), encoding: .utf8)
        let language = opts.value("locale").flatMap(TranscriptLanguage.init(localeIdentifier:))
            ?? .english
        let result = WordErrorRate.measure(reference: reference, hypothesis: hypothesis,
                                           language: language)

        if opts.flag("json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
        } else {
            print(result.description)
            print(String(format: "  accuracy %.2f%%", result.accuracy * 100))
        }
    }

    /// Creates or resumes a project, running the pipeline to a transcript.
    ///
    /// Unlike `transcribe`, this persists every stage, so an interrupted run
    /// picks up where it stopped instead of starting over.
    static func runProject(_ args: [String]) async throws {
        let opts = Options(args)
        guard let projectPath = opts.value("project") else {
            throw VoxScriptaError.ioFailure(
                path: "<args>", reason: "--project <directory> is required")
        }
        let projectURL = URL(filePath: projectPath)
        let store = ProjectStore()
        let quiet = opts.flag("quiet") || opts.flag("json")

        let project: Project
        if FileManager.default.fileExists(atPath: projectURL.appending(path: "manifest.json").path) {
            project = try await store.open(at: projectURL)
            if !quiet { log("Resuming \(projectURL.lastPathComponent)") }
        } else {
            guard let audioPath = opts.positional.first else {
                throw VoxScriptaError.ioFailure(
                    path: "<args>", reason: "an audio file is required to create a project")
            }
            var silence = SilenceParameters.default
            if let v = opts.value("silence-threshold").flatMap(Float.init) { silence.marginDB = v }
            var chunking = ChunkParameters.default
            if let v = opts.value("chunk-max").flatMap(Double.init) {
                chunking.maxDuration = .seconds(v)
                chunking.targetDuration = .seconds(v * 0.8)
                chunking.minDuration = .seconds(v * 0.4)
            }
            let decoder = JobRunner.defaultDecoder()
            project = try await store.create(
                from: URL(filePath: audioPath), at: projectURL,
                policy: opts.flag("copy") ? .copy : .reference,
                silence: silence, chunking: chunking,
                // Same reason as the app and the FFI: the default recorded
                // Apple's recogniser whichever engine really ran. It now
                // records the engine this run will actually use, which is what
                // the resume hash is compared against — a project created
                // claiming Apple and resumed with whisper would reuse chunks
                // produced by a different recogniser.
                engine: (try EngineChoice.make(opts.value("engine"))).identifier,
                locale: opts.value("locale") ?? TranscriptLanguage.defaultLocaleIdentifier,
                concurrency: opts.value("concurrency").flatMap(Int.init) ?? 4,
                probe: { url in
                    (try await decoder.probe(url: url), try decoder.duration(of: url))
                })
            if !quiet { log("Created \(projectURL.lastPathComponent)") }
        }

        var options = JobOptions()
        if let v = opts.value("concurrency").flatMap(Int.init) { options.transcription.concurrency = v }
        if let v = opts.value("locale") { options.transcription.locale = v }
        options.keepIntermediates = opts.flag("keep-intermediates")
        if let raw = opts.value("polish-backend"),
           let backend = PolishBackendPreference(rawValue: raw) {
            options.polishBackend = backend
        }
        options.polishModelDirectory = opts.value("model").map { URL(filePath: $0) }
        if let raw = opts.value("crash-at"), let stage = StageKey(rawValue: raw) {
            options.crashPoint = CrashPoint(
                stage: stage,
                afterChunks: opts.value("crash-after-chunks").flatMap(Int.init))
        }

        // The engine the run will really use, validated before the project
        // was created. nil leaves JobRunner's platform default in place.
        let factory = try EngineChoice.factory(opts.value("engine"))
        _ = try await JobRunner(engineFactory: factory).run(project: project, options: options) { report in
            if !quiet { progressBar(report.detail, report.fraction) }
        }
        if !quiet { endProgress() }

        let variant = TranscriptVariant(rawValue: opts.value("variant") ?? "clean") ?? .clean
        let transcript = try JobRunner.transcript(variant, from: project.package)

        if let out = opts.value("out") {
            try transcript.plainText().write(to: URL(filePath: out), atomically: true, encoding: .utf8)
            if !quiet { log("Wrote \(out)") }
        } else if !quiet {
            print(transcript.plainText())
        }

        if let reason = try? String(contentsOf: project.package.polishSkippedURL, encoding: .utf8) {
            log("  polish skipped: \(reason)")
        } else if !quiet,
                  let data = try? Data(contentsOf: project.package.polishReportURL),
                  let report = try? JSONDecoder().decode([PolishedSentence].self, from: data),
                  !report.isEmpty {
            let accepted = report.count { $0.disposition == .accepted }
            let retried = report.count { $0.disposition == .acceptedAfterRetry }
            let fell = report.count {
                $0.disposition == .fellBackToClean || $0.disposition == .modelFailed
            }
            let changed = report.count(where: { $0.wasChanged })
            log(String(format: "  polish     %d sentences · %d accepted · %d after retry · %d kept clean · %.0f%% rewritten",
                       report.count, accepted, retried, fell,
                       100 * Double(changed) / Double(report.count)))
        }
        if !quiet {
            let gaps = transcript.segments.filter { $0.warnings.contains(.transcriptionGap) }
            log("  segments \(transcript.segments.count)   words \(transcript.wordCount)"
                + (gaps.isEmpty ? "" : "   gaps \(gaps.count)"))
        }
    }

    /// Writes a finished project's transcripts to disk.
    static func runExport(_ args: [String]) throws {
        let opts = Options(args)
        guard let projectPath = opts.value("project") else {
            throw VoxScriptaError.ioFailure(path: "<args>", reason: "--project <directory> is required")
        }
        let package = ProjectPackage(root: URL(filePath: projectPath))
        let destination = URL(filePath: opts.value("to") ?? FileManager.default.currentDirectoryPath)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let requested = (opts.value("format") ?? "txt,md,docx,srt,vtt")
            .split(separator: ",").compactMap { ExportFormat(extension: String($0)) }
        guard !requested.isEmpty else {
            throw VoxScriptaError.ioFailure(path: "<args>",
                reason: "unknown format; use txt, md, docx, srt or vtt")
        }
        let variants: [TranscriptVariant] = opts.value("variant")
            .flatMap { TranscriptVariant(rawValue: $0).map { [$0] } }
            ?? TranscriptVariant.allCases

        var options = ExportOptions.default
        options.includeTimestamps = opts.flag("timestamps")
        options.includeSpeakerLabels = opts.flag("speakers")

        let base = (try? AtomicFile.readJSON(ProjectManifest.self, from: package.manifestURL))
            .map { URL(filePath: $0.source.displayName).deletingPathExtension().lastPathComponent }
            ?? "Transcript"

        var written = 0
        for variant in variants {
            guard let transcript = try? JobRunner.transcript(variant, from: package) else { continue }
            let usable = Exporters.available(for: transcript)
            for format in requested where usable.contains(format) {
                let exporter = Exporters.make(format)
                let url = destination.appending(
                    path: exporter.filename(base: base, variant: variant))
                try exporter.export(transcript, options: options).write(to: url)
                print(url.lastPathComponent)
                written += 1
            }
            for format in requested where !usable.contains(format) {
                log("  skipped \(format.fileExtension) for \(variant.rawValue): no timing available")
            }
        }
        guard written > 0 else {
            throw VoxScriptaError.ioFailure(path: projectPath, reason: "this project has no transcripts")
        }
    }

    /// Writes a copy of the recording with detected silence removed.
    ///
    /// Explicitly opt-in. The pipeline never does this on its own, because
    /// splicing audio hurts transcription — this exists for someone who wants
    /// the shortened file for its own sake.
    static func runRenderAudio(_ args: [String]) async throws {
        // Writing the shortened copy goes through AVFoundation — see
        // SilenceRemovalRenderer, which stays Apple-only until FFmpeg is taught
        // to write it. Refused by name here rather than appearing to work: the
        // whole point of the subcommand is the audio file.
        #if !canImport(AVFoundation)
        throw VoxScriptaError.notImplemented(
            String(localized: "rendering silence-removed audio off Apple"))
        #else
        let opts = Options(args)
        guard let projectPath = opts.value("project") else {
            throw VoxScriptaError.ioFailure(path: "<args>", reason: "--project <directory> is required")
        }
        let project = try await ProjectStore().open(at: URL(filePath: projectPath))
        let package = project.package

        let map = try AtomicFile.readJSON(SilenceMap.self, from: package.silenceMapURL)
        let (source, release) = try project.resolveSource()
        defer { release() }

        let destination = opts.value("to").map { URL(filePath: $0) }
            ?? package.silenceRemovedAudioURL
        let quiet = opts.flag("quiet")

        let renderer = SilenceRemovalRenderer()
        let result = try await renderer.render(source: source, to: destination, using: map) { p in
            if !quiet { progressBar("Rendering", p) }
        }
        if !quiet { endProgress() }

        // The time map ships beside the audio, so a listener can still locate
        // themselves in the original recording (§7).
        let mapURL = destination.deletingPathExtension().appendingPathExtension("json")
        try AtomicFile.writeJSON(result, to: mapURL)

        let saved = result.removedDuration
        let percent = result.originalDuration.seconds > 0
            ? Int(100 * saved.seconds / result.originalDuration.seconds) : 0
        print(destination.path)
        if !quiet {
            log("  original \(result.originalDuration) → \(result.renderedDuration)")
            log("  removed  \(saved) of silence (\(percent)%)")
            log("  map      \(mapURL.lastPathComponent)")
        }
        #endif
    }

    /// Reclaims a finished project's scratch storage.
    /// Times POLISH on the fixed script, so two machines measure the same work.
    ///
    /// Separate from `bench` on purpose: that one measures a whole pipeline
    /// against a recording, and two people's recordings are different work, so
    /// the numbers cannot be pooled. This one can be.
    static func runPolishBenchmark(_ args: [String]) async throws {
        let opts = Options(args)
        let resolved = try PolishBackendResolver.resolve(
            opts.value("polish-backend").flatMap(PolishBackendPreference.init(rawValue:))
                ?? .automatic,
            modelDirectory: opts.value("model").map { URL(filePath: $0) })

        let json = opts.flag("json")
        if !json {
            log("Timing \(PolishBenchmark.script.count) sentences on \(resolved.describedAs)")
        }

        let result = try await PolishBenchmark.run(
            host: resolved.host,
            backendDescription: resolved.describedAs,
            progress: { fraction in
                if !json { progressBar("Polishing", fraction) }
            })
        if !json { endProgress() }

        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
        } else {
            for line in result.reportLines { print(line) }
        }
    }

    static func runClean(_ args: [String]) async throws {
        let opts = Options(args)
        guard let projectPath = opts.value("project") else {
            throw VoxScriptaError.ioFailure(path: "<args>", reason: "--project <directory> is required")
        }
        let project = try await ProjectStore().open(at: URL(filePath: projectPath))
        let freed = try project.reclaimDerivedStorage()

        // The transcripts and the original are untouched, and the project still
        // opens instantly, so this is a pure storage saving.
        print(String(format: "reclaimed %.1f MB", Double(freed) / Double(1 << 20)))
        log("  transcripts and the original recording are untouched")
    }

    // MARK: - Pipeline

    struct PipelineResult {
        let transcript: Transcript
        let duration: MediaTime
        let sourceBytes: Int64
        let timings: [(String, TimeInterval)]
        let totalSeconds: TimeInterval
        let peakFootprint: Int64
        let outcome: SchedulerOutcome
    }

    static func runPipeline(url: URL, opts: Options, quiet: Bool) async throws -> PipelineResult {
        // Everything the sampling closure touches is immutable, so the whole
        // pipeline can run inside a @Sendable footprint sampler.
        let silence: SilenceParameters = {
            var p = SilenceParameters.default
            if let v = opts.value("silence-threshold").flatMap(Float.init) { p.marginDB = v }
            if let v = opts.value("min-silence").flatMap(Double.init) { p.minSilenceDuration = .seconds(v) }
            return p
        }()
        let chunking: ChunkParameters = {
            var p = ChunkParameters.default
            if let v = opts.value("chunk-max").flatMap(Double.init) {
                p.maxDuration = .seconds(v)
                p.targetDuration = .seconds(v * 0.8)
                p.minDuration = .seconds(v * 0.4)
            }
            return p
        }()
        let options: TranscriptionOptions = {
            var o = TranscriptionOptions.default
            if let v = opts.value("concurrency").flatMap(Int.init) { o.concurrency = v }
            if let v = opts.value("locale") { o.locale = v }
            return o
        }()

        let scratch = URL(filePath: NSTemporaryDirectory())
            .appending(path: "voxscripta-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let canonical = scratch.appending(path: "canonical.f32")

        let sourceBytes = (try? FileManager.default
            .attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let overallStart = ContinuousClock.now

        // Read before the sampler closure rather than inside it: `Options`
        // holds dictionaries and the closure is @Sendable, so it takes the one
        // string it needs instead of the whole bag of arguments.
        let engineName = opts.value("engine")

        let (stages, peak) = try await MemoryFootprint.peak {
            try await Self.execute(url: url, canonical: canonical, silence: silence,
                                   chunking: chunking, options: options,
                                   engineName: engineName, quiet: quiet)
        }

        return PipelineResult(
            transcript: stages.transcript, duration: stages.duration, sourceBytes: sourceBytes,
            timings: stages.timings,
            totalSeconds: (ContinuousClock.now - overallStart).elapsedSeconds,
            peakFootprint: peak, outcome: stages.outcome)
    }

    /// One full pass, returning everything the caller needs to report.
    struct PipelineStages: Sendable {
        let transcript: Transcript
        let duration: MediaTime
        let timings: [(String, TimeInterval)]
        let outcome: SchedulerOutcome
    }

    static func execute(
        url: URL, canonical: URL,
        silence: SilenceParameters, chunking: ChunkParameters,
        options: TranscriptionOptions, engineName: String?, quiet: Bool
    ) async throws -> PipelineStages {
        let clock = ContinuousClock()

        var samples: Int64 = 0
        let decodeTime = try await clock.measure {
            samples = try await JobRunner.defaultDecoder()
                .decode(url: url, to: canonical) { p in
                if !quiet { progressBar("Decoding", p) }
            }
        }
        if !quiet { endProgress() }

        var features: FrameFeatures?
        let analyzeTime = try await clock.measure {
            features = try await FrameAnalyzer().analyze(
                canonicalFile: canonical, geometry: .default) { p in
                if !quiet { progressBar("Measuring", p) }
            }
        }
        if !quiet { endProgress() }
        guard let features else {
            throw VoxScriptaError.analysisFailed(stage: "frame analysis", reason: "no features produced")
        }

        let duration = MediaTime(samples: samples, sampleRate: CanonicalFormat.sampleRate)
        let hash = "\(silence.hashValue)"

        var map: SilenceMap?
        let silenceTime = try clock.measure {
            map = try SilenceDetector().detect(features: features, parameters: silence,
                                               sourceDuration: duration, parameterHash: hash)
        }
        guard let map else { throw VoxScriptaError.noSpeechDetected }

        var plan: ChunkPlan?
        let planTime = try clock.measure {
            plan = try ChunkPlanner().plan(silenceMap: map, parameters: chunking, parameterHash: hash)
        }
        guard let plan else { throw VoxScriptaError.noSpeechDetected }

        let engine = try EngineChoice.make(engineName)
        let prepareTime = try await clock.measure {
            try await engine.prepare(locale: options.locale)
        }

        var outcome: SchedulerOutcome?
        let total = plan.count
        let transcribeTime = try await clock.measure {
            outcome = try await ChunkScheduler().run(
                plan: plan, canonicalFile: canonical, engine: engine, options: options,
                progress: { done, _ in
                    if !quiet { progressBar("Transcribing", Double(done) / Double(total)) }
                })
        }
        if !quiet { endProgress() }
        await engine.release()
        guard let outcome else {
            throw VoxScriptaError.analysisFailed(stage: "transcription", reason: "no results")
        }

        var merged: Transcript?
        let mergeTime = try clock.measure {
            merged = try TranscriptMerger().merge(
                chunks: outcome.transcripts, plan: plan, silenceMap: map,
                provenance: Provenance(engineID: engine.identifier,
                                       silenceParameterHash: hash, chunkParameterHash: hash,
                                       concurrency: options.concurrency))
        }
        guard let merged else {
            throw VoxScriptaError.analysisFailed(stage: "transcript merge", reason: "no transcript")
        }

        return PipelineStages(
            transcript: merged, duration: duration,
            timings: [("decode", decodeTime.elapsedSeconds), ("measure", analyzeTime.elapsedSeconds),
                      ("silence", silenceTime.elapsedSeconds), ("plan", planTime.elapsedSeconds),
                      ("prepare", prepareTime.elapsedSeconds),
                      ("transcribe", transcribeTime.elapsedSeconds),
                      ("merge", mergeTime.elapsedSeconds)],
            outcome: outcome)
    }

    /// The CPU this benchmark ran on, for the provenance line.
    ///
    /// Recorded because every timing in this project is quoted with the machine
    /// that produced it; a number without one is not a measurement.
    static func hardwareName() -> String {
        #if canImport(Darwin)
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buffer = [UInt8](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        #else
        // No sysctl off Apple. /proc/cpuinfo spells the field differently per
        // architecture — "model name" on x86, "Model" on many ARM kernels, and
        // on some neither — so all three are tried and the last resort is
        // honest rather than invented.
        let text = (try? String(contentsOf: URL(filePath: "/proc/cpuinfo"), encoding: .utf8)) ?? ""
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "model name" || key == "model" || key == "cpu model" else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
        return "unknown CPU"
        #endif
    }

    // MARK: - Usage

    static func printUsage() {
        print("""
        voxscripta \(VoxScripta.version) — local-first transcription

        USAGE
          voxscripta-cli <command> [options] <file>

        COMMANDS
          analyze      Decode, analyze, detect silence, and emit a chunk plan
          transcribe   Run the full pipeline to a merged transcript
          bench        Run the pipeline and emit a JSON measurement report
          bench-polish Time POLISH on a fixed script, for comparing devices
          wer          Compare a transcript against a known reference
          accuracy     Transcribe a recording and compare it word by word to a
                       script, for measuring real speech rather than synthesized
          run          Create or resume a persistent project and transcribe it
          clean        Reclaim a finished project's intermediate files
          export       Write a finished project's transcripts to files
          render-audio Write a copy of the recording with silence removed
          version      Print the version
          help         Print this message

        OPTIONS
          --json                 Emit machine-readable output
          --silence-threshold <dB>  Margin above the noise floor, default 8
          --min-silence <s>      Shortest gap treated as a pause, default 0.5
          --pad-lead <s>         Padding before speech, default 0.2
          --pad-trail <s>        Padding after speech, default 0.35
          --chunk-max <s>        Maximum chunk duration, default 300
          --concurrency <n>      Chunks in flight; bench accepts a list, e.g. 1,2,4
          --out <path>           Write the transcript to a file
          --project <dir>        Project package for run; resumes if it exists
          --variant <name>       verbatim | clean | polished
          --format <list>        txt,md,docx,srt,vtt   (export)
          --to <dir>             Where to write exports
          --timestamps           Include timestamps in document exports
          --speakers             Include speaker labels
          --copy                 Copy the audio into the project instead of referencing it
          --keep-intermediates   Keep scratch audio after a job finishes
          --polish-backend <k>   automatic | system | bundled
                                 bundled is llama.cpp here; the app ships MLX
          --model <path>         A GGUF file to polish with, overriding the default
          --engine <id>          apple | whisper | whisperkit
                                 Default is the platform's: Apple's recogniser
                                 where it works, whisper.cpp otherwise
          --locale <bcp47>       Transcription locale, default en-US
          --concurrency <n>      Chunks in flight, default 1

        Nothing this tool does requires a network connection.
        """)
    }
}

/// Minimal `--key value` / `--flag` parser.
struct Options {
    private(set) var values: [String: String] = [:]
    private(set) var flags: Set<String> = []
    private(set) var positional: [String] = []

    init(_ args: [String]) {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                    values[key] = args[i + 1]
                    i += 2
                } else {
                    flags.insert(key)
                    i += 1
                }
            } else {
                positional.append(a)
                i += 1
            }
        }
    }

    mutating func set(_ key: String, _ value: String) { values[key] = value }

    func value(_ key: String) -> String? { values[key] }
    func flag(_ key: String) -> Bool { flags.contains(key) }
}
