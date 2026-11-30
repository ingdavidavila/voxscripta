import Testing
import Foundation
import VoxScriptaCore
import VoxScriptaTestSupport
@testable import VoxScriptaLanguage

/// The fixture that makes two devices comparable.
///
/// A benchmark whose script can drift is not a benchmark: a figure from an
/// iPhone 12 last month and one from an iPhone 17 today are only comparable if
/// the work was identical. These tests pin the properties that comparability
/// rests on, and run the real polish path against a mock model so they measure
/// the harness rather than the weather.
@Suite("Polish benchmark")
struct PolishBenchmarkTests {

    @Test("The script is fixed, and says so with a version")
    func scriptIsPinned() {
        // Not an exact-text assertion: that would fail for a typo fix and tell
        // nobody anything. What matters is that the script exists, is big
        // enough to average over, and carries a version that must change with
        // it — a changed script with an unchanged version silently invalidates
        // every figure already collected.
        #expect(PolishBenchmark.script.count == 8)
        #expect(PolishBenchmark.scriptVersion == "polish-bench-1")
        #expect(PolishBenchmark.script.allSatisfy { !$0.isEmpty })
    }

    @Test("Sentence lengths vary, so the figure is not one point on a curve")
    func lengthsVary() {
        // A model's cost per call rises with token count. A script of uniform
        // sentences would measure one point on that curve and report it as the
        // device's speed.
        let words = PolishBenchmark.script.map { $0.split(separator: " ").count }
        let shortest = try! #require(words.min())
        let longest = try! #require(words.max())
        #expect(shortest <= 3, "no short sentence: shortest is \(shortest) words")
        #expect(longest >= 20, "no long sentence: longest is \(longest) words")
    }

    @Test("The fixture is a clean transcript with one segment per sentence")
    func fixtureShape() throws {
        let transcript = PolishBenchmark.fixture()
        #expect(transcript.variant == .clean)
        #expect(transcript.segments.count == PolishBenchmark.script.count)
        for (segment, sentence) in zip(transcript.segments, PolishBenchmark.script) {
            #expect(segment.text == sentence)
            #expect(!segment.words.isEmpty)
        }
        // Timings must be present and ordered: a segment without them is not a
        // segment, and POLISH carries them through to the polished transcript.
        var previousEnd = MediaTime.zero
        for segment in transcript.segments {
            #expect(segment.originalStart >= previousEnd)
            #expect(segment.originalEnd > segment.originalStart)
            previousEnd = segment.originalEnd
        }
    }

    @Test("It times the real polish path and reports this machine")
    func runsAndReports() async throws {
        let host = MockLanguageModelHost(behaviour: .echo)
        let result = try await PolishBenchmark.run(
            host: host, backendDescription: "mock")

        #expect(result.sentences == PolishBenchmark.script.count)
        #expect(result.backend == "mock")
        #expect(result.polishSeconds >= 0)
        #expect(result.secondsPerSentence >= 0)
        // The machine is the whole reason the number is worth keeping. A
        // measurement without one is not a measurement.
        #expect(!result.chip.isEmpty)
        #expect(result.cores > 0)
        #expect(result.memoryBytes > 0)

        // One model call per sentence is the shipping setting, and the figure
        // is seconds *per sentence* — so if the window size ever changed, this
        // benchmark would be dividing by the wrong number.
        #expect(await host.callCount >= PolishBenchmark.script.count)
    }

    @Test("A model that rewrites badly is slow and rejected, not slow and trusted")
    func acceptanceIsReported() async throws {
        // Acceptance is in the result so that a device producing fast nonsense
        // is not mistaken for a fast device. `alwaysCorrupt` returns text the
        // gauntlet must refuse.
        let host = MockLanguageModelHost(
            behaviour: .alwaysCorrupt { _ in "Entirely different text about nothing." })
        let result = try await PolishBenchmark.run(
            host: host, backendDescription: "mock")

        #expect(result.sentences == PolishBenchmark.script.count)
        #expect(result.accepted < result.sentences,
                "the gauntlet accepted \(result.accepted) corrupted rewrites")
    }

    @Test("Load time is reported apart from polish time")
    func loadIsSeparate() async throws {
        // Opening a 469 MB GGUF is most of what a person waits for on a short
        // run, and it scales with storage rather than with the model. Averaged
        // into the per-sentence figure it would flatter a long run and libel a
        // short one.
        let result = try await PolishBenchmark.run(
            host: MockLanguageModelHost(behaviour: .echo), backendDescription: "mock")
        #expect(result.loadSeconds >= 0)
        #expect(result.reportLines.contains { $0.hasPrefix("Load:") })
        #expect(result.reportLines.contains { $0.hasPrefix("Polish:") })
    }
}
