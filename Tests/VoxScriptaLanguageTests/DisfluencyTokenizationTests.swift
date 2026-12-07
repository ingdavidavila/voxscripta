import Testing
import Foundation
import VoxScriptaCore
@testable import VoxScriptaLanguage

/// The hyphen that carries the whole distinction.
///
/// "uh" is hesitation and CLEAN removes it. "uh-huh" is agreement and CLEAN
/// must keep it — deleting it turns "Uh-huh, we approved it" into "we approved
/// it" said by nobody, and in the worst case removes the answer to a question.
/// The lexicon draws that line across a hyphen, so anything that splits on
/// hyphens before asking destroys it.
///
/// A CI run reported this as a product defect: "fillers survived CLEAN: [ah]".
/// CLEAN had protected "ah-ha" correctly and the assertion had taken it apart
/// afterwards with `TextTokenizer`, which splits on every character that is
/// not a letter, number or apostrophe. These tests pin both halves so the
/// mistake cannot be made again in either direction.
@Suite("Disfluency tokenization")
struct DisfluencyTokenizationTests {

    @Test("Affirmations survive tokenization whole")
    func affirmationsStayWhole() {
        for text in ["Uh-huh, that is right.", "Mm-hmm.", "Ah-ha!", "Uh-uh, not that one."] {
            let tokens = DisfluencyLexicon.tokens(text)
            let flagged = tokens.filter { DisfluencyLexicon.isFiller($0, in: .english) }
            let note = "\(text) tokenized as \(tokens), flagged \(flagged)"
            #expect(flagged.isEmpty, "\(note)")
        }
    }

    @Test("The general tokenizer takes them apart, which is why this one exists")
    func theGeneralTokenizerDisagrees() {
        // Not a complaint about TextTokenizer: it is for comparing transcripts,
        // where "ah-ha" and "ah ha" should compare equal. It is simply the
        // wrong instrument for asking the lexicon a question, and this test is
        // here so that the difference is written down rather than rediscovered.
        let split = TextTokenizer.tokens("Uh-huh, that is right.")
        let note = "TextTokenizer no longer splits hyphens;"
            + " DisfluencyLexicon.tokens may no longer be needed"
        #expect(split.contains("uh"), "\(note)")
        #expect(DisfluencyLexicon.isFiller("uh", in: .english))
        #expect(!DisfluencyLexicon.isFiller("uh-huh", in: .english))
    }

    @Test("Real hesitation is still caught")
    func hesitationIsStillFound() {
        // The other direction: a tokenizer that preserved too much would stop
        // finding the fillers CLEAN is supposed to remove.
        let tokens = DisfluencyLexicon.tokens("So, um, the thing is, uh, we never agreed.")
        let flagged = tokens.filter { DisfluencyLexicon.isFiller($0, in: .english) }
        #expect(flagged.contains("um"))
        #expect(flagged.contains("uh"))
        #expect(!flagged.contains("thing"))
        #expect(!flagged.contains("agreed"))
    }

    @Test("Punctuation and case do not hide a filler")
    func punctuationDoesNotHide() {
        for text in ["Um...", "\"Uh,\"", "(um)", "UM", "Uh!"] {
            let flagged = DisfluencyLexicon.tokens(text)
                .filter { DisfluencyLexicon.isFiller($0, in: .english) }
            #expect(!flagged.isEmpty, "\(text) hid its filler")
        }
    }

    @Test("Spanish keeps its own affirmations")
    func spanishAffirmations() {
        // "ajá" and "mm-hmm" are agreement in Spanish too, and the Spanish
        // filler set contains bare "ah" — so the same hyphen problem applies.
        let tokens = DisfluencyLexicon.tokens("Mm-hmm, eso es.")
        let flagged = tokens.filter { DisfluencyLexicon.isFiller($0, in: .spanish) }
        #expect(flagged.isEmpty, "flagged \(flagged) in \(tokens)")
    }

    @Test("A word is not split at an apostrophe")
    func apostrophesSurvive() {
        // "don't" must not become "don" and "t": "t" is noise and "don" is a
        // word, and neither is what was said.
        #expect(DisfluencyLexicon.tokens("Don't, um, do that.").contains("don't"))
    }
}
