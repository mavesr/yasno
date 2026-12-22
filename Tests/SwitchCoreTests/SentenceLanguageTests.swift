import XCTest
@testable import SwitchCore

/// Russian on the Ukrainian layout and the other way round, a phrase at a time: most of its
/// words are spelled alike on both or are something else in the other language.
final class SentenceLanguageTests: XCTestCase {
    let detector = Detector()
    let installed = KeyboardLayout.installed(enabledOnly: false)
    func layout(_ suffix: String) throws -> KeyboardLayout {
        try XCTUnwrap(installed.first { $0.id == "com.apple.keylayout." + suffix })
    }

    /// Types `phrase` with its keys on `start`, applying corrections as the application does.
    func type(_ phrase: String, meantFor: KeyboardLayout, startingOn start: KeyboardLayout,
              before: String = "", ignored: Set<String> = []) throws -> (text: String, layout: KeyboardLayout) {
        let layouts = [try layout("ABC"), try layout("Russian"), try layout("Ukrainian")]
        var current = start, field = before, run = ""
        for word in phrase.split(separator: " ").map(String.init) {
            var typed = "", live = false
            func apply(whileTyping: Bool) {
                let request = CorrectionRequest(text: typed, source: current, layouts: layouts, ignored: ignored, preferredTargetID: start.id,
                                                correctSpelling: true, whileTyping: whileTyping, liveConverted: live, run: run)
                guard detector.mayCorrect(request), let found = detector.correction(request, context: field) else { return }
                XCTAssertEqual(found.original, typed)
                XCTAssertTrue(run.hasSuffix(found.lead) && field.hasSuffix(found.lead), found.lead)
                field = field.dropLast(found.lead.count) + found.leadReplacement
                typed = found.replacement
                if found.target.id != current.id { run = ""; live = whileTyping }
                current = found.target
            }
            for character in word {
                typed += current.id == meantFor.id ? String(character) : meantFor.convert(String(character), to: current) ?? String(character)
                if !live { apply(whileTyping: true) }
            }
            apply(whileTyping: false)
            field += typed + " "; run += typed + " "
        }
        return (String(field.dropFirst(before.count).dropLast()), current)
    }

    let russian = ["привет как дела", "ты где", "мы уже дома", "и что ты думаешь", "ты не знаешь где он", "сегодня вечером буду дома",
                   "он сказал что не может", "вы можете мне помочь", "Привет, как ты?", "давай завтра встретимся"]
    let ukrainian = ["привіт як справи", "ти де зараз", "ми вже вдома", "і що ти думаєш", "сьогодні ввечері буду вдома",
                     "він сказав що не може", "ви можете мені допомогти", "Привіт, як ти?", "давай завтра зустрінемось"]

    func testARussianPhraseOnTheUkrainianLayoutIsRussianToItsFirstWord() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        for phrase in russian {
            let result = try type(phrase, meantFor: ru, startingOn: uk)
            XCTAssertEqual(result.text, phrase)
            XCTAssertEqual(result.layout.id, ru.id, phrase)
        }
    }

    func testAUkrainianPhraseOnTheRussianLayoutIsUkrainianToItsFirstWord() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        for phrase in ukrainian {
            let result = try type(phrase, meantFor: uk, startingOn: ru)
            XCTAssertEqual(result.text, phrase)
            XCTAssertEqual(result.layout.id, uk.id, phrase)
        }
    }

    func testAPhraseOnItsOwnLayoutStays() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        for (phrases, own, other) in [(russian, ru, "Ми вже вдома. "), (ukrainian, uk, "Мы уже дома. ")] {
            // Whatever language the text before it is in.
            for phrase in phrases {
                for before in ["", other] {
                    let result = try type(phrase, meantFor: own, startingOn: own, before: before)
                    XCTAssertEqual(result.text, phrase, before)
                    XCTAssertEqual(result.layout.id, own.id, phrase)
                }
            }
        }
    }

    func testANameInASentenceOfTheTypedLanguageStays() throws {
        let uk = try layout("Ukrainian")
        for phrase in ["ми вчора бачили Кирила", "він каже що Дмитро вже приїхав"] {
            let result = try type(phrase, meantFor: uk, startingOn: uk)
            XCTAssertEqual(result.text, phrase)
            XCTAssertEqual(result.layout.id, uk.id, phrase)
        }
    }

    func testOnlyWordsTypedOnTheSameLayoutAreReadAgain() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian"), layouts = [try layout("ABC"), ru, uk]
        func correct(_ word: String, run: String, context: String, ignored: Set<String> = []) -> Suggestion? {
            detector.correction(CorrectionRequest(text: word, source: uk, layouts: layouts, ignored: ignored, preferredTargetID: uk.id,
                                                  correctSpelling: true, whileTyping: false, run: run), context: context)
        }
        let whole = try XCTUnwrap(correct("знаешь", run: "ти не ", context: "ти не "))
        XCTAssertEqual([whole.lead, whole.leadReplacement, whole.replacement], ["ти не ", "ты не ", "знаешь"])
        // The first words were in the field already, or stand in another sentence.
        XCTAssertEqual(correct("этого", run: "не ", context: "ти не ")?.lead ?? "", "")
        let sentence = try XCTUnwrap(correct("знаешь", run: "Ти кто. ти не ", context: "Ти кто. ти не "))
        XCTAssertEqual([sentence.lead, sentence.leadReplacement, sentence.replacement], ["ти не ", "ты не ", "знаешь"])
        // Applications turn a smile into a picture: nothing is erased across it.
        let smile = try XCTUnwrap(correct("знаешь", run: "ти :) ти не ", context: "ти :) ти не "))
        XCTAssertEqual(smile.lead, "ти не ")
        // An exception stays as typed.
        XCTAssertEqual(correct("знаешь", run: "ти не ", context: "ти не ", ignored: ["ти"])?.lead, "")
    }

    func testTheLayoutAloneFollowsWordsSpelledAlike() throws {
        let ru = try layout("Russian"), uk = try layout("Ukrainian")
        let request = CorrectionRequest(text: "дела", source: uk, layouts: [ru, uk], preferredTargetID: uk.id, correctSpelling: true,
                                        whileTyping: false, run: "как там ")
        let found = try XCTUnwrap(detector.correction(request, context: request.run))
        XCTAssertFalse(found.changesText, found.lead + found.original + " > " + found.leadReplacement + found.replacement)
        XCTAssertEqual(found.target.id, ru.id)
        // A single word of both languages says nothing.
        XCTAssertNil(detector.correction(CorrectionRequest(text: "добре", source: uk, layouts: [ru, uk], preferredTargetID: uk.id,
                                                           correctSpelling: true, whileTyping: false), context: ""))
    }
}
