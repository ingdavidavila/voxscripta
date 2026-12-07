import Testing
import Foundation
import VoxScriptaCore
import VoxScriptaTranscription
import VoxScriptaProject
@testable import VoxScriptaPipeline

/// What a project records about the engine that made it.
///
/// `ProjectManifest.engineID` defaulted to Apple's recogniser and no caller
/// passed anything else, so every project created on Windows, Linux or
/// Android claimed `apple.speech-transcriber` for a transcript whisper.cpp
/// produced. Two things were wrong with that: the manifest is a file a user
/// can open, and `ResumePlanner` hashes the transcription stage on this value,
/// so the field is load-bearing rather than descriptive.
///
/// Found by the Windows session while investigating something else entirely.
@Suite("Manifest engine identity")
struct ManifestEngineTests {

    @Test("The default engine names the recogniser this machine will use")
    func defaultEngineMatchesTheMachine() {
        // This asserted `canImport(Speech)` implies `.appleSpeech`, which was
        // true while the choice was made at compile time and became false when
        // it moved to a runtime check. A Mac without on-device recognition —
        // a CI runner, a VM, a managed machine with dictation off — now gets
        // whisper.cpp, because the alternative was a Mac that could not
        // transcribe at all with whisper linked into the same binary and
        // unused.
        //
        // So the assertion is about what this machine can do, not about what
        // platform it is. That also makes it a test of the rule rather than of
        // the host: it exercises the same branch wherever it runs, which is
        // what CONVENTIONS rule 22 asks for.
        let identifier = JobRunner.defaultEngine().identifier
        #if canImport(Speech)
        let expected: EngineID = AppleSpeechEngine.isUsableOnThisMachine
            ? .appleSpeech : .whisper
        let note = "on-device recognition usable:"
            + " \(AppleSpeechEngine.isUsableOnThisMachine)"
        #expect(identifier == expected, "\(note)")
        #else
        #expect(identifier == .whisper)
        #endif
    }

    @Test("The engine reaches the resume hash, so changing it invalidates")
    func engineChangesTheTranscriptionHash() {
        // The point of recording it. Two projects identical but for the
        // engine must not share cached chunks: that is how one transcript
        // ends up half Apple's words and half whisper's.
        func inputs(_ engine: EngineID) -> StageInputs {
            StageInputs(
                sourceContentHash: "same",
                frameGeometryDescription: "same",
                silenceParameters: .default,
                chunkParameters: .default,
                engineID: engine,
                locale: "en-US",
                concurrency: 4,
                modelIdentity: "",
                cleanDescription: "same",
                polishDescription: "same")
        }
        #expect(inputs(.appleSpeech).hash(for: .transcription)
                != inputs(.whisper).hash(for: .transcription))
    }

    @Test("A Mac that can recognise speech still says Apple, so libraries keep")
    func workingMacsHashAsBefore() {
        // The invariant this has always been about: on a Mac where Apple's
        // recogniser works, the default must still be Apple, because the
        // engine is part of the transcription hash and a changed default
        // re-transcribes every project in everyone's library on first open.
        //
        // The runtime fallback preserves it exactly — where the recogniser is
        // usable, nothing moved.
        //
        // Where it is *not* usable the default is now whisper, and that is a
        // strict improvement rather than the risk it first looks like: such a
        // Mac could not transcribe at all before. Opening an existing Apple
        // project on it used to reach `prepare()` and fail with
        // `engineUnavailable`; now the hash differs, the project re-transcribes
        // with whisper, and the person gets a transcript instead of an error.
        #if canImport(Speech)
        guard AppleSpeechEngine.isUsableOnThisMachine else { return }
        #expect(JobRunner.defaultEngine().identifier == EngineID.appleSpeech)
        #endif
    }
}
