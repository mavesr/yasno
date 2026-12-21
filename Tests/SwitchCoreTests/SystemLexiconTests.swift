import XCTest
@testable import SwitchCore

/// Cases found by the scenario suite (docs/scenario-validation.md) on real sentences.
final class SystemLexiconTests: XCTestCase {
    let detector = Detector()
    let installed = KeyboardLayout.installed(enabledOnly: false)
    func layout(_ suffix: String) throws -> KeyboardLayout {
        try XCTUnwrap(installed.first { $0.id == "com.apple.keylayout." + suffix })
    }

    func testValidFormsOutsideTheFrequencyListAreNotRespelled() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let layouts = [abc, ru, uk]
        for word in ["песках", "сочетанием", "бабушек", "заболеваниях", "модулей"] {
            XCTAssertNil(detector.suggestCompleted(word, source: ru, layouts: layouts, correctSpelling: true), word)
        }
        for word in ["українці", "національних", "будівництвом"] {
            XCTAssertNil(detector.suggestCompleted(word, source: uk, layouts: layouts, correctSpelling: true), word)
        }
        for word in ["aufgetretene", "provocations", "libeled"] {
            XCTAssertNil(detector.suggestCompleted(word, source: abc, layouts: layouts, correctSpelling: true), word)
        }
        // A real slip is still repaired.
        XCTAssertEqual(detector.suggestCompleted("сегодян", source: ru, layouts: layouts, correctSpelling: true)?.replacement, "сегодня")
    }

    func testRussianWordsOnTheUkrainianLayoutAreNotRespelledAsUkrainian() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        for word in ["должна", "будешь", "Также"] {
            XCTAssertNil(detector.suggestCompleted(word, source: uk, layouts: [abc, ru, uk], correctSpelling: true), word)
        }
    }

    func testCyrillicWordsAreNotReadAsAddresses() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        XCTAssertNil(detector.suggest("действующее", source: ru, layouts: [abc, ru, uk]))
        XCTAssertNil(detector.suggest("звертаюсь", source: uk, layouts: [abc, ru, uk]))
        XCTAssertNil(detector.suggestWhileTyping("зароютс", source: ru, layouts: [abc, ru, uk]))
        XCTAssertEqual(detector.suggest("нфтвучюкг", source: ru, layouts: [abc, ru])?.replacement, "yandex.ru")
    }

    func testMacRussianCommaAndPeriodDoNotBlockConversion() throws {
        let abc = try layout("ABC"), ru = try layout("Russian")
        // Shift-6 and Shift-7 type , and . on the Mac Russian layout.
        XCTAssertEqual(detector.suggest("Eds^", source: abc, layouts: [abc, ru])?.replacement, "Увы,")
        XCTAssertEqual(detector.suggest("Nfr;t", source: abc, layouts: [abc, ru])?.replacement, "Также")
        // Unfinished: ; is still the ж key, so nothing converts yet.
        XCTAssertNil(detector.suggestWhileTyping("Nfr;", source: abc, layouts: [abc, ru]))
    }

    func testInitialsStayInSourceLanguageContext() throws {
        let abc = try layout("ABC"), ru = try layout("Russian")
        XCTAssertNil(detector.suggest("D", source: abc, layouts: [abc, ru], context: "The report was written by "))
        XCTAssertEqual(detector.suggest("d", source: abc, layouts: [abc, ru], preferredTargetID: ru.id)?.replacement, "в")
        // Lowercase letters are not initials: a Latin word earlier in the sentence does not keep them.
        for (typed, expected) in [("b", "и"), ("z", "я"), ("f", "а")] {
            XCTAssertEqual(detector.suggest(typed, source: abc, layouts: [abc, ru], preferredTargetID: ru.id,
                                            context: "Открой app ")?.replacement, expected, typed)
        }
    }

    func testSlipLikelihoodToleratesGuessesTwoEditsAway() throws {
        // Spelling-service guesses can differ by more than one letter; scoring one crashed the full run.
        let ru = try layout("Russian")
        XCTAssertEqual(Detector.slipLikelihood(typed: "качгулллся", intended: "качнулся", layout: ru), 0)
        XCTAssertEqual(Detector.slipLikelihood(typed: "качнулся", intended: "качнуллсяя", layout: ru), 0)
    }

    func testShortAndRareWordsAreRepaired() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let layouts = [abc, ru, uk]
        // Three- and four-letter words make up most missed slips in real sentences.
        for (typed, expected) in [("тчо", "что"), ("тэо", "это"), ("дял", "для"), ("hte", "the")] {
            let source = typed.first!.isASCII ? abc : ru
            XCTAssertEqual(detector.suggestCompleted(typed, source: source, layouts: layouts, correctSpelling: true)?.replacement,
                           expected, typed)
        }
        // Long inflections missing from the frequency list come from the spelling service.
        for (typed, expected) in [("забтлеваниях", "заболеваниях"), ("качгулся", "качнулся"), ("дрейфеут", "дрейфует")] {
            XCTAssertEqual(detector.suggestCompleted(typed, source: ru, layouts: layouts, correctSpelling: true)?.replacement,
                           expected, typed)
        }
        // A lowercase name or rare valid form is not respelled.
        XCTAssertNil(detector.suggestCompleted("кошмарит", source: ru, layouts: layouts, correctSpelling: true))
        // Names in lowercase (the service offers them capitalized) and loanwords with a
        // doubled letter the service lacks keep their spelling.
        for (word, source) in [("донбассе", ru), ("голливудском", ru), ("сергій", uk)] {
            XCTAssertNil(detector.suggestCompleted(word, source: source, layouts: layouts, correctSpelling: true), word)
        }
    }

    #if !canImport(AppKit)
    /// Linux looks for the words one edit away itself: Hunspell's suggestions take 70–200 ms.
    func testOneEditWordsComeFromTheDictionary() throws {
        let lexicon = SystemLexicon.shared
        try XCTSkipIf(lexicon.knows("тест", language: .ukrainian) == nil, "no Ukrainian dictionary here")
        for (typed, word) in [("теромінологію", "термінологію"), ("термнологію", "термінологію"), ("термінолоігю", "термінологію")] {
            XCTAssertEqual(lexicon.oneEditGuesses(typed, language: .ukrainian), [word], typed)
        }
        // Two words are as good as ten: the callers want the only one.
        XCTAssertEqual(lexicon.oneEditGuesses("термінологі", language: .ukrainian).count, 2)
        // Names typed in lowercase are not slips, and nothing is close to noise.
        XCTAssertEqual(lexicon.oneEditGuesses("сергій", language: .ukrainian), [])
        XCTAssertEqual(lexicon.oneEditGuesses("ккккгггг", language: .ukrainian), [])
    }
    #endif

    func testShortTechWordsConvertFromThreeKeys() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        XCTAssertEqual(detector.suggest("шщы", source: ru, layouts: [abc, ru, uk])?.replacement, "ios")
        XCTAssertEqual(detector.suggest("фзз", source: ru, layouts: [abc, ru, uk])?.replacement, "app")
    }
}
