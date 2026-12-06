import XCTest
@testable import SwitchCore

/// Russian typed on the Ukrainian layout and Ukrainian typed on the Russian one. The two
/// layouts share most keys, so the text looks almost right: спасібо, билі, воны.
final class CyrillicLayoutTests: XCTestCase {
    let detector = Detector()
    let installed = KeyboardLayout.installed(enabledOnly: false)
    func layout(_ suffix: String) throws -> KeyboardLayout {
        try XCTUnwrap(installed.first { $0.id == "com.apple.keylayout." + suffix })
    }
    /// The layout the user chose last is the one the word was typed in, unless `remembered` names another.
    func completed(_ typed: String, on source: KeyboardLayout, context: String = "", remembered: KeyboardLayout? = nil) throws -> Suggestion? {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        return detector.suggestCompleted(typed, source: source, layouts: [abc, ru, uk], preferredTargetID: (remembered ?? source).id,
                                         context: context, correctSpelling: true)
    }

    func testARussianWordOnTheUkrainianLayoutIsSwitchedThoughAUkrainianWordIsOneLetterAway() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        // єнот, селі, нічого and котрий are one letter away; билі, било and люді are rare forms of било and люд.
        for intended in ["этот", "если", "ничего", "спасибо", "который", "жизни", "должны", "были", "было", "люди"] {
            let typed = try XCTUnwrap(ru.convert(intended, to: uk), intended)
            XCTAssertNotEqual(typed, intended)
            XCTAssertNil(detector.rank(typed, languages: [.ukrainian]), typed)
            for context in ["", "Добре. "] {
                let result = try completed(typed, on: uk, context: context)
                XCTAssertEqual(result?.replacement, intended, typed)
                XCTAssertEqual(result?.target.id, ru.id, typed)
            }
        }
    }

    func testAUkrainianWordOnTheRussianLayoutIsSwitchedThoughARussianWordIsOneLetterAway() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        for intended in ["мені", "вони", "більше", "ніколи", "завжди", "тоді", "тільки", "після"] {
            let typed = try XCTUnwrap(uk.convert(intended, to: ru), intended)
            XCTAssertNotEqual(typed, intended)
            XCTAssertNil(detector.rank(typed, languages: [.russian]), typed)
            for context in ["", "Хорошо. "] {
                let result = try completed(typed, on: ru, context: context)
                XCTAssertEqual(result?.replacement, intended, typed)
                XCTAssertEqual(result?.target.id, uk.id, typed)
            }
        }
    }

    func testAWordOnlyTheSpellingServiceKnowsIsSwitchedToo() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        // Neither list has гимнастический or мелькнули; the spelling service knows both. A
        // name the list lacks (Кузьмину) is switched the same way: scenario runs showed the
        // forgotten layout is far more common.
        try XCTSkipUnless(SystemLexicon.shared.knows("гимнастический", language: .russian) == true
                          && SystemLexicon.shared.knows("мелькнули", language: .russian) == true)
        for intended in ["гимнастический", "мелькнули"] {
            let typed = try XCTUnwrap(ru.convert(intended, to: uk))
            XCTAssertEqual(try completed(typed, on: uk)?.replacement, intended, typed)
        }
    }

    func testARareFormGivesWayOnlyToAnEverydayWordOfTheOtherCyrillicLayout() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        try XCTSkipUnless(SystemLexicon.shared.knows("мислі", language: .ukrainian) == true
                          && SystemLexicon.shared.knows("билі", language: .ukrainian) == true)
        XCTAssertNil(detector.rank("мислі", languages: [.ukrainian]))
        // мислі is a form of мисль with the keys of мысли, a word beyond the thousand most common.
        XCTAssertNil(try completed("мислі", on: uk))
        // билі is as rare a form, with the keys of были.
        XCTAssertEqual(try completed("билі", on: uk)?.replacement, "были")
        XCTAssertEqual(try completed("билі", on: uk)?.target.id, ru.id)
    }

    func testRareFormsAfterTheListAreKnownWithoutTheSpellingService() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        // Windows has no spelling service: the lists name the forms whose keys spell a word
        // of another layout.
        let lexicon = SystemLexicon.shared, enabled = lexicon.isEnabled
        lexicon.isEnabled = false
        defer { lexicon.isEnabled = enabled }
        XCTAssertTrue(detector.knowsForm("мислі", languages: [.ukrainian]))
        XCTAssertTrue(detector.knowsForm("воны", languages: [.russian]))
        XCTAssertNil(detector.rank("мислі", languages: [.ukrainian]))
        XCTAssertNil(try completed("мислі", on: uk))
        XCTAssertEqual(try completed("билі", on: uk)?.target.id, ru.id)
        XCTAssertEqual(try completed("воны", on: ru)?.target.id, uk.id)
    }

    func testInsideASentenceOfTheTypedLanguageASlipStaysInIt() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        // нічего is нічого with a slip, люді is люди: the sentence is Ukrainian.
        for (typed, context) in [("нічего", "він мені "), ("люді", "це були "), ("одін", "він був ")] {
            let result = try completed(typed, on: uk, context: context)
            XCTAssertNotEqual(result?.target.id, ru.id, typed)
        }
        XCTAssertEqual(try completed("нічего", on: uk, context: "він мені ")?.replacement, "нічого")
        // мени is меня with a slip: the sentence is Russian.
        for (typed, context) in [("мени", "он у "), ("тильки", "это было ")] {
            let result = try completed(typed, on: ru, context: context)
            XCTAssertNotEqual(result?.target.id, uk.id, typed)
        }
    }

    func testAWordOfTheTypedLanguageAndOneTheOtherLayoutSpellsAlikeStay() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        for word in ["привет", "хорошо", "что", "сегодня"] {
            XCTAssertNil(try completed(word, on: uk), word)
            XCTAssertNil(try completed(word, on: uk, context: "Привет, как дела. "), word)
        }
        for word in ["привіт", "добре", "що", "сьогодні", "він", "мені"] {
            XCTAssertNil(try completed(word, on: uk), word)
            XCTAssertNil(try completed(word, on: uk, context: "он сказал что "), word)
        }
        for word in ["привет", "хорошо", "что", "сегодня", "они", "меня"] {
            XCTAssertNil(try completed(word, on: ru), word)
            XCTAssertNil(try completed(word, on: ru, context: "він сказав що "), word)
        }
    }
}
