import Foundation
import VoxScriptaCore

/// Times POLISH on this device, on work that is the same everywhere.
///
/// ## Why a fixture and not a recording
///
/// ``RunMeasurements`` records what real jobs cost, which answers "is this
/// device fast enough for *my* recording". It cannot answer "is an iPhone 12
/// fast enough", because two people's recordings are different work: a
/// seventeen-minute interview and a two-minute memo differ by an order of
/// magnitude before the hardware is considered, and sentence length and
/// language change the per-call cost again. Numbers collected from beta users'
/// own recordings are not comparable with each other, so they cannot be
/// pooled, and pooling is the entire point of asking.
///
/// This runs a fixed script through the real polish path, so the only variable
/// left is the machine.
///
/// ## Why there is no audio in it
///
/// POLISH takes sentences, not sound. Driving a recogniser first would add its
/// cost to the measurement, need a speech model present, and on a device
/// without on-device recognition would not run at all — and the open question
/// is specifically the 0.5B language model, which has never run on a physical
/// phone. So the fixture is a transcript, and the recogniser is not involved.
///
/// ## Why load time is reported separately
///
/// Opening a 469 MB GGUF is most of what a person waits for the first time,
/// and it is the part that scales with storage speed rather than with the
/// model. Averaged into a per-sentence figure it would flatter a long run and
/// libel a short one, so the two are kept apart.
public struct PolishBenchmark: Sendable {

    /// What the run cost.
    public struct Result: Codable, Sendable, Equatable {
        /// Which backend actually ran, in the words provenance uses.
        public let backend: String
        public let sentences: Int
        /// Opening the model, which happens once and dominates a short run.
        public let loadSeconds: Double
        /// Polishing, excluding the load.
        public let polishSeconds: Double
        /// The figure to compare between devices.
        public let secondsPerSentence: Double
        /// How many the gauntlet accepted. Not a speed measure — it is here so
        /// that a device producing fast nonsense is not mistaken for a fast
        /// device.
        public let accepted: Int
        public let chip: String
        public let cores: Int
        public let memoryBytes: Int64
        public let thermalState: String?
        public let appVersion: String
        public let recordedAt: Date

        /// The lines a person reads, so every interface prints the same ones.
        public var reportLines: [String] {
            var lines = [
                "Machine:  \(chip), \(cores) cores, \(memoryBytes / 1_073_741_824) GB"
                    + (thermalState.map { ", thermal \($0)" } ?? ""),
                "Backend:  \(backend)",
                "Load:     \(String(format: "%.1f", loadSeconds))s",
                "Polish:   \(sentences) sentences in"
                    + " \(String(format: "%.1f", polishSeconds))s"
                    + " = \(String(format: "%.2f", secondsPerSentence))s each",
                "Accepted: \(accepted) of \(sentences)",
            ]
            if let thermalState, thermalState == "serious" || thermalState == "critical" {
                lines.append("This device was throttled. The figure above measures"
                             + " heat, not the model.")
            }
            return lines
        }
    }

    /// The script, fixed so two devices measure the same work.
    ///
    /// Ordinary disfluent speech of the kind POLISH exists for, in English, of
    /// deliberately mixed sentence length — a model's cost per call varies with
    /// token count, so a script of uniform sentences would measure one point on
    /// that curve and call it the device's speed.
    ///
    /// Changing this invalidates comparison with every figure already
    /// collected, which is why it is `static let` and not a parameter. If it
    /// ever must change, the version below changes with it.
    public static let scriptVersion = "polish-bench-1"

    public static let script = [
        "So, um, the thing is we never actually agreed on the date.",
        "I think it was Tuesday.",
        "And then, you know, the whole, the whole plan kind of fell apart because nobody had told the supplier that the order had already been cancelled the week before.",
        "Right.",
        "We sold five hundred units, uh, maybe five hundred and twenty, in the first month.",
        "That is not what the report says though.",
        "I mean, if you look at the numbers properly, and I did look at them, the growth is basically flat once you take out the one big customer.",
        "Okay, so what do we do now?",
    ]

    /// Runs the fixture through the real polish path.
    ///
    /// - Parameters:
    ///   - host: the model to time. Callers normally resolve one with
    ///     ``PolishBackendResolver`` first, so that the benchmark measures
    ///     whatever the app would really use.
    ///   - parameters: left at the shipping defaults, because a benchmark run
    ///     with different settings is not measuring the product.
    public static func run(
        host: any LanguageModelHosting,
        parameters: PolishParameters = .default,
        backendDescription: String,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Result {
        let clock = ContinuousClock()

        let loadElapsed = try await clock.measure { try await host.load() }

        var result: PolishResult?
        let polishElapsed = try await clock.measure {
            result = try await PolishProcessor().process(
                clean: fixture(), parameters: parameters, host: host, progress: progress)
        }
        await host.unload()

        guard let result else {
            throw VoxScriptaError.analysisFailed(
                stage: "polish benchmark", reason: "the polish pass produced nothing")
        }

        let seconds = polishElapsed.benchmarkSeconds
        let accepted = result.sentences.filter {
            $0.disposition != .fellBackToClean && $0.disposition != .modelFailed
        }.count

        return Result(
            backend: backendDescription,
            sentences: script.count,
            loadSeconds: loadElapsed.benchmarkSeconds,
            polishSeconds: seconds,
            secondsPerSentence: script.isEmpty ? 0 : seconds / Double(script.count),
            accepted: accepted,
            chip: DeviceProfile.chip,
            cores: DeviceProfile.cores,
            memoryBytes: DeviceProfile.memoryBytes,
            thermalState: DeviceProfile.thermalState,
            appVersion: VoxScripta.version,
            recordedAt: Date())
    }

    /// The script as a clean transcript, one segment per sentence.
    ///
    /// Timings are synthetic and evenly spaced. They have to be present — a
    /// segment without them is not a segment — and they are not measured by
    /// anything here, so they are arithmetic rather than a pretence of having
    /// come from audio.
    static func fixture() -> Transcript {
        var segments: [TranscriptSegment] = []
        var at = MediaTime.zero
        for sentence in script {
            let words = sentence.split(separator: " ").map(String.init)
            // Three words a second, which is ordinary speech, so the segment
            // lengths are at least plausible.
            let span = MediaTime.seconds(max(1.0, Double(words.count) / 3.0))
            let step = span.seconds / Double(max(1, words.count))
            var built: [Word] = []
            for (index, text) in words.enumerated() {
                let start = at + .seconds(Double(index) * step)
                built.append(Word(text: text,
                                  originalStart: start,
                                  originalEnd: start + .seconds(step * 0.8),
                                  confidence: 0.95))
            }
            segments.append(TranscriptSegment(
                originalStart: at, originalEnd: at + span,
                text: sentence, words: built, confidence: 0.95))
            at = at + span
        }
        return Transcript(
            variant: .clean, segments: segments,
            provenance: Provenance(promptVersion: scriptVersion))
    }
}

private extension Duration {
    /// Seconds as a Double. Named to avoid colliding with the same convenience
    /// in `VoxScriptaPipeline`, which is a different module and not visible
    /// here — two private extensions of the same name on the same type in one
    /// build is a thing the linker forgives and a reader does not.
    var benchmarkSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
