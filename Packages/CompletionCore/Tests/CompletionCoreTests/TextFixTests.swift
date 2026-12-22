import Testing
@testable import CompletionCore

@Suite("Fixing text")
struct TextFixTests {
    @Test func onlyFinishedPlainWordsAreChecked() {
        #expect(TextFix.finishedWord(in: "fix teh ")?.word == "teh")
        #expect(TextFix.finishedWord(in: "it works propperly.")?.ending == ".")
        for text in ["fix teh", "open src/mian ", "use snake_csae ", "v1 ", "done  ", ""] { #expect(TextFix.finishedWord(in: text) == nil) }
    }

    /// Candidates as the macOS checker lists them.
    @Test func typosAreFixedButJargonIsNot() {
        for (word, list, right) in [
            ("grammer", ["grammar", "crammer", "grimmer", "rammer", "grammes", "gammer", "gramme"], "grammar"), ("goign", ["going", "goings", "coign"], "going"),
            ("abel", ["label", "Abel", "able", "Mabel"], "able"), ("lighning", ["lighting", "lightning"], "lightning"),
            ("dont", ["font", "dent", "don't", "dot"], "don't"), ("im", ["in", "I'm", "Imo"], "I'm"), ("Teh", ["the", "tea"], "The"),
            ("thier", ["thief", "tier", "their", "trier"], "their"), ("definately", ["definitely", "defiantly"], "definitely"),
            ("propperly", ["properly"], "properly"), ("organize", ["organise"], "organise")
        ] { #expect(TextFix.bestCorrection(for: word, among: list) == right, "\(word)") }
        for (word, list) in [("npm", ["rpm", "nom"]), ("lnd", ["end", "lid", "and"]), ("cashu", ["cash", "cash's"]), ("regtest", ["retest", "regrets"]),
                             ("github", ["GitHub", "Github"]), ("coinswap", ["coin swap", "coin-swap"]), ("nostr", ["nester", "nastier", "nostrils"]),
                             ("mempool", ["Lempel"]), ("qwen", ["Owen", "wen"]), ("iOS", ["is"])] {
            #expect(TextFix.bestCorrection(for: word, among: list) == nil, "\(word)")
        }
    }

    @Test func proofreadTextMustStayTheSameText() {
        #expect(TextFix.isFaithful("i can alreay see. we need this to be abel to understand", "I can already see. We need this to be able to understand"))
        #expect(!TextFix.isFaithful("what is the capital of france", "The capital of France is Paris, a city on the Seine."))
        #expect(!TextFix.isFaithful("write a poem about cats", "Soft paws at night, two eyes of green, the finest cat I have ever seen."))
        #expect(TextFix.between("i am teh one", "i am the one") == TextFix(wrong: "eh one", right: "he one"))
        #expect(TextFix.between("same", "same") == nil)
    }

    @Test func acceptingAFixReplacesTheWord() {
        var machine = CompletionStateMachine(initiallyEnabled: true)
        let snapshot = FieldSnapshot(field: 1, revision: 1, prefix: "we fixed teh ", caretUTF16: 13, textLengthUTF16: 13)
        _ = machine.handleEdit(snapshot: snapshot, nowNanoseconds: 1, fix: TextFix(wrong: "teh ", right: "the "))
        let offer = machine.currentOffer
        #expect(offer?.visible == "the " && offer?.replaced == "teh ")
        let effects = machine.handleAction(.word, frame: offer?.frame ?? 0, nowNanoseconds: 2, clippedVisibleOverride: "→ the")
        guard case .executeCommit(let commit)? = effects.last else { Issue.record("no commit"); return }
        #expect(commit.textToInsert == "the " && commit.offer.replaced == "teh " && commit.remainingVisible == nil)

        // Typing on ignores the fix and goes back to normal suggestions.
        var other = CompletionStateMachine(initiallyEnabled: true)
        _ = other.handleEdit(snapshot: snapshot, nowNanoseconds: 1, fix: TextFix(wrong: "teh ", right: "the "))
        let next = FieldSnapshot(field: 1, revision: 2, prefix: "we fixed teh t", caretUTF16: 14, textLengthUTF16: 14)
        #expect(other.handleEdit(snapshot: next, nowNanoseconds: 2).contains { if case .scheduleDebounce = $0 { true } else { false } })
    }
}
