import Testing
import Foundation
@testable import VoxScriptaCore

/// The default transcription locale, and the list it has to belong to.
///
/// This suite exists because the default used to be a bare `"en-US"` written
/// out in eight places — the CLI's two entry points, the desktop's
/// `AppSettings`, `ProjectManifest`'s initializer, `ProjectStore.create`,
/// `TranscriptionEngine.Options`, and two mock engines. Eight literals cannot
/// be kept in step by reading them, and the locale is recorded in a
/// transcript's provenance, so a disagreement between the default the command
/// line assumes and the one the app saves would be baked into finished work
/// rather than noticed.
///
/// So there is one constant now, and these are the things about it a program
/// can check: that the app offers it, that it leads its language's list, and
/// that the text stages have lexicons for it.
@Suite("Default transcription locale")
struct TranscriptLanguageDefaultTests {

    @Test("The default is a locale the app actually offers")
    func defaultIsOffered() {
        // A default outside `offeredLocales` would be a language picker that
        // cannot display the value it starts on — the dropdown falls back to
        // `locales.first`, so the screen would show one locale while the
        // settings held another.
        let offered = TranscriptLanguage.allCases.flatMap(\.offeredLocales)
        #expect(offered.contains(TranscriptLanguage.defaultLocaleIdentifier))
    }

    @Test("The default is the first locale of the language it belongs to")
    func defaultLeadsItsLanguage() {
        let language = try! #require(
            TranscriptLanguage(localeIdentifier: TranscriptLanguage.defaultLocaleIdentifier))
        // `offeredLocales` is documented as "most common first", and the
        // default should be that one rather than an arbitrary member: whoever
        // reorders the list is the person deciding what the default ought to
        // be, and this makes them do both or neither.
        #expect(language.offeredLocales.first == TranscriptLanguage.defaultLocaleIdentifier)
    }

    @Test("The text stages have lexicons for the default")
    func defaultIsSupported() {
        // A default the text stages do not know would mean a fresh install
        // producing verbatim-only transcripts with POLISH declining, for no
        // reason the user chose.
        #expect(TranscriptLanguage(localeIdentifier: TranscriptLanguage.defaultLocaleIdentifier)
                != nil)
    }
}
