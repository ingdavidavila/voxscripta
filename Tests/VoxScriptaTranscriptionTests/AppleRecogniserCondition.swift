#if canImport(Speech)
import Foundation
@testable import VoxScriptaTranscription

/// Whether this machine can run the recogniser these suites are about.
///
/// Four suites in this target exist to measure *Apple's* recogniser: word
/// error rate on real speech, Spanish accuracy against a script, the corpus
/// measurement, and the two engine tests that pin Apple's own refusals. They
/// build `AppleSpeechEngine()` directly, by name, because that is their
/// subject.
///
/// GitHub's macOS runners have no on-device speech recognition. Every one of
/// those suites therefore failed there — eight issues in a run — with
/// `engineUnavailable`, and not one of the failures said anything about the
/// code. A suite that cannot run its subject has nothing to report, and a red
/// mark that means "this machine lacks a feature" teaches a reader to ignore
/// red marks.
///
/// So they skip, which `Docs/CONVENTIONS.md` rule 22 permits in exactly this
/// shape: a test may read the host "only to *skip* itself, never to decide
/// what it asserts". `PolishModelComparison` and `SpanishTests` already do the
/// same for a missing model and a missing similarity index.
///
/// Two things this deliberately does **not** do. It does not weaken an
/// assertion, so on any Mac with the recogniser every suite runs exactly as
/// before and a real regression still fails. And it does not make CI's silence
/// look like success: a skipped suite is reported as skipped, which is the
/// honest statement — *CI has never verified Apple's recogniser and
/// structurally cannot*, which is what the capability matrix has said about
/// the macOS and iPhone columns all along.
///
/// If a future runner image gains on-device recognition, these suites begin
/// running there by themselves. Nothing needs removing.
enum AppleRecogniser {
    /// True where `SpeechTranscriber` is actually usable, not merely where the
    /// Speech framework can be imported.
    ///
    /// The distinction is the whole point: `canImport(Speech)` is a fact about
    /// the SDK and is true on every Mac, while this is a fact about the
    /// machine. Confusing the two is what made `JobRunner.defaultEngine`
    /// choose an engine that could not run.
    static var isUsable: Bool { AppleSpeechEngine.isUsableOnThisMachine }
}
#endif
