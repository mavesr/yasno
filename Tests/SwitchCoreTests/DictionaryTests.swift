import XCTest
@testable import SwitchCore

/// What the frequency lists hold: scripts/build-dictionaries.py builds them from two corpora
/// and the Hunspell dictionaries, and the supplemental lists correct them by hand.
final class DictionaryTests: XCTestCase {
    let detector = Detector()
    let installed = KeyboardLayout.installed(enabledOnly: false)
    func layout(_ suffix: String) throws -> KeyboardLayout {
        try XCTUnwrap(installed.first { $0.id == "com.apple.keylayout." + suffix })
    }

    func testEveryListIsWholeAndRankedWithinFiftyThousand() {
        for language in Language.allCases {
            let ranks = detector.vocabulary(language)
            XCTAssertGreaterThan(ranks.count, 49_000, language.rawValue)
            XCTAssertEqual(ranks.values.min(), 1, language.rawValue)
            XCTAssertLessThanOrEqual(ranks.values.max() ?? .max, 50_000, language.rawValue)
        }
    }

    /// The detector orders the words by their bytes, which is the order of the words only then.
    func testTheListsAreWrittenInComposedCharacters() {
        for language in Language.allCases {
            let decomposed = detector.vocabulary(language).keys.filter { !$0.utf8.elementsEqual($0.precomposedStringWithCanonicalMapping.utf8) }
            XCTAssertEqual(decomposed, [], language.rawValue)
        }
    }

    func testTheWordsOfTheWebAreListed() {
        let english = ["internet", "online", "website", "email", "google", "facebook", "youtube", "twitter", "instagram",
                       "iphone", "android", "app", "blog", "podcast", "selfie", "emoji", "hashtag", "bitcoin", "wifi",
                       "smartphone", "laptop", "netflix", "download", "login", "password", "username", "server"]
        for word in english { XCTAssertNotNil(detector.rank(word, languages: [.english]), word) }
        let russian = ["интернет", "сайт", "онлайн", "блог", "смартфон", "ноутбук", "пароль", "ссылка", "почта",
                       "приложение", "браузер", "файл", "видео", "украина", "россия", "москва", "киев"]
        for word in russian { XCTAssertNotNil(detector.rank(word, languages: [.russian]), word) }
        let ukrainian = ["інтернет", "сайт", "онлайн", "блог", "смартфон", "ноутбук", "пароль", "посилання", "пошта",
                         "застосунок", "браузер", "файл", "відео", "україна", "київ", "поліцейський", "прийом", "доставка"]
        for word in ukrainian { XCTAssertNotNil(detector.rank(word, languages: [.ukrainian]), word) }
        let german = ["internet", "online", "handy", "google", "facebook", "youtube", "computer", "software", "webseite"]
        for word in german { XCTAssertNotNil(detector.rank(word, languages: [.german]), word) }
    }

    /// The spelling service passes any string in capitals and the pieces around an English
    /// apostrophe: РЕЬД (HTML) and it'e (it's) are no words.
    func testTheSpellingServiceIsAskedForWordsAsWritten() {
        XCTAssertEqual(SystemLexicon.asWritten("РЕЬД"), "Реьд")
        XCTAssertEqual(SystemLexicon.asWritten("ПРИВЕТ,"), "Привет,")
        XCTAssertEqual(SystemLexicon.asWritten("iPhone"), "iPhone")
        XCTAssertEqual(SystemLexicon.asWritten("Ж"), "Ж")
        XCTAssertNil(SystemLexicon.shared.knows("it'e", language: .english))
        XCTAssertNotEqual(SystemLexicon.shared.knows("РЕЬД", language: .russian), true)
    }

    func testInternetTermsAndTheirFormsAreListed() {
        let russian = ["логин", "лайки", "репостнуть", "стримеров", "хештегами", "датасетом", "нейросетью", "промпт",
                       "дедлайна", "скриншотов", "фрилансер", "подписчиков", "капчу", "гуглил", "фронтенда", "деплоить"]
        for word in russian { XCTAssertNotNil(detector.rank(word, languages: [.russian]), word) }
        let ukrainian = ["логін", "лайкнути", "стримера", "хештегів", "нейромережею", "акаунтів", "скріншоти",
                         "підписників", "застосунок", "вебінарі", "датасет", "капчу"]
        for word in ukrainian { XCTAssertNotNil(detector.rank(word, languages: [.ukrainian]), word) }
        let english = ["chatbot", "chatbots", "deepfake", "livestreaming", "upvote", "unfollow", "captcha", "tooltip",
                       "dropdown", "refactoring", "autocomplete"]
        for word in english { XCTAssertNotNil(detector.rank(word, languages: [.english]), word) }
    }

    func testInternetTermsTypedInAnotherLayoutSwitch() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        for (word, target, source) in [("лайки", ru, abc), ("датасетом", ru, abc), ("нейросетью", ru, abc),
                                       ("нейромережею", uk, abc), ("скріншоти", uk, abc),
                                       ("chatbots", abc, ru), ("deepfake", abc, uk), ("dropdown", abc, ru)] {
            let typed = try XCTUnwrap(target.convert(word, to: source), word)
            let result = detector.suggestCompleted(typed, source: source, layouts: [abc, ru, uk], preferredTargetID: target.id,
                                                   correctSpelling: true)
            XCTAssertEqual(result?.replacement, word, typed)
            XCTAssertEqual(result?.target.id, target.id, typed)
        }
    }

    /// Two fifths of the Ukrainian subtitle corpus are Russian lines.
    func testTheUkrainianListHasNoRussianWords() {
        for word in ["его", "только", "очень", "что", "если", "когда", "сейчас", "конечно", "парень", "мне", "он",
                     "потому", "надо", "после", "меня", "было", "есть", "нет", "тебя", "хорошо", "спасибо"] {
            XCTAssertNil(detector.rank(word, languages: [.ukrainian]), word)
        }
        for word in ["його", "тільки", "дуже", "що", "якщо", "коли", "зараз", "звичайно", "хлопець", "мені", "він",
                     "тому", "треба", "після", "мене", "було", "є", "ні", "тебе", "добре", "дякую"] {
            XCTAssertLessThan(detector.rank(word, languages: [.ukrainian]) ?? .max, 2_000, word)
        }
    }

    /// The subtitle corpus splits words at the apostrophe: don + 't, пам + ять.
    func testPiecesOfSplitWordsAreNotWords() {
        for word in ["didn", "doesn", "wasn", "couldn", "wouldn", "shouldn", "isn", "aren", "hasn", "ll", "ve"] {
            XCTAssertNil(detector.rank(word, languages: [.english]), word)
        }
        for word in ["don't", "i'm", "it's", "can't", "that's", "you're", "didn't"] {
            XCTAssertLessThan(detector.rank(word, languages: [.english]) ?? .max, 500, word)
        }
        for word in ["пам", "обов", "язок", "комп", "ютер"] {
            XCTAssertNil(detector.rank(word, languages: [.ukrainian]), word)
        }
        for word in ["пам'ять", "обов'язок", "здоров'я", "комп'ютер", "ім'я", "п'ять", "зв'язок", "м'ясо", "сім'я"] {
            XCTAssertLessThan(detector.rank(word, languages: [.ukrainian]) ?? .max, 20_000, word)
        }
    }

    func testAbbreviationsOfTheListsAreWrittenInCapitals() {
        for word in ["USA", "TV", "DVD", "FBI", "CIA", "UK", "EU", "NATO", "BBC", "CEO", "DNA", "OK"] {
            XCTAssertTrue(detector.isListedSpelling(word, languages: [.english]), word)
            XCTAssertTrue(detector.isAcronym(word.lowercased(), languages: [.english]), word)
        }
        for word in ["США", "СССР", "РФ", "СМИ", "ФСБ", "ООН", "НАТО", "ТВ", "ЕС"] {
            XCTAssertTrue(detector.isListedSpelling(word, languages: [.russian]), word)
            XCTAssertTrue(detector.isAcronym(word.lowercased(), languages: [.russian]), word)
        }
        for word in ["США", "ЗСУ", "СБУ", "ООН", "НАТО", "ЄС", "СРСР", "ЗМІ"] {
            XCTAssertTrue(detector.isListedSpelling(word, languages: [.ukrainian]), word)
            XCTAssertTrue(detector.isAcronym(word.lowercased(), languages: [.ukrainian]), word)
        }
        for word in ["iPhone", "YouTube", "McDonald"] {
            XCTAssertTrue(detector.isListedSpelling(word, languages: [.english]), word)
            XCTAssertFalse(detector.isAcronym(word.lowercased(), languages: [.english]), word)
        }
        // A word that is also written small is no abbreviation.
        for word in ["it", "us", "am", "who", "add", "aids"] {
            XCTAssertFalse(detector.isAcronym(word, languages: [.english]), word)
        }
    }

    func testAnAbbreviationOfTheListTypedInAnotherLayoutIsSwitched() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        let layouts = [abc, ru, uk]
        for (word, target) in [("США", ru), ("СССР", ru), ("СМИ", ru), ("ЗСУ", uk), ("СБУ", uk)] {
            let typed = try XCTUnwrap(target.convert(word, to: abc), word)
            let result = detector.suggestCompleted(typed, source: abc, layouts: layouts, preferredTargetID: target.id,
                                                   correctSpelling: true)
            XCTAssertEqual(result?.replacement, word, typed)
        }
        // ВМВ, the keys of DVD, is an abbreviation itself and stays.
        for word in ["USA", "FBI", "NATO", "CEO", "BBC"] {
            let typed = try XCTUnwrap(abc.convert(word, to: ru), word)
            let result = detector.suggestCompleted(typed, source: ru, layouts: layouts, preferredTargetID: ru.id,
                                                   correctSpelling: true)
            XCTAssertEqual(result?.replacement, word, typed)
        }
    }
}
