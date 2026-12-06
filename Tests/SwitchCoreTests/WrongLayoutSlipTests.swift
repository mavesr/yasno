import XCTest
@testable import SwitchCore

/// A slip in a word typed in the wrong layout takes two mistakes at once. How likely that is
/// depends on where the word stands: a sentence often starts in the wrong layout and almost
/// never goes on in it.
final class WrongLayoutSlipTests: XCTestCase {
    let detector = Detector()
    let installed = KeyboardLayout.installed(enabledOnly: false)
    func layout(_ suffix: String) throws -> KeyboardLayout {
        try XCTUnwrap(installed.first { $0.id == "com.apple.keylayout." + suffix })
    }
    func completed(_ typed: String, on source: KeyboardLayout, context: String = "", remembered: KeyboardLayout? = nil) throws -> Suggestion? {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let preferred = remembered ?? (Detector.isCyrillic(source) ? source : ru)
        return detector.suggestCompleted(typed, source: source, layouts: [abc, ru, uk], preferredTargetID: preferred.id,
                                         context: context, correctSpelling: true)
    }

    func testASlipAtTheStartOfASentenceIsReadInTheOtherLayout() throws {
        let abc = try layout("ABC"), ru = try layout("Russian")
        // куда, лучше, туда and ещё with one slip, typed in the Latin layout.
        for (typed, intended) in [("relc", "куда"), ("ekxit", "лучше"), ("nefl", "туда"), ("ftot", "еще")] {
            for context in ["", "Это было вчера. "] {
                let result = try completed(typed, on: abc, context: context)
                XCTAssertEqual(result?.replacement, intended, typed)
                XCTAssertEqual(result?.target.id, ru.id, typed)
            }
        }
        // next and both in the Russian layout.
        for (typed, intended) in [("тучк", "next"), ("илер", "both")] {
            let result = try completed(typed, on: ru)
            XCTAssertEqual(result?.replacement, intended, typed)
            XCTAssertEqual(result?.target.id, abc.id, typed)
        }
    }

    func testThreeLettersAreAsOftenAnAbbreviation() throws {
        let abc = try layout("ABC")
        // ее, как, вас and раз with one slip have the keys of ttf, rft, ddc and hrp.
        for typed in ["ttf", "rft", "ddc", "hrp"] {
            XCTAssertNil(try completed(typed, on: abc), typed)
        }
    }

    func testThreeLettersWithTheKeysOfAWordOfAnotherLayoutAndASlipStay() throws {
        let abc = try layout("ABC"), ru = try layout("Russian")
        // выф has the keys of dsa (das) and вкк those of drr (der); vvs has the keys of ммы,
        // ynt of нте and nvr of тмк. Each is also one slip from a word of the layout it was
        // typed in (вы, век, vs, yet, nur): too close to call either way.
        for typed in ["выф", "вкк"] { XCTAssertNil(try completed(typed, on: ru), typed) }
        for typed in ["vvs", "ynt", "nvr"] { XCTAssertNil(try completed(typed, on: abc), typed) }
        // A sentence in the language of the other layout settles it.
        let result = try completed("ynt", on: abc, context: "я думаю что ")
        XCTAssertEqual(result?.replacement, "нет")
        XCTAssertEqual(result?.target.id, ru.id)
        // With no word of another layout near, a slip in an everyday word is still corrected.
        XCTAssertEqual(try completed("выв", on: ru)?.replacement, "вы")
    }

    func testThreeLettersAreNotASlipInARareTwoLetterToken() throws {
        let ru = try layout("Russian")
        // The list has пр, шт and ср as abbreviations: щпр, гшт and йср are not slips in them.
        for typed in ["щпр", "гшт", "йср"] {
            XCTAssertNil(detector.suggestCompleted(typed, source: ru, layouts: [ru], preferredTargetID: ru.id,
                                                   correctSpelling: true), typed)
        }
    }

    func testInsideASentenceASlipIsANativeOne() throws {
        let abc = try layout("ABC"), uk = try layout("Ukrainian")
        // zdit is Zeit with a neighbouring key; чргу is чергу without a letter. Both are
        // also one slip away from a word of the other alphabet.
        let german = try completed("zdit", on: abc, context: "ich habe keine ")
        XCTAssertEqual(german?.replacement, "zeit")
        XCTAssertEqual(german?.target.id, abc.id)
        let ukrainian = try completed("чргу", on: uk, context: "я займу свою ")
        XCTAssertEqual(ukrainian?.replacement, "чергу")
        XCTAssertEqual(ukrainian?.target.id, uk.id)
    }

    func testASlipThatSpellsACyrillicWordInsideALatinSentenceIsCorrected() throws {
        let abc = try layout("ABC")
        // recht with two letters swapped has the keys of курсе. Russian words are rarely
        // written inside a German sentence.
        let result = try completed("rehct", on: abc, context: "ich bin ")
        XCTAssertEqual(result?.replacement, "recht")
        XCTAssertEqual(result?.target.id, abc.id)
    }

    func testInsideASentenceOfTheTypedLanguageNoSlipIsReadInTheOtherLayout() throws {
        let abc = try layout("ABC"), ru = try layout("Russian")
        // рупр is рупор without a letter. Its keys are "hegh", next to heh; at the start of a
        // sentence that would be a guess, inside a Russian one it is not even that.
        XCTAssertNotEqual(try completed("рупр", on: ru, context: "он взял в руки ")?.target.id, abc.id)
        XCTAssertNotEqual(try completed("рупр", on: ru, context: "я купил новый ")?.target.id, abc.id)
    }

    func testARareLongWordWithASlipIsReadInTheOtherLayout() throws {
        let abc = try layout("ABC"), ru = try layout("Russian")
        // aboriginal and водоросли lie beyond the 20,000 most common words. The spelling
        // service confirms each as the only word next to what the other layout makes of the keys.
        try XCTSkipUnless(SystemLexicon.shared.knows("aboriginal", language: .english) == true
                          && SystemLexicon.shared.knows("водоросли", language: .russian) == true)
        let english = try completed("фищкшпфтфд", on: ru)
        XCTAssertEqual(english?.replacement, "aboriginal")
        XCTAssertEqual(english?.target.id, abc.id)
        let russian = try completed("djljhfckb", on: abc)
        XCTAssertEqual(russian?.replacement, "водоросли")
        XCTAssertEqual(russian?.target.id, ru.id)
    }

    func testTheCyrillicLayoutsAreNotWeighedAgainstEachOther() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        // The э key of the Ukrainian layout types є: three letters next to то and хто.
        let result = try completed("єто", on: uk)
        XCTAssertEqual(result?.replacement, "это")
        XCTAssertEqual(result?.target.id, ru.id)
    }

    func testTheOtherCyrillicLayoutWaitsForTheEndOfTheWord() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // Genb is Пути in the Russian layout and the start of Путін in the remembered Ukrainian one.
        XCTAssertNil(detector.suggestWhileTyping("Genb", source: abc, layouts: [abc, ru, uk], preferredTargetID: uk.id,
                                                 spellingAware: true))
        let whole = try completed("Genby", on: abc, remembered: uk)
        XCTAssertEqual(whole?.replacement, "Путін")
        XCTAssertEqual(whole?.target.id, uk.id)
        // vsckb is мысли in the Russian layout and мислі, the start of мислити, in the Ukrainian one.
        XCTAssertNil(detector.suggestWhileTyping("vsckb", source: abc, layouts: [abc, ru, uk], preferredTargetID: uk.id,
                                                 spellingAware: true))
        XCTAssertEqual(detector.suggestWhileTyping("vsckb", source: abc, layouts: [abc, ru, uk], preferredTargetID: ru.id,
                                                   spellingAware: true)?.replacement, "мысли")
        // грош is a Russian word and the start of the Ukrainian гроші.
        XCTAssertNil(detector.suggestWhileTyping("uhji", source: abc, layouts: [abc, ru, uk], preferredTargetID: uk.id,
                                                 spellingAware: true))
        XCTAssertEqual(try completed("uhjib", on: abc, remembered: uk)?.replacement, "гроші")
        // The same keys in both layouts (спас) still switch early, to the remembered one.
        for remembered in [ru, uk] {
            XCTAssertEqual(detector.suggestWhileTyping("cgfc", source: abc, layouts: [abc, ru, uk], preferredTargetID: remembered.id,
                                                       spellingAware: true)?.target.id, remembered.id)
        }
    }
}
