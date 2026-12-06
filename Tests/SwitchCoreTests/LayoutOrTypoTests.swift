import XCTest
@testable import SwitchCore

/// Text that another layout turns into a word, and that is also one slip away from a word of
/// the layout it was typed in: the likelier of the two readings wins. With spelling correction
/// on, the app remembers a Cyrillic layout only, so a Latin word never has the preference.
final class LayoutOrTypoTests: XCTestCase {
    let detector = Detector()
    let installed = KeyboardLayout.installed(enabledOnly: false)
    func layout(_ suffix: String) throws -> KeyboardLayout {
        try XCTUnwrap(installed.first { $0.id == "com.apple.keylayout." + suffix })
    }
    func completed(_ typed: String, on source: KeyboardLayout, context: String = "", spelling: Bool = true) throws -> Suggestion? {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let remembered = Detector.isCyrillic(source) ? source.id : ru.id
        return detector.suggestCompleted(typed, source: source, layouts: [abc, ru, uk], preferredTargetID: remembered,
                                         context: context, correctSpelling: spelling)
    }

    func testCommonEnglishWordsTypedInACyrillicLayoutSwitch() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // Each is one letter away from some Russian or Ukrainian word: рфму from раму, ерун from перун.
        let words = ["have", "just", "there", "they", "like", "when", "time", "where", "were", "then", "been", "very",
                     "over", "love", "even", "work", "name", "ever", "above", "html", "make", "take", "come", "want"]
        for source in [ru, uk] {
            for word in words {
                let typed = try XCTUnwrap(abc.convert(word, to: source))
                let result = try completed(typed, on: source)
                XCTAssertEqual(result?.replacement, word, "\(typed) on \(source.id)")
                XCTAssertEqual(result?.target.id, abc.id, "\(typed) on \(source.id)")
            }
        }
    }

    func testALikelySlipIsNotReadAsARareWordOfAnotherLayout() throws {
        let ru = try layout("Russian")
        // ссем is «всем» with the neighbouring key, афкт is «факт» with two letters swapped;
        // the same keys spell the rare "cctv" and "farn".
        // Alone it is left as typed, in a Russian sentence it is corrected.
        for (typed, intended) in [("ссем", "всем"), ("афкт", "факт")] {
            XCTAssertNil(try completed(typed, on: ru), typed)
            let result = try completed(typed, on: ru, context: "я это уже говорил ")
            XCTAssertEqual(result?.replacement, intended, typed)
            XCTAssertEqual(result?.target.id, ru.id, typed)
        }
        // Without spelling correction there is one reading only.
        XCTAssertEqual(try completed("ссем", on: ru, spelling: false)?.replacement, "cctv")
    }

    func testTheSentenceSoFarDecidesACloseCall() throws {
        let ru = try layout("Russian")
        // игпы: «игры» with a slip, or "bugs".
        XCTAssertEqual(try completed("игпы", on: ru)?.replacement, "bugs")
        XCTAssertEqual(try completed("игпы", on: ru, context: "мы купили новые ")?.replacement, "игры")
        // A common word of the other layout still wins inside a sentence.
        XCTAssertEqual(try completed("рфму", on: ru, context: "мы купили новые ")?.replacement, "have")
        XCTAssertEqual(try completed("игпы", on: ru, context: "ask a ")?.replacement, "bugs")
    }

    func testCommonEnglishWordsSwitchWhileTheyAreTyped() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let active = [abc, ru, uk]
        for word in ["have", "just", "like", "love"] {
            let typed = try XCTUnwrap(abc.convert(word, to: ru))
            XCTAssertEqual(detector.suggestWhileTyping(typed, source: ru, layouts: active, preferredTargetID: ru.id,
                                                       spellingAware: true)?.replacement, word, typed)
            XCTAssertTrue(detector.maySuggestWhileTyping(typed, source: ru, layouts: active, spellingAware: true), typed)
        }
        // A close call waits for the end of the word.
        for typed in ["ссем", "игпы"] {
            XCTAssertNil(detector.suggestWhileTyping(typed, source: ru, layouts: active, preferredTargetID: ru.id,
                                                     spellingAware: true), typed)
            XCTAssertFalse(detector.maySuggestWhileTyping(typed, source: ru, layouts: active, spellingAware: true), typed)
        }
    }

    func testASlipInAShortEverydayWordIsNotAnAbbreviation() throws {
        let uk = try layout("Ukrainian"), ru = try layout("Russian")
        // це with a stray neighbouring key has the keys of wtf: by far the likelier slip is corrected.
        let result = try completed("цеа", on: uk)
        XCTAssertEqual(result?.replacement, "це")
        XCTAssertEqual(result?.target.id, uk.id)
        // та, ваш and ти with one neighbouring key: not nft, defi and js. Two letters are not respelled.
        for typed in ["тае", "вуаш", "ои"] {
            XCTAssertNotEqual(try completed(typed, on: uk)?.target.id, try layout("ABC").id, typed)
        }
        XCTAssertNil(try completed("ои", on: uk))
        // After a pause too, when the word gets no Space.
        let abc = try layout("ABC")
        XCTAssertNil(detector.suggestAfterPause("цеа", source: uk, layouts: [abc, ru, uk], preferredTargetID: uk.id, spellingAware: true))
        XCTAssertFalse(detector.maySuggestAfterPause("цеа", source: uk, layouts: [abc, ru, uk], spellingAware: true))
        // Common abbreviations still switch: зва is one key from «два».
        XCTAssertEqual(try completed("зва", on: ru)?.replacement, "pdf")
        XCTAssertEqual(try completed("зва", on: uk)?.replacement, "pdf")
        XCTAssertEqual(try completed("гкд", on: ru)?.replacement, "url")
        XCTAssertEqual(try completed("вты", on: ru)?.replacement, "dns")
        XCTAssertEqual(try completed("щл", on: uk)?.replacement, "ok")
        // In capitals they are no slips at all.
        XCTAssertEqual(try completed("ТАЕ", on: ru)?.replacement, "NFT")
    }

    func testASlipIsNotReadAsAWebAddress() throws {
        let uk = try layout("Ukrainian")
        // The ю key is the period of the Latin layout: олюди has the keys of jk.ls, a name and a domain.
        for (typed, intended) in [("олюди", "люди"), ("сподірваюся", "сподіваюся")] {
            let result = try completed(typed, on: uk)
            XCTAssertEqual(result?.replacement, intended, typed)
            XCTAssertEqual(result?.target.id, uk.id, typed)
        }
        XCTAssertNotEqual(try completed("дюля", on: uk)?.replacement, "l.kz")
        // A real address typed in the wrong layout has no native word next to it.
        XCTAssertEqual(try completed("пщщпдуюсщь", on: uk)?.replacement, "google.com")
    }

    func testARareWordOfAnotherLayoutWaitsForTheEndOfTheWord() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // abitr, the start of a misspelt "arbitrary", has the keys of фишек; "abitur" is one letter away.
        XCTAssertNil(detector.suggestWhileTyping("abitr", source: abc, layouts: [abc, ru, uk], preferredTargetID: ru.id,
                                                 spellingAware: true))
        XCTAssertFalse(detector.maySuggestWhileTyping("abitr", source: abc, layouts: [abc, ru, uk], spellingAware: true))
    }

    func testCyrillicWordsTypedInTheLatinLayoutStillSwitch() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // The keys of these are one letter away from an English or German word (rhen from then).
        for (word, source) in [("крут", ru), ("дуже", uk), ("мама", ru), ("такі", uk)] {
            let typed = try XCTUnwrap(source.convert(word, to: abc))
            let result = detector.suggestCompleted(typed, source: abc, layouts: [abc, ru, uk], preferredTargetID: source.id,
                                                   correctSpelling: true)
            XCTAssertEqual(result?.replacement, word, typed)
        }
    }
}
