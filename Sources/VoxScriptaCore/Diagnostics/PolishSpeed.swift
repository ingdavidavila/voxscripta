import Foundation

/// How long polishing takes, and where that number comes from.
///
/// POLISH is slower than the recording by two orders of magnitude more than
/// every other stage put together, so it is the only one worth warning a
/// reader about — and the warning is only as good as the figure behind it.
///
/// ## Why this is one type and not two constants
///
/// `1.4` was written twice: `AppModel.polishSecondsPerSecondOfAudio` for the
/// Apple apps and `Wire.polishSecondsPerSecondOfAudio` for everything that
/// reaches the engine through the C ABI. Both carried a comment arguing for
/// exactly one copy — Wire's said "two interfaces quoting different numbers
/// for the same wait would be two applications" — while being the second copy.
/// Nothing compared them, so they could drift silently and the only symptom
/// would be two platforms promising different waits for identical work.
///
/// ## What the number is, and what it is not
///
/// It is one measurement, on one developer Mac, with the bundled model:
/// seventeen minutes of Spanish took twenty-three minutes at one model call
/// per sentence. It is used to set expectations, which is why every interface
/// says "about".
///
/// It is **not** a fact about a phone. No physical iPhone or Android device
/// has ever been timed polishing anything — the 0.5B model has run on an
/// emulator and nowhere else — and a figure from an M-series Mac is a poor
/// guide to a thermally-limited phone running a different model through a
/// different runtime. That is why ``estimate(audioSeconds:measured:)`` takes a
/// measured value: once a device has polished something, its own number is
/// better than this one, and the estimate should stop being a claim about
/// hardware nobody has tested.
public enum PolishSpeed: Sendable {

    /// Seconds of polishing per second of recording, as measured on the
    /// machine named in this type's documentation.
    ///
    /// The fallback, used until the device has polished something itself.
    public static let referenceSecondsPerSecondOfAudio = 1.4

    /// How long polishing `audioSeconds` of recording should take here.
    ///
    /// - Parameter measured: seconds of polishing per second of audio, as
    ///   observed on *this* device. Pass nil before anything has been
    ///   measured, and the reference figure is used.
    public static func estimate(audioSeconds: Double, measured: Double? = nil) -> Double {
        guard audioSeconds > 0 else { return 0 }
        return audioSeconds * rate(measured: measured)
    }

    /// The rate to quote: this device's own, where it has one.
    public static func rate(measured: Double?) -> Double {
        guard let measured, measured.isFinite, measured > 0 else {
            return referenceSecondsPerSecondOfAudio
        }
        return measured
    }

    /// Whether a quoted estimate came from this device or from the reference.
    ///
    /// Worth distinguishing in a diagnostics report: "polish took twice the
    /// estimate" means something different when the estimate was a developer
    /// Mac's figure than when it was the phone's own from last week.
    public static func isMeasuredHere(_ measured: Double?) -> Bool {
        guard let measured else { return false }
        return measured.isFinite && measured > 0
    }
}
