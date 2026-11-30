import Foundation
import VoxScriptaCore
import VoxScriptaProject

/// Times the pipeline's stages without the pipeline having to be told to.
///
/// Every stage boundary already emits a `JobProgressReport` — that is how an
/// interface draws a progress bar — so the timeline is observable from outside
/// without threading a timer through fourteen call sites. `JobRunner.run`
/// wraps the caller's progress closure in one that notes each report here and
/// passes it on unchanged.
///
/// That is the whole mechanism, and it is worth saying why it is so small: the
/// alternative was a parameter on `advance` and on every stage method, which
/// would have put measurement code in the middle of the code being measured.
/// A progress report is already a statement that a stage began; nothing new
/// needed inventing.
///
/// ## What it cannot see
///
/// Stages are inferred from reports, so a stage that emits no report is
/// invisible, and the final stage's duration ends at the last report rather
/// than at the stage's true end. Both are acceptable for the question this
/// exists to answer — *how long did polishing take on this device* — and
/// neither should be presented as more precise than it is.
final class StageClock: @unchecked Sendable {
    private struct Entry {
        /// The job state, which is what makes a stage a stage.
        var state: JobState
        /// The first thing the stage said, as its name.
        var label: String
        var started: ContinuousClock.Instant
        var elapsed: Duration
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let begun = ContinuousClock.now

    /// Notes that a stage is now running.
    ///
    /// Grouped by `state`, not by the report's text. Transcription reports
    /// once per chunk and language detection reports its own finding, so
    /// keying on the sentence produced "Transcribing chunk 1 of 3",
    /// "Transcribing chunk 2 of 3" and "Language undetermined (en-US 40w×0.90,
    /// es-ES 40w×0.90)" as three separate stages — and would have produced
    /// different ones again in Spanish. A state is a fact about the pipeline;
    /// a detail string is a sentence for a progress bar.
    func note(_ report: JobProgressReport) {
        lock.lock()
        defer { lock.unlock() }
        let now = ContinuousClock.now
        if var last = entries.last {
            if last.state == report.state { return }
            last.elapsed = last.started.duration(to: now)
            entries[entries.count - 1] = last
        }
        entries.append(Entry(state: report.state, label: report.detail,
                             started: now, elapsed: .zero))
    }

    /// Closes the stage still running and hands back what was measured.
    private func closed() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        guard var last = entries.last else { return [] }
        last.elapsed = last.started.duration(to: ContinuousClock.now)
        var all = entries
        all[all.count - 1] = last
        return all
    }

    /// Writes what this run cost beside the project.
    ///
    /// Never throws and never propagates. Failing a finished job because its
    /// timing could not be recorded would be the tail wagging the dog, and a
    /// measurement that costs a transcript is not worth having.
    func record(
        project: Project,
        audioSeconds: Double,
        engine: String?,
        modelIdentity: String?,
        concurrency: Int,
        quotedRate: Double,
        quoteWasMeasuredHere: Bool
    ) {
        let measured = closed()
        guard !measured.isEmpty else { return }

        let stages = measured.map { entry in
            RunMeasurements.Stage(
                // The state's own name: stable, unlocalized, and the same
                // word in a report sent from a Spanish interface.
                stage: entry.state.rawValue,
                seconds: entry.elapsed.seconds,
                realTimeFactor: audioSeconds > 0 && entry.elapsed.seconds > 0
                    ? audioSeconds / entry.elapsed.seconds
                    : nil)
        }

        // The sentence count is already on disk: the polish stage writes its
        // per-sentence records to `polishReportURL`. Reading it back is why
        // nothing had to be threaded through the stage methods.
        var polish: RunMeasurements.Polish?
        let polishSeconds = measured
            .filter { $0.state == .polishing }
            .reduce(Duration.zero) { $0 + $1.elapsed }
            .seconds
        if polishSeconds > 0,
           let data = try? Data(contentsOf: project.package.polishReportURL),
           let records = try? JSONSerialization.jsonObject(with: data) as? [Any],
           !records.isEmpty {
            polish = RunMeasurements.Polish(
                sentences: records.count,
                seconds: polishSeconds,
                audioSeconds: audioSeconds,
                quotedRate: quotedRate,
                quoteWasMeasuredHere: quoteWasMeasuredHere)
        }

        let record = RunMeasurements(
            engine: engine,
            modelIdentity: modelIdentity,
            concurrency: concurrency,
            audioSeconds: audioSeconds,
            stages: stages,
            totalSeconds: begun.duration(to: ContinuousClock.now).seconds,
            polish: polish)
        try? record.write(to: project.package)
    }
}

extension Duration {
    /// Seconds as a Double, for a report a person reads.
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
