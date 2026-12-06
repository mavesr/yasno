import XCTest
@testable import SwitchCore

/// A native word with a slip in it must not come out in another alphabet, and the words
/// people do write in Latin inside a Cyrillic sentence must still switch.
final class NativeSlipSafetyTests: XCTestCase {
    let detector = Detector()
    let installed = KeyboardLayout.installed(enabledOnly: false)
    func layout(_ suffix: String) throws -> KeyboardLayout {
        try XCTUnwrap(installed.first { $0.id == "com.apple.keylayout." + suffix })
    }
    func completed(_ typed: String, on source: KeyboardLayout, context: String = "") throws -> Suggestion? {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let remembered = Detector.isCyrillic(source) ? source : ru
        return detector.suggestCompleted(typed, source: source, layouts: [abc, ru, uk], preferredTargetID: remembered.id,
                                         context: context, correctSpelling: true)
    }

    func testTheStartOfANativeWordWithASlipWaitsForItsEnd() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let active = [abc, ru, uk]
        // кувшы… starts кувшинка with a neighbouring key and has the keys of redis;
        // пукт… starts пути with a stray key (gern); щлюб… starts люблю (ok.,).
        for typed in ["кувшы", "пукт", "щлюб"] {
            XCTAssertNil(detector.suggestWhileTyping(typed, source: ru, layouts: active, preferredTargetID: ru.id,
                                                     spellingAware: true), typed)
            XCTAssertFalse(detector.maySuggestWhileTyping(typed, source: ru, layouts: active, spellingAware: true), typed)
        }
        for typed in ["кувшынка", "пукти", "щлюблю"] {
            XCTAssertNotEqual(try completed(typed, on: ru)?.target.id, abc.id, typed)
        }
        XCTAssertEqual(try completed("щлюблю", on: ru)?.replacement, "люблю")
        // Keys that are nowhere near a native word still switch while they are typed.
        for (typed, source) in [("ghbdtn", abc), ("cgfcb,j", abc), ("вумудщзук", ru), ("нщгегиу", ru)] {
            XCTAssertNotNil(detector.suggestWhileTyping(typed, source: source, layouts: active, preferredTargetID: ru.id,
                                                        spellingAware: true), typed)
        }
    }

    func testAnAbbreviationIsNoNativeWordWithASlip() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // ltvj has the keys of the Ukrainian демо and cdzn those of свят; LTV and CDN with
        // one more key are not what anyone was typing.
        for (typed, output) in [("ltvj", "демо"), ("cdzn", "свят")] {
            XCTAssertEqual(detector.suggestWhileTyping(typed, source: abc, layouts: [abc, ru, uk], preferredTargetID: uk.id,
                                                       spellingAware: true)?.replacement, output, typed)
        }
    }

    func testAfterAPauseARareWordOfAnyLengthMaySwitch() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let active = [abc, ru, uk]
        // реьд has the keys of html and is редко with a stray key so far, so it waits while it
        // is typed. A search field gives it no Space: once typing stops, html is far likelier.
        XCTAssertNil(detector.suggestWhileTyping("реьд", source: ru, layouts: active, preferredTargetID: ru.id, spellingAware: true))
        XCTAssertEqual(detector.suggestAfterPause("реьд", source: ru, layouts: active, preferredTargetID: ru.id,
                                                  spellingAware: true)?.replacement, "html")
        XCTAssertTrue(detector.maySuggestAfterPause("реьд", source: ru, layouts: active, spellingAware: true))
        // The start of a native word may still grow; a likely slip is left alone, at its start
        // too: пукт is пути with a stray key rather than gern.
        for typed in ["прив", "ссем", "пукт"] {
            XCTAssertNil(detector.suggestAfterPause(typed, source: ru, layouts: active, preferredTargetID: ru.id, spellingAware: true), typed)
            XCTAssertFalse(detector.maySuggestAfterPause(typed, source: ru, layouts: active, spellingAware: true), typed)
        }
        // An everyday word of the other alphabet switches while it is typed, as before.
        XCTAssertEqual(detector.suggestWhileTyping("рфму", source: ru, layouts: active, preferredTargetID: ru.id,
                                                   spellingAware: true)?.replacement, "have")
    }

    func testMarksTypedWithLetterKeysEndAWordOnlyOneAtATime() throws {
        let abc = try layout("ABC"), ru = try layout("Russian")
        // щлюб has the keys of "ok.,": a period and a comma in a row end no word.
        XCTAssertNotEqual(try completed("щлюб", on: ru)?.target.id, abc.id)
        XCTAssertEqual(try completed("нуыю", on: ru)?.replacement, "yes.")
        XCTAssertEqual(try completed("нуыб", on: ru)?.replacement, "yes,")
        XCTAssertEqual(try completed("нуыююю", on: ru)?.replacement, "yes...")
    }

    func testAFarKeyIsNoSlipInAWordOfAnotherLayout() throws {
        let ru = try layout("Russian")
        // рчеез is через with two slips; its keys are http with an x from across the keyboard.
        XCTAssertNil(try completed("рчеез", on: ru))
    }

    func testAWordOnlyTheSpellingServiceKnowsDoesNotOutweighANearSlip() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // celps is cells with a neighbouring key; a spelling dictionary knows судзи.
        let result = try completed("celps", on: abc)
        XCTAssertNotEqual(result?.target.id, ru.id)
        XCTAssertNotEqual(result?.target.id, uk.id)
    }

    func testAListedTermSwitchesInsideACyrillicSentence() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // зва is one key from два and за, and it is what people type for pdf.
        for (typed, term, source, context) in [("зва", "pdf", ru, "скинь мне "), ("зва", "pdf", uk, "надішли мені "),
                                              ("ЗВА", "PDF", ru, "скинь мне "), ("гкд", "url", ru, "открой этот "),
                                              ("цшаш", "wifi", ru, "у меня не работает "), ("фзш", "api", uk, "це наш новий ")] {
            let result = try completed(typed, on: source, context: context)
            XCTAssertEqual(result?.replacement, term, "\(typed) on \(source.id)")
            XCTAssertEqual(result?.target.id, abc.id, "\(typed) on \(source.id)")
        }
        // A slip in an everyday word is still a slip there: цеа is це, not wtf.
        XCTAssertEqual(try completed("цеа", on: uk, context: "я думаю що ")?.replacement, "це")
        XCTAssertNotEqual(try completed("тае", on: uk, context: "я думаю що ")?.target.id, abc.id)
    }
}
