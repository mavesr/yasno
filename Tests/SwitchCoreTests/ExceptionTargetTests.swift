import XCTest
@testable import SwitchCore

/// The user's exceptions are their own words: left alone when typed as listed, and switched
/// to when typed with the same keys in another layout.
final class ExceptionTargetTests: XCTestCase {
    let detector = Detector()
    let installed = KeyboardLayout.installed(enabledOnly: false)
    func layout(_ suffix: String) throws -> KeyboardLayout {
        try XCTUnwrap(installed.first { $0.id == "com.apple.keylayout." + suffix })
    }
    /// A real list, as AppModel passes it: lowercased.
    let exceptions: Set<String> = ["баера", "баер", "баєр", "гео", "трафик", "фармер", "фармера", "фармеру",
                                   "трафика", "peitaro", "гугл", "гугла", "ща"]

    func testExceptionTypedInTheLatinLayoutSwitchesToItsWord() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let active = [abc, ru, uk]
        for (typed, expected) in [("ueuk", "гугл"), ("Ueuk", "Гугл"), ("ueukf", "гугла"), ("afhvth", "фармер"),
                                  ("nhfabr", "трафик"), ("utj", "гео"), (",fth", "баер"), ("<fth", "Баер")] {
            let result = detector.suggest(typed, source: abc, layouts: active, ignored: exceptions, preferredTargetID: ru.id)
            XCTAssertEqual(result?.replacement, expected, typed)
            XCTAssertEqual(result?.target.id, ru.id, typed)
            XCTAssertTrue(detector.maySuggest(typed, source: abc, layouts: active, ignored: exceptions), typed)
        }
    }

    func testExceptionThatOnlyOneLayoutSpellsSelectsThatLayout() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // є is on the ' key of the Ukrainian layout only; the Russian one has э there.
        let result = detector.suggest(",f'h", source: abc, layouts: [abc, ru, uk], ignored: exceptions, preferredTargetID: ru.id)
        XCTAssertEqual(result?.replacement, "баєр")
        XCTAssertEqual(result?.target.id, uk.id)
    }

    func testLatinExceptionTypedInACyrillicLayout() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        for (typed, source) in [("Зушефкщ", ru), ("Зушефкщ", uk), ("зушефкщ", ru)] {
            let result = detector.suggest(typed, source: source, layouts: [abc, ru, uk], ignored: exceptions)
            XCTAssertEqual(result?.replacement.lowercased(), "peitaro", typed)
            XCTAssertEqual(result?.target.id, abc.id, typed)
        }
    }

    func testExceptionWithoutAPreferenceStillSwitches() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // гугл is typed with the same keys in Russian and Ukrainian: the first such layout is taken.
        let result = detector.suggest("ueuk", source: abc, layouts: [abc, ru, uk], ignored: exceptions)
        XCTAssertEqual(result?.replacement, "гугл")
        XCTAssertEqual(detector.suggest("ueuk", source: abc, layouts: [abc, ru, uk], ignored: exceptions,
                                        preferredTargetID: uk.id)?.target.id, uk.id)
        // The sentence so far decides before the remembered layout does.
        XCTAssertEqual(detector.suggest("ueuk", source: abc, layouts: [abc, ru, uk], ignored: exceptions,
                                        preferredTargetID: uk.id, context: "закинь на этот ")?.target.id, ru.id)
    }

    func testAValidWordOfTheTypedLayoutIsNeverTurnedIntoAnException() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // "of" is typed with the keys of ща.
        for word in ["of", "Of", "OF"] {
            XCTAssertNil(detector.suggest(word, source: abc, layouts: [abc, ru, uk], ignored: exceptions, preferredTargetID: ru.id), word)
        }
        XCTAssertNil(detector.suggestCompleted("of", source: abc, layouts: [abc, ru, uk], ignored: exceptions,
                                               preferredTargetID: ru.id, correctSpelling: true))
    }

    func testExceptionsTypedAsListedStay() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        for word in ["гугл", "Гугл", "ща", "гео", "трафик", "фармеру", "баер"] {
            XCTAssertNil(detector.suggestCompleted(word, source: ru, layouts: [abc, ru, uk], ignored: exceptions,
                                                   preferredTargetID: ru.id, correctSpelling: true), word)
            XCTAssertFalse(detector.maySuggestCompleted(word, source: ru, layouts: [abc, ru, uk], ignored: exceptions,
                                                        correctSpelling: true), word)
        }
        XCTAssertNil(detector.suggest("Peitaro", source: abc, layouts: [abc, ru, uk], ignored: exceptions))
        // Typed on the Ukrainian layout with the same keys: nothing to change, no layout to switch.
        XCTAssertNil(detector.suggest("гугл", source: uk, layouts: [abc, ru, uk], ignored: exceptions))
    }

    func testPunctuationAroundAnException() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let active = [abc, ru, uk]
        // A literal comma typed after the word (the б key), and the Russian layout's own
        // comma and period on Shift-6 and Shift-7.
        for (typed, expected) in [("ueuk,", "гугл,"), ("ueuk!", "гугл!"), ("ueuk^", "гугл,"), ("ueuk&", "гугл.")] {
            XCTAssertEqual(detector.suggest(typed, source: abc, layouts: active, ignored: exceptions,
                                            preferredTargetID: ru.id)?.replacement, expected, typed)
        }
        let request = CorrectionRequest(text: "«ueuk", source: abc, layouts: active, ignored: exceptions,
                                        preferredTargetID: ru.id, correctSpelling: true, whileTyping: false)
        XCTAssertEqual(detector.correction(request, context: "")?.replacement, "«гугл")
    }

    func testExceptionSwitchesWhileTypedOnceItIsComplete() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let active = [abc, ru, uk]
        XCTAssertTrue(detector.maySuggestWhileTyping("ueuk", source: abc, layouts: active, ignored: exceptions))
        XCTAssertEqual(detector.suggestWhileTyping("ueuk", source: abc, layouts: active, ignored: exceptions,
                                                   preferredTargetID: ru.id)?.replacement, "гугл")
        // Three letters wait for a pause or Space.
        XCTAssertEqual(detector.suggestAfterPause("utj", source: abc, layouts: active, ignored: exceptions,
                                                  preferredTargetID: ru.id)?.replacement, "гео")
    }

    func testTheStartOfAnExceptionIsNotSwitchedAwayWhileTyped() throws {
        let abc = try layout("ABC"), ru = try layout("Russian")
        // Without the exception вумудщ… is "develo…" typed in the wrong layout.
        let typed = "вумудщ"
        XCTAssertNotNil(detector.suggestWhileTyping(typed, source: ru, layouts: [abc, ru]))
        XCTAssertNil(detector.suggestWhileTyping(typed, source: ru, layouts: [abc, ru], ignored: ["вумудщзук"]))
        XCTAssertFalse(detector.maySuggestWhileTyping(typed, source: ru, layouts: [abc, ru], ignored: ["вумудщзук"]))
        XCTAssertNil(detector.suggestAfterPause("вум", source: ru, layouts: [abc, ru], ignored: ["вумудщзук"]))
    }

    func testExceptionBetweenTheCyrillicLayouts() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // и is typed with the key that gives і on the Apple Ukrainian layout.
        let result = detector.suggest("бзіньк", source: uk, layouts: [abc, ru, uk], ignored: ["бзиньк"])
        XCTAssertEqual(result?.replacement, "бзиньк")
        XCTAssertEqual(result?.target.id, ru.id)
        // A real Ukrainian word stays, even if its keys spell an exception in Russian.
        XCTAssertNil(detector.suggest("привіт", source: uk, layouts: [abc, ru, uk], ignored: ["прывит"]))
    }

    func testCapitalsAndDigitsInExceptions() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let active = [abc, ru, uk]
        XCTAssertEqual(detector.suggest("UEUK", source: abc, layouts: active, ignored: exceptions,
                                        preferredTargetID: ru.id)?.replacement, "ГУГЛ")
        XCTAssertEqual(detector.suggest("пзе4", source: ru, layouts: active, ignored: ["gpt4"])?.replacement, "gpt4")
        // The request canonicalises apostrophes: an exception written with ' matches ʼ.
        let request = CorrectionRequest(text: "g`znm", source: abc, layouts: active, ignored: ["п'ять"],
                                        preferredTargetID: uk.id, correctSpelling: false, whileTyping: false)
        XCTAssertEqual(detector.correction(request, context: "").map { WordText.canonical($0.replacement) }, "п'ять")
    }
}
