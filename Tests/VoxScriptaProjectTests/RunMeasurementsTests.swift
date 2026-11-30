import Testing
import Foundation
import VoxScriptaCore
import VoxScriptaTestSupport
@testable import VoxScriptaProject

/// What a run cost, and the estimate it corrects.
///
/// The point of recording timings is not a nicer diagnostics report; it is
/// that the app stops quoting a figure measured on somebody else's computer.
/// These tests pin that loop: a run writes what it cost, and the next estimate
/// reads it back.
@Suite("Run measurements")
struct RunMeasurementsTests {

    private func package(in directory: URL) throws -> ProjectPackage {
        let root = directory.appending(path: "p.voxscripta")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return ProjectPackage(root: root)
    }

    @Test("A project nobody measured reads as unmeasured, not as zero")
    func absentMeansUnmeasured() throws {
        let tmp = try TempDirectory()
        let package = try package(in: tmp.url)
        // The file is simply absent on every project built before this
        // existed. Reading that as "0 seconds" would be a lie that averages
        // into every later figure.
        #expect(RunMeasurements.read(from: package) == nil)
        #expect(RunMeasurements.polishRate(in: package) == nil)
    }

    @Test("What a run cost survives a round trip")
    func roundTrips() throws {
        let tmp = try TempDirectory()
        let package = try package(in: tmp.url)

        let written = RunMeasurements(
            engine: "whisper.cpp", modelIdentity: "ggml-base",
            concurrency: 2, audioSeconds: 120,
            stages: [.init(stage: "transcribing", seconds: 30, realTimeFactor: 4)],
            totalSeconds: 45,
            polish: .init(sentences: 10, seconds: 60, audioSeconds: 120,
                          quotedRate: 1.4, quoteWasMeasuredHere: false))
        try written.write(to: package)

        let read = try #require(RunMeasurements.read(from: package))
        #expect(read.engine == "whisper.cpp")
        #expect(read.audioSeconds == 120)
        #expect(read.stages.count == 1)
        #expect(read.stages[0].stage == "transcribing")
        #expect(read.polish?.sentences == 10)
        // 60 seconds of polishing for 120 seconds of audio is half real time.
        #expect(read.polish?.secondsPerSecondOfAudio == 0.5)
    }

    @Test("The next estimate uses this device's figure, not the reference one")
    func theEstimateLearns() throws {
        let tmp = try TempDirectory()
        let package = try package(in: tmp.url)

        // Before anything has been measured here, the reference figure stands.
        #expect(PolishSpeed.rate(measured: RunMeasurements.polishRate(in: package))
                == PolishSpeed.referenceSecondsPerSecondOfAudio)
        #expect(!PolishSpeed.isMeasuredHere(RunMeasurements.polishRate(in: package)))

        try RunMeasurements(
            audioSeconds: 100, totalSeconds: 50,
            polish: .init(sentences: 5, seconds: 20, audioSeconds: 100,
                          quotedRate: 1.4, quoteWasMeasuredHere: false)
        ).write(to: package)

        let measured = try #require(RunMeasurements.polishRate(in: package))
        #expect(measured == 0.2)
        #expect(PolishSpeed.rate(measured: measured) == 0.2)
        #expect(PolishSpeed.isMeasuredHere(measured))
        // A ten-minute recording: 2 minutes here against the reference's 14.
        #expect(PolishSpeed.estimate(audioSeconds: 600, measured: measured) == 120)
        #expect(PolishSpeed.estimate(audioSeconds: 600) == 840)
    }

    @Test("A nonsense rate is refused rather than quoted")
    func nonsenseIsRefused() {
        // A zero or negative rate would make every estimate zero, and the
        // interface would promise an instant wait. Division by a measured
        // value is exactly where that can arise.
        for bad: Double in [0, -1, .nan, .infinity] {
            #expect(PolishSpeed.rate(measured: bad)
                    == PolishSpeed.referenceSecondsPerSecondOfAudio,
                    "a rate of \(bad) was quoted")
            #expect(!PolishSpeed.isMeasuredHere(bad))
        }
    }

    @Test("A corrupt measurement does not stop a project opening")
    func corruptionIsSurvivable() throws {
        let tmp = try TempDirectory()
        let package = try package(in: tmp.url)
        try Data("{ this is not json".utf8).write(to: package.measurementsURL)
        // Deliberately the opposite of how the manifest is treated: a timing
        // is an aside, and losing a project because its stopwatch was
        // half-written would be absurd.
        #expect(RunMeasurements.read(from: package) == nil)
        #expect(RunMeasurements.polishRate(in: package) == nil)
    }

    @Test("The report names the machine, and never a path")
    func reportIsReadableAndCarriesNoPaths() throws {
        let measurements = RunMeasurements(
            engine: "whisper.cpp", concurrency: 1, audioSeconds: 60,
            stages: [.init(stage: "polishing", seconds: 12, realTimeFactor: 5)],
            totalSeconds: 20,
            polish: .init(sentences: 4, seconds: 12, audioSeconds: 60,
                          quotedRate: 1.4, quoteWasMeasuredHere: true))
        let lines = measurements.reportLines
        #expect(lines.contains { $0.contains("Machine:") })
        #expect(lines.contains { $0.contains("polish:") })
        // The report's printed promise is that it carries no paths. A device
        // name can be a person's name, and a path carries an account name.
        for line in lines {
            #expect(!line.contains("/"), "a path reached the report: \(line)")
            #expect(!line.contains(NSUserName()), "a user name reached the report")
        }
    }
}
