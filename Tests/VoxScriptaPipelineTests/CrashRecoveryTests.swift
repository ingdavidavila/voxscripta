// Needs rendered speech for a job long enough to interrupt. See
// CleanEndToEndTests for why that makes the suite Apple-only.
#if canImport(AVFoundation)
import Testing
import Foundation
import VoxScriptaCore
import VoxScriptaProject
import VoxScriptaTestSupport
@testable import VoxScriptaPipeline

/// Drives the real CLI as a subprocess so crashes are real crashes.
///
/// Recovery cannot be verified in-process. Throwing an error unwinds cleanly and
/// runs `defer` blocks — precisely the case that already works. Only killing a
/// separate process with `SIGKILL` proves that what reached the disk beforehand
/// is enough to resume from.
struct CLI {
    /// The CLI these tests drive — the newest one built, and never an older one.
    ///
    /// This picked the first `voxscripta-cli` it happened to find, and the
    /// first one it found was two months old. `Tools/test.sh` builds through
    /// Xcode's build system into `.build/out/Products/Debug`; a plain
    /// `swift build` writes `.build/arm64-apple-macosx/debug`. Both can exist,
    /// and the fallback search below walked `.build`'s children in directory
    /// order, so it reached the September binary first.
    ///
    /// The consequence was not a flaky test. It was a suite that silently
    /// stopped testing the code: every crash-recovery assertion in this file
    /// had been running a CLI from before any of this quarter's work, and it
    /// passed, because a two-month-old pipeline recovers from crashes perfectly
    /// well. It surfaced only because that binary predates `--engine`, ignored
    /// `--engine mock`, ran Apple's recogniser against synthetic audio, and
    /// wrote an empty transcript while exiting 0.
    ///
    /// So: collect every candidate, take the newest, and refuse to run one
    /// older than this test bundle. "The binary under test is at least as new
    /// as the test" is the invariant that was missing, and it is cheap to
    /// state.
    static let binary: URL = {
        let fm = FileManager.default
        var candidates: [URL] = []

        // Beside the running test executable, which is where the build that
        // produced these tests puts it.
        var directory = URL(filePath: ProcessInfo.processInfo.arguments[0])
        for _ in 0..<8 {
            directory = directory.deletingLastPathComponent()
            let candidate = directory.appending(path: "voxscripta-cli")
            if fm.isExecutableFile(atPath: candidate.path) { candidates.append(candidate) }
        }

        let packageRoot = URL(filePath: #filePath)
            .deletingLastPathComponent()   // VoxScriptaPipelineTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // package root
        let build = packageRoot.appending(path: ".build")

        // Xcode's layout first by name, then every SwiftPM triple directory.
        // Named rather than assumed: this is the one Tools/test.sh produces,
        // and CLAUDE.md says that is how the tests are run.
        for configuration in ["Debug", "Release"] {
            let candidate = build.appending(path: "out/Products/\(configuration)")
                .appending(path: "voxscripta-cli")
            if fm.isExecutableFile(atPath: candidate.path) { candidates.append(candidate) }
        }
        if let entries = try? fm.contentsOfDirectory(atPath: build.path) {
            for entry in entries {
                for configuration in ["debug", "release"] {
                    let candidate = build.appending(path: entry)
                        .appending(path: configuration).appending(path: "voxscripta-cli")
                    if fm.isExecutableFile(atPath: candidate.path) { candidates.append(candidate) }
                }
            }
        }

        func modified(_ url: URL) -> Date {
            (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) as? Date
                ?? .distantPast
        }

        guard let newest = candidates.max(by: { modified($0) < modified($1) }) else {
            fatalError("""
                could not locate voxscripta-cli. Searched beside \
                \(ProcessInfo.processInfo.arguments[0]) and under \(build.path). \
                Build it with Tools/test.sh, which is how this project runs its tests.
                """)
        }

        // The test bundle's own age is the yardstick: if the CLI is older, it
        // cannot contain the code these tests were compiled against.
        let bundleAge = modified(URL(filePath: ProcessInfo.processInfo.arguments[0]))
        if modified(newest) < bundleAge.addingTimeInterval(-600) {
            fatalError("""
                voxscripta-cli at \(newest.path) was built \(modified(newest)), \
                more than ten minutes before these tests \(bundleAge). It does not \
                contain the code under test. Rebuild with Tools/test.sh.
                """)
        }
        return newest
    }()

    /// Runs the CLI and returns its exit status.
    /// What the last run said, for a failure message to quote.
    ///
    /// Both streams went to `/dev/null`, so every failure here read
    /// "Expectation failed: try CLI.run(...) == 0" and told nobody why. A run
    /// refused because the trial had expired looked exactly like a run that
    /// crashed. The suite is `.serialized`, so one slot is enough.
    nonisolated(unsafe) static var lastOutput = ""

    @discardableResult
    static func run(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments

        var environment = ProcessInfo.processInfo.environment
        // The mock's pace: a job that finishes instantly cannot be killed in
        // the middle, which is this suite's whole premise.
        environment["VOXSCRIPTA_MOCK_CHUNK_MS"] = environment["VOXSCRIPTA_MOCK_CHUNK_MS"] ?? "120"
        // A data directory of its own, so these runs consult a fresh trial
        // rather than this machine's. Without it the suite starts failing three
        // days after anybody first ran the app here — and it did: every run
        // refused with "the 3-day trial has ended" while the assertions blamed
        // the pipeline and the reason went to /dev/null. The same reason
        // `JobRunner.init` takes a `gate`: a test that reads the real
        // entitlement measures the calendar.
        if environment["VOXSCRIPTA_DATA_DIR"] == nil {
            environment["VOXSCRIPTA_DATA_DIR"] = FileManager.default.temporaryDirectory
                .appending(path: "vs-crash-recovery-\(UUID().uuidString)").path
        }
        process.environment = environment

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()

        // Close *this* process's copy of the write end, now that the child has
        // inherited it.
        //
        // Without this the read below can never finish. `readDataToEndOfFile`
        // returns at EOF, and a pipe reaches EOF only when every write end is
        // closed — the child's *and* the one this process is still holding
        // through `pipe`. So the child exits, nothing more is ever written, and
        // the parent sits in `read()` forever waiting for an end-of-file that
        // only it can cause.
        //
        // That is not a theory. It hung a full local run of this suite for
        // forty minutes: `sample` showed 1596 of 1596 samples in
        // `CrashRecoveryTests.selectiveInvalidation` → `CLI.run` →
        // `-[NSConcreteFileHandle readDataOfLength:]` → `read`, with no child
        // process left alive to write anything, and the suite is `.serialized`
        // so nothing else could make progress either. It is intermittent
        // because it depends on whether the child's output happens to have been
        // fully buffered before it exits, which is why CI has been getting away
        // with it.
        //
        // The read still happens before `waitUntilExit` for the opposite
        // hazard: a pipe nobody drains fills at 64 KB and blocks the child,
        // and this one carries a progress bar.
        try? pipe.fileHandleForWriting.close()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        lastOutput = String(data: data, encoding: .utf8) ?? ""
        return process.terminationStatus
    }
}

@Suite("Crash recovery", .serialized)
struct CrashRecoveryTests {

    /// Audio long enough for several chunks, synthesized rather than spoken.
    ///
    /// This used to call `SpeechCorpus.render`, which drives
    /// `AVSpeechSynthesizer`, and that cost this suite twice over.
    ///
    /// It hung. `AVSpeechSynthesizer` owns an `AUAudioUnit` whose teardown
    /// sends a synchronous XPC message to an audio service; on a machine with
    /// no audio stack nothing answers it and the dealloc never returns. A
    /// 25-minute sample of a stopped CI process had 1965 of 1965 samples in
    /// that frame, inside this very function, and all 786 tests in the binary
    /// stopped with it, none of them failing.
    ///
    /// And it needed a recogniser that could read the result, so on a machine
    /// without on-device speech recognition every test here failed — 25 of
    /// them — with errors about missing output files. A suite whose subject is
    /// resume, reclaim and rebuild semantics was being decided by whether the
    /// host could recognise speech. That is a test measuring the wrong thing.
    ///
    /// `SignalSynthesizer` produces the same thing the planner actually needs:
    /// speech-shaped energy with real silences between it, deterministically,
    /// with no system service involved. Paired with `--engine mock` below,
    /// nothing in this file now depends on the host hearing or speaking
    /// anything.
    private func makeAudio(in directory: URL, spans: Int = 4) async throws -> URL {
        var layout: [SignalSpan] = []
        var at = MediaTime.zero
        for i in 0..<spans {
            let speech = MediaTime.seconds(5)
            layout.append(SignalSpan(
                kind: i.isMultiple(of: 2) ? .voiced : .voicedWithClosures,
                range: TimeRange(start: at, end: at + speech), levelDB: -18))
            at = at + speech
            // A pause the planner can cut a chunk at. Shorter than this and
            // the whole recording becomes one chunk, and a resume test needs
            // more than one chunk to resume between.
            let pause = MediaTime.seconds(1.2)
            layout.append(SignalSpan(
                kind: .silence, range: TimeRange(start: at, end: at + pause), levelDB: -62))
            at = at + pause
        }
        let samples = SignalSynthesizer().render(spans: layout)
        let url = directory.appending(path: "speech.wav")
        try AudioFileWriter.write(samples: samples, to: url, format: .wav,
                                  sampleRate: CanonicalFormat.sampleRate)
        return url
    }

    /// Concurrency 1 throughout: the engine is reproducible there, and these tests
    /// are about the pipeline's durability rather than the model's stability.
    /// `--engine mock` is the point of this list, not a detail of it: these
    /// tests are about the pipeline's durability, and the recogniser is the one
    /// thing in the pipeline they are not testing. The mock is deterministic to
    /// the character and compiled out of release builds entirely.
    ///
    /// `VOXSCRIPTA_MOCK_CHUNK_MS` keeps each chunk slow enough to interrupt. A
    /// job that finishes instantly cannot be killed in the middle, which is
    /// the whole premise here.
    private let baseArguments = [
        "--chunk-max", "12", "--concurrency", "1", "--quiet", "--engine", "mock",
    ]

    /// For tests that inspect scratch files, which cleanup removes by default.
    private var keepingIntermediates: [String] { baseArguments + ["--keep-intermediates"] }

    @Test("A clean run and a crash-then-resume produce the same transcript",
          arguments: ["decode", "analyze", "silence", "chunking", "merge", "clean", "polish"])
    func resumesFromEveryStage(crashStage: String) async throws {
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)

        let baseline = tmp.url.appending(path: "baseline.txt")
        let clean = tmp.url.appending(path: "clean.voxscripta")
        #expect(try CLI.run([
            "run", audio.path, "--project", clean.path, "--out", baseline.path,
        ] + baseArguments) == 0)
        let baselineSaid = CLI.lastOutput

        let crashed = tmp.url.appending(path: "crashed.voxscripta")
        let status = try CLI.run([
            "run", audio.path, "--project", crashed.path, "--crash-at", crashStage,
        ] + baseArguments)
        // SIGKILL, not a clean exit.
        #expect(status != 0, "the run at \(crashStage) exited cleanly instead of crashing")

        let resumed = tmp.url.appending(path: "resumed.txt")
        #expect(try CLI.run([
            "run", "--project", crashed.path, "--out", resumed.path,
        ] + baseArguments) == 0)

        let expected = try String(contentsOf: baseline, encoding: .utf8)
        let actual = try String(contentsOf: resumed, encoding: .utf8)
        #expect(expected == actual, "resume after \(crashStage) diverged from the clean run")
        // The CLI's own words, and which binary said them. Both were absent
        // when this went wrong, and between them they turned four hours of
        // guessing into one line: a transcript was empty because the binary
        // being driven was two months old.
        let note = "the clean run wrote nothing."
            + " binary: \(CLI.binary.path). It said: \(baselineSaid)"
        #expect(!expected.isEmpty, "\(note)")
    }

    @Test("Transcription resumes at the chunk that was in flight")
    func resumesMidTranscription() async throws {
        // §17's scenario: some chunks are done, one was interrupted, and the
        // completed ones must not be transcribed again.
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)

        let baseline = tmp.url.appending(path: "baseline.txt")
        let clean = tmp.url.appending(path: "clean.voxscripta")
        #expect(try CLI.run([
            "run", audio.path, "--project", clean.path, "--out", baseline.path,
        ] + baseArguments) == 0)

        let crashed = tmp.url.appending(path: "crashed.voxscripta")
        let status = try CLI.run([
            "run", audio.path, "--project", crashed.path,
            "--crash-at", "transcription", "--crash-after-chunks", "1",
        ] + baseArguments)
        #expect(status != 0)

        // Exactly one chunk should have been committed before the crash.
        let store = try JobStore(url: crashed.appending(path: "job.sqlite"))
        let records = try await store.loadChunkRecords()
        let completedBefore = records.filter { $0.state == .completed }
        #expect(completedBefore.count == 1, "expected one committed chunk, got \(completedBefore.count)")
        #expect(records.count > 1, "the test needs a plan with several chunks")
        await store.close()

        let resumed = tmp.url.appending(path: "resumed.txt")
        #expect(try CLI.run([
            "run", "--project", crashed.path, "--out", resumed.path,
        ] + baseArguments) == 0)

        let expectedText = try String(contentsOf: baseline, encoding: .utf8)
        let actualText = try String(contentsOf: resumed, encoding: .utf8)
        #expect(expectedText == actualText)
    }

    @Test("A completed project is not recomputed")
    func completedProjectIsCheap() async throws {
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)
        let project = tmp.url.appending(path: "p.voxscripta")
        let first = tmp.url.appending(path: "first.txt")
        let second = tmp.url.appending(path: "second.txt")

        let firstStarted = ContinuousClock.now
        #expect(try CLI.run(["run", audio.path, "--project", project.path,
                             "--out", first.path] + baseArguments) == 0)
        let firstElapsed = ContinuousClock.now - firstStarted

        let started = ContinuousClock.now
        #expect(try CLI.run(["run", "--project", project.path,
                             "--out", second.path] + baseArguments) == 0)
        let elapsed = ContinuousClock.now - started

        let firstText = try String(contentsOf: first, encoding: .utf8)
        let secondText = try String(contentsOf: second, encoding: .utf8)
        #expect(firstText == secondText)
        // Compared against the first run rather than against a fixed budget.
        // The invariant is that reopening does not repeat the work, and a
        // wall-clock ceiling measures the machine's load as much as the code's
        // behaviour — it failed at 8s on a busy machine while still being an
        // order of magnitude faster than a real pass. Both runs here see the
        // same load, so the ratio does not.
        #expect(elapsed * 4 < firstElapsed,
                "a completed project re-ran work: reopen \(elapsed), original \(firstElapsed)")
    }

    @Test("Changing a silence parameter reuses the decode but redoes the rest")
    func selectiveInvalidation() async throws {
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)
        let project = tmp.url.appending(path: "p.voxscripta")

        #expect(try CLI.run(["run", audio.path, "--project", project.path,
                             "--out", tmp.url.appending(path: "a.txt").path]
                            + keepingIntermediates) == 0)

        let canonical = project.appending(path: "Derived/canonical.f32")
        let attributes = try FileManager.default.attributesOfItem(atPath: canonical.path)
        let decodedAt = attributes[.modificationDate] as! Date

        // Re-open with a different threshold by rewriting the manifest, which is
        // what a settings change does.
        let manifestURL = project.appending(path: "manifest.json")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
        var silence = json["silenceParameters"] as! [String: Any]
        silence["marginDB"] = (silence["marginDB"] as! Double) + 3
        json["silenceParameters"] = silence
        try JSONSerialization.data(withJSONObject: json).write(to: manifestURL)

        try await Task.sleep(for: .milliseconds(1100))   // filesystem timestamp resolution
        #expect(try CLI.run(["run", "--project", project.path,
                             "--out", tmp.url.appending(path: "b.txt").path]
                            + keepingIntermediates) == 0)

        // The expensive decode survived a threshold change; that is the whole
        // point of hashing stage inputs separately.
        let after = try FileManager.default.attributesOfItem(atPath: canonical.path)
        #expect((after[.modificationDate] as! Date) == decodedAt,
                "the canonical decode was redone for a silence-parameter change")
    }

    @Test("A source that changed on disk forces a full rebuild")
    func sourceChangeRebuilds() async throws {
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)
        let project = tmp.url.appending(path: "p.voxscripta")
        #expect(try CLI.run(["run", audio.path, "--project", project.path,
                             "--out", tmp.url.appending(path: "a.txt").path] + baseArguments) == 0)

        let first = try String(contentsOf: tmp.url.appending(path: "a.txt"),
                               encoding: .utf8).lowercased()

        // Replace the audio at the same path with audio of a different shape:
        // one span instead of four, so it is a quarter as long and has only a
        // first chunk. This used to swap in a different SpeechCorpus passage
        // and look for the words "fox" or "dog" in the result, which made the
        // assertion depend on a recogniser getting two particular words right.
        // Chunk count is the property actually under test — whether derived
        // data from the old file survived — and it holds whatever reads the
        // audio.
        _ = try await makeAudio(in: tmp.url, spans: 1)

        let out = tmp.url.appending(path: "b.txt")
        #expect(try CLI.run(["run", "--project", project.path, "--out", out.path] + baseArguments) == 0)

        // The transcript must reflect the new audio, not the stale derived data.
        let text = try String(contentsOf: out, encoding: .utf8).lowercased()
        let note = "stale derived data survived a source change."
            + " before: \(first.prefix(80)) after: \(text.prefix(80))"
        #expect(text != first, "\(note)")
        // The four-span recording reaches a chunk starting around 18 s; the
        // one-span replacement cannot. Naming the later chunk rather than the
        // earlier one is deliberate: both recordings have a first chunk, so
        // only the absence of a later one proves the new file was read.
        #expect(first.contains("c18w"), "\(note)")
        #expect(!text.contains("c18w"), "\(note)")
    }
}

/// §5: intermediates are reclaimed automatically, and reclaiming must not cost
/// anything except disk space.
@Suite("Intermediate cleanup", .serialized)
struct CleanupTests {

    /// Synthesized, not spoken — see the note on the other `makeAudio` above
    /// for the hang and the host dependency that cost.
    private func makeAudio(in directory: URL) async throws -> URL {
        var layout: [SignalSpan] = []
        var at = MediaTime.zero
        for i in 0..<3 {
            let speech = MediaTime.seconds(5)
            layout.append(SignalSpan(
                kind: i.isMultiple(of: 2) ? .voiced : .voicedWithClosures,
                range: TimeRange(start: at, end: at + speech), levelDB: -18))
            at = at + speech
            let pause = MediaTime.seconds(1.2)
            layout.append(SignalSpan(
                kind: .silence, range: TimeRange(start: at, end: at + pause), levelDB: -62))
            at = at + pause
        }
        let samples = SignalSynthesizer().render(spans: layout)
        let url = directory.appending(path: "speech.wav")
        try AudioFileWriter.write(samples: samples, to: url, format: .wav,
                                  sampleRate: CanonicalFormat.sampleRate)
        return url
    }

    private let arguments = [
        "--chunk-max", "12", "--concurrency", "1", "--quiet", "--engine", "mock",
    ]

    @Test("A finished job reclaims its scratch files")
    func reclaimsAfterCompletion() async throws {
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)
        let project = tmp.url.appending(path: "p.voxscripta")
        #expect(try CLI.run(["run", audio.path, "--project", project.path] + arguments) == 0)

        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: project.appending(path: "Derived").path),
                "scratch audio survived a completed job")
        // The results and the original are untouched.
        #expect(fm.fileExists(atPath: project.appending(path: "Output/clean.txt").path))
        #expect(fm.fileExists(atPath: project.appending(path: "manifest.json").path))
        #expect(fm.fileExists(atPath: audio.path))
    }

    @Test("Keeping intermediates is respected")
    func keepsWhenAsked() async throws {
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)
        let project = tmp.url.appending(path: "p.voxscripta")
        #expect(try CLI.run(["run", audio.path, "--project", project.path,
                             "--keep-intermediates"] + arguments) == 0)
        #expect(FileManager.default.fileExists(
            atPath: project.appending(path: "Derived/canonical.f32").path))
    }

    @Test("A reclaimed project reopens without re-running anything")
    func reclaimedProjectStaysComplete() async throws {
        // The trap this whole change had to avoid: the resume planner used to
        // check derived artifacts before checking completion, so a cleaned
        // project looked unfinished and re-transcribed from scratch — turning a
        // storage saving into a full re-run.
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)
        let project = tmp.url.appending(path: "p.voxscripta")
        let first = tmp.url.appending(path: "first.txt")
        let second = tmp.url.appending(path: "second.txt")

        #expect(try CLI.run(["run", audio.path, "--project", project.path,
                             "--out", first.path] + arguments) == 0)
        #expect(!FileManager.default.fileExists(atPath: project.appending(path: "Derived").path))

        let started = ContinuousClock.now
        #expect(try CLI.run(["run", "--project", project.path,
                             "--out", second.path] + arguments) == 0)
        let elapsed = ContinuousClock.now - started

        #expect(elapsed < .seconds(3), "a reclaimed project re-ran work: \(elapsed)")
        #expect(!FileManager.default.fileExists(atPath: project.appending(path: "Derived").path),
                "reopening regenerated scratch files it did not need")

        let a = try String(contentsOf: first, encoding: .utf8)
        let b = try String(contentsOf: second, encoding: .utf8)
        #expect(a == b)
    }

    @Test("The clean command reclaims an existing project")
    func cleanCommand() async throws {
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)
        let project = tmp.url.appending(path: "p.voxscripta")
        #expect(try CLI.run(["run", audio.path, "--project", project.path,
                             "--keep-intermediates"] + arguments) == 0)
        #expect(FileManager.default.fileExists(atPath: project.appending(path: "Derived").path))

        #expect(try CLI.run(["clean", "--project", project.path]) == 0)
        #expect(!FileManager.default.fileExists(atPath: project.appending(path: "Derived").path))
        #expect(FileManager.default.fileExists(atPath: project.appending(path: "Output/clean.txt").path))
    }

    @Test("Reopening a project does not re-transcribe it")
    func reopeningIsStable() async throws {
        // Locale and concurrency live in the manifest for this reason: taking
        // them from ambient defaults meant simply reopening a project built at a
        // different setting invalidated its transcription.
        let tmp = try TempDirectory()
        let audio = try await makeAudio(in: tmp.url)
        let project = tmp.url.appending(path: "p.voxscripta")
        #expect(try CLI.run(["run", audio.path, "--project", project.path,
                             "--concurrency", "1",
                             "--chunk-max", "12", "--quiet", "--engine", "mock"]) == 0)

        // Reopened with no flags *except* the engine, so locale and concurrency
        // come from the manifest and the defaults differ from the build — which
        // is what this test is about.
        //
        // The engine still has to be passed, and that is a gap rather than a
        // detail: the manifest records which recogniser built a project, and
        // the CLI does not read it back when resuming. Reopening a project on a
        // machine whose default engine differs from the one that built it would
        // resume with the wrong recogniser. Worth fixing; not fixed here.
        let started = ContinuousClock.now
        #expect(try CLI.run(["run", "--project", project.path, "--quiet",
                             "--engine", "mock"]) == 0)
        #expect(ContinuousClock.now - started < .seconds(3),
                "reopening with default flags re-transcribed the project")
    }
}
#endif
