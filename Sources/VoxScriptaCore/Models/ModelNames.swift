import Foundation

/// The filenames of the models the app looks for.
///
/// One place, because these names are a contract between code that never sees
/// the other side. The Swift engines decide what to open; Android's
/// `ModelStore.kt` decides what to download and where to put it. They agreed
/// only by coincidence: `ggml-small.bin`, `ggml-base.bin` and `polish.gguf`
/// were each written out twice, in two languages, with nothing holding them
/// together.
///
/// Renaming a model is the failure that mattered. Change it in Swift and
/// Android keeps downloading the old name, which is not a build error or a
/// crash — the file simply is not where the engine looks, so the device
/// reports "no bundled model" and runs without POLISH. That is the exact
/// silent-feature-loss this project has already been bitten by once, which is
/// why `ModelSearch` exists at all.
///
/// So: this type is the Swift source of truth, `Tools/model-names.txt` is the
/// cross-language pin, and `Tools/check-conventions.sh` fails the build when
/// Swift, Kotlin and that file stop agreeing — the same arrangement that holds
/// the five ABI pins together.
///
/// Note what is deliberately *not* here. `polish-0.5b.gguf` is a source file
/// that `Tools/stage-polish-model.sh` copies into place **as** `polish.gguf`,
/// because the engine knows one polish name and the phone build simply puts a
/// smaller model behind it. It is a packaging input, never something code
/// opens, so pinning it here would suggest the engine might ask for it.
public enum ModelNames {

    /// The preferred transcription model.
    ///
    /// Small before base because the corpus is not close — see
    /// `WhisperEngine.defaultModelURL()`, which carries the measurements.
    public static let preferredWhisper = "ggml-small.bin"

    /// The transcription model a checkout that fetched only base still has.
    public static let fallbackWhisper = "ggml-base.bin"

    /// The only name the polish stage opens, whichever model is behind it.
    public static let polish = "polish.gguf"

    /// Both transcription names, in the order the engine tries them.
    ///
    /// Ordered rather than a set: "small first, then base" is the behaviour,
    /// and Android's `NAMES` list has to download them in the same order for
    /// the engine's preference to mean anything on a phone.
    public static let whisper = [preferredWhisper, fallbackWhisper]

    /// Every name code opens, for a gate or a diagnostic to enumerate.
    public static let all = whisper + [polish]
}
