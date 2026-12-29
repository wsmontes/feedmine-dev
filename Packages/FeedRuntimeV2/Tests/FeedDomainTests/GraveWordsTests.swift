import XCTest
@testable import FeedDomain

final class GraveWordsTests: XCTestCase {
    private let appLanguages = [
        "ar", "ca", "zh-Hans", "zh-Hant", "hr", "cs", "da", "nl", "en", "en-AU", "en-GB", "en-IN", "fi",
        "fr", "fr-CA", "de", "el", "he", "hi", "hu", "id", "it", "ja", "ko", "ms", "nb", "pl", "pt-BR",
        "pt-PT", "ro", "ru", "sk", "es", "es-419", "sv", "th", "tr", "uk", "vi",
    ]

    func testWordsMatchWholeWordsOnly() {
        XCTAssertEqual(GraveWords.mark("Guerra na Europa", language: "pt-BR"), true)
        XCTAssertEqual(GraveWords.mark("A guerrilha do marketing", language: "pt"), false)
        XCTAssertEqual(GraveWords.mark("GUERRA", language: "en"), false)
        XCTAssertEqual(GraveWords.mark("A GUERRA acabou", language: "pt"), true)
        XCTAssertEqual(GraveWords.mark("Uma tragédia anunciada", language: "pt"), true)
        XCTAssertEqual(GraveWords.mark("uma TRAGEDIA anunciada", language: "pt"), true)
        XCTAssertEqual(GraveWords.mark("uma historia qualquer", language: "en"), false)
        XCTAssertNil(GraveWords.mark("guerra", language: nil))
        XCTAssertNil(GraveWords.mark("guerra", language: "xx"))
    }

    func testEveryLanguageOfTheAppHasAListOrSaysNo() {
        for code in appLanguages {
            XCTAssertNotNil(GraveWords.mark("uma frase neutra", language: code), code)
        }
        XCTAssertEqual(GraveWords.mark("死亡事故がありました", language: "ja"), true)
        XCTAssertEqual(GraveWords.mark("发生死亡事故", language: "zh-Hans"), true)
        XCTAssertEqual(GraveWords.mark("มีผู้เสียชีวิต", language: "th"), true)
    }

    func testInflectedFormsAndOldLanguageCodesAreMarked() {
        let pt = ["vítimas", "feridos", "mortes", "morta", "assassinada", "guerras", "suicídio", "enchente",
                  "incêndio", "baleado"]
        for word in pt { XCTAssertEqual(GraveWords.mark("Uma notícia: \(word)", language: "pt"), true, word) }
        for phrase in ["A man was shot", "The victims were slain", "The floods came", "A suicide", "He drowned"] {
            XCTAssertEqual(GraveWords.mark(phrase, language: "en"), true, phrase)
        }
        for (phrase, code) in [("Las muertas", "es"), ("Ella fue asesinada", "es"), ("Ein Toter", "de"),
                               ("Ein Anschlag", "de"), ("Elles sont tuées", "fr"), ("Les guerres", "fr"),
                               ("Le vittime uccise", "it"), ("Le guerre", "it")] {
            XCTAssertEqual(GraveWords.mark(phrase, language: code), true, "\(code): \(phrase)")
        }
        XCTAssertEqual(GraveWords.mark("kematian", language: "in"), true)
        XCTAssertEqual(GraveWords.mark("Død i dag", language: "no"), true)
    }

    func testAccentsMatterForTurkishAndVietnamese() {
        XCTAssertEqual(GraveWords.mark("Çok öldü", language: "tr"), true)
        XCTAssertEqual(GraveWords.mark("Bu oldu", language: "tr"), false)
        XCTAssertEqual(GraveWords.mark("tự tử", language: "vi"), true)
        XCTAssertEqual(GraveWords.mark("từ từ", language: "vi"), false)
    }

    func testGraveComesFromTitleAndSummary() {
        let quiet = StoryFacts(
            id: 1, source: "s", media: "text", title: "Uma história", language: "pt", look: .magazine
        )
        let title = StoryFacts(id: 2, source: "s", media: "text", title: "Guerra", language: "pt", look: .magazine)
        let summary = StoryFacts(
            id: 3, source: "s", media: "text", title: "A story", text: "Several people died", language: "en",
            look: .magazine
        )
        let noLanguage = StoryFacts(id: 4, source: "s", media: "text", title: "Guerra", look: .magazine)
        XCTAssertFalse(quiet.isGrave)
        XCTAssertTrue(title.isGrave)
        XCTAssertTrue(summary.isGrave)
        XCTAssertFalse(noLanguage.isGrave, "nil language becomes false")
    }

    func testNothingIsLostOrReordered() {
        let base = Array(LookStories.arrive(LookStories.mixed, seed: 4).prefix(24))
        let marked = base.enumerated().map { index, story -> StoryFacts in
            var own = story
            if index % 5 == 0 {
                own.title = "Guerra: " + own.title
                own.language = "pt"
            }
            return own
        }
        let plain = PageComposer.compose(base, after: [], screensRead: 0, limit: 24, seed: 7)
        let withGrave = PageComposer.compose(marked, after: [], screensRead: 0, limit: 24, seed: 7)
        XCTAssertEqual(withGrave.map(\.stories), plain.map(\.stories))
        XCTAssertEqual(withGrave.flatMap(\.stories).sorted(), base.map(\.id).sorted())
    }
}
