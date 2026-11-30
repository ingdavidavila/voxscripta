import Foundation
import VoxScriptaCore

/// What a finished run cost, kept with the project that produced it.
///
/// ## Why this file exists at all
///
/// The pipeline has always measured itself — `voxscripta-cli` times every
/// stage and `VoxScriptaBench` has had `StageMeasurement` and
/// `BenchmarkReport` since §34 — and none of it was ever written down. The
/// numbers were printed to a terminal the apps do not have and discarded. So
/// the only performance figures this project owns come from a developer Mac
/// running the command line, and the one question that actually matters for
/// shipping — *can a phone polish a recording in a tolerable time* — has no
/// answer and no way to get one.
///
/// It cannot be answered by sending anything anywhere. §26 promises no
/// telemetry, the Android manifest declares `RECORD_AUDIO` and nothing else so
/// that promise is checkable from the Play listing, and CI fails the build if
/// `Sources/` so much as names `URLSession`. Those are not obstacles to work
/// around; the absence of a network is the product's main claim.
///
/// So the data comes back the way a diagnostics report comes back: it is
/// written here, beside the project, where the owner of the device can read it
/// and *choose* to send it. Nothing leaves on its own, and there is nothing to
/// turn off.
///
/// ## Why beside the project rather than in the manifest
///
/// The manifest is read to decide whether cached work can be reused, and its
/// schema is versioned for that reason — a project written by a newer build is
/// refused rather than misread. A timing has no bearing on whether a chunk can
/// be reused, so putting one in the manifest would mean a schema bump, and
/// every existing project would need migrating to record something optional.
/// A separate file is simply absent on an older project, which is the correct
/// reading: nothing was measured.
public struct RunMeasurements: Codable, Sendable, Equatable {

    /// One stage's cost.
    public struct Stage: Codable, Sendable, Equatable {
        public let stage: String
        public let seconds: Double
        /// Peak process footprint during the stage, where it was sampled.
        public let peakFootprint: Int64?
        /// Audio seconds processed per wall second. Higher is faster.
        public let realTimeFactor: Double?

        public init(stage: String, seconds: Double,
                    peakFootprint: Int64? = nil, realTimeFactor: Double? = nil) {
            self.stage = stage
            self.seconds = seconds
            self.peakFootprint = peakFootprint
            self.realTimeFactor = realTimeFactor
        }
    }

    /// What POLISH actually cost, against what was promised.
    public struct Polish: Codable, Sendable, Equatable {
        public let sentences: Int
        public let seconds: Double
        /// Seconds of polishing per second of recording, on this device.
        public let secondsPerSecondOfAudio: Double
        /// The rate the interface quoted before the run started.
        public let quotedRate: Double
        /// Whether that quote came from this device or from the reference
        /// figure. "Polish took twice the estimate" means something different
        /// when the estimate was a developer Mac's number.
        public let quoteWasMeasuredHere: Bool

        public init(sentences: Int, seconds: Double, audioSeconds: Double,
                    quotedRate: Double, quoteWasMeasuredHere: Bool) {
            self.sentences = sentences
            self.seconds = seconds
            self.secondsPerSecondOfAudio = audioSeconds > 0 ? seconds / audioSeconds : 0
            self.quotedRate = quotedRate
            self.quoteWasMeasuredHere = quoteWasMeasuredHere
        }
    }

    public let recordedAt: Date
    /// The machine, as `DeviceProfile` describes one: a model, never a device.
    public let chip: String
    public let cores: Int
    public let memoryBytes: Int64
    public let thermalState: String?
    public let appVersion: String
    public let engine: String?
    public let modelIdentity: String?
    public let concurrency: Int
    public let audioSeconds: Double
    public let stages: [Stage]
    public let totalSeconds: Double
    public let polish: Polish?

    public init(
        recordedAt: Date = Date(),
        chip: String = DeviceProfile.chip,
        cores: Int = DeviceProfile.cores,
        memoryBytes: Int64 = DeviceProfile.memoryBytes,
        thermalState: String? = DeviceProfile.thermalState,
        appVersion: String = VoxScripta.version,
        engine: String? = nil,
        modelIdentity: String? = nil,
        concurrency: Int = 1,
        audioSeconds: Double,
        stages: [Stage] = [],
        totalSeconds: Double,
        polish: Polish? = nil
    ) {
        self.recordedAt = recordedAt
        self.chip = chip
        self.cores = cores
        self.memoryBytes = memoryBytes
        self.thermalState = thermalState
        self.appVersion = appVersion
        self.engine = engine
        self.modelIdentity = modelIdentity
        self.concurrency = concurrency
        self.audioSeconds = audioSeconds
        self.stages = stages
        self.totalSeconds = totalSeconds
        self.polish = polish
    }

    // MARK: - Reading and writing

    /// Reads a project's measurements, or nil when nothing was measured.
    ///
    /// Never throws. A measurement is an aside: a corrupt or half-written one
    /// must not stop a project opening, which is the opposite of how the
    /// manifest is treated.
    public static func read(from package: ProjectPackage) -> RunMeasurements? {
        try? AtomicFile.readJSON(RunMeasurements.self, from: package.measurementsURL)
    }

    /// Writes measurements beside the project.
    ///
    /// - Throws: only what the filesystem throws. Callers should swallow it —
    ///   failing a finished job because its timing could not be recorded would
    ///   be the tail wagging the dog.
    public func write(to package: ProjectPackage) throws {
        try AtomicFile.writeJSON(self, to: package.measurementsURL)
    }

    /// This device's own polishing rate, from its last run that polished.
    ///
    /// What ``PolishSpeed`` takes as `measured`, so the next estimate a reader
    /// sees is their machine's figure rather than the reference one.
    public static func polishRate(in package: ProjectPackage) -> Double? {
        guard let polish = read(from: package)?.polish,
              polish.secondsPerSecondOfAudio > 0 else { return nil }
        return polish.secondsPerSecondOfAudio
    }

    /// The lines a person reads in a diagnostics report.
    ///
    /// Formatted here so every interface prints the same thing: a report that
    /// five platforms each render differently is five reports.
    public var reportLines: [String] {
        var lines = ["Machine:  \(chip), \(cores) cores,"
                     + " \(memoryBytes / 1_073_741_824) GB"
                     + (thermalState.map { ", thermal \($0)" } ?? "")]
        lines.append("Recording: \(String(format: "%.1f", audioSeconds))s"
                     + ", total \(String(format: "%.1f", totalSeconds))s"
                     + ", concurrency \(concurrency)")
        for stage in stages {
            var line = "  \(stage.stage): \(String(format: "%.1f", stage.seconds))s"
            if let factor = stage.realTimeFactor {
                line += " (\(String(format: "%.1f", factor))× real time)"
            }
            lines.append(line)
        }
        if let polish {
            lines.append("  polish: \(polish.sentences) sentences in"
                         + " \(String(format: "%.1f", polish.seconds))s"
                         + " = \(String(format: "%.2f", polish.secondsPerSecondOfAudio))×"
                         + " audio, quoted \(String(format: "%.2f", polish.quotedRate))×"
                         + (polish.quoteWasMeasuredHere ? " (this device)" : " (reference)"))
        }
        return lines
    }
}
