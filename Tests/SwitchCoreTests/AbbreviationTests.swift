import XCTest
@testable import SwitchCore

/// Computer abbreviations (pdf, URL, mp3, file.pdf) typed in a Cyrillic layout switch to
/// Latin, and the abbreviations people write in Russian and Ukrainian (шт, руб., РФ) stay.
final class AbbreviationTests: XCTestCase {
    let detector = Detector()
    let installed = KeyboardLayout.installed(enabledOnly: false)
    func layout(_ suffix: String) throws -> KeyboardLayout {
        try XCTUnwrap(installed.first { $0.id == "com.apple.keylayout." + suffix })
    }
    /// What the keys of `text`, a word of `layout`, give when `other` is active.
    func keys(_ text: String, of layout: KeyboardLayout, on other: KeyboardLayout) throws -> String {
        try XCTUnwrap(layout.convert(text, to: other), text)
    }
    /// Each Cyrillic layout with the set of layouts a user of it has.
    func cyrillicSetups() throws -> [(source: KeyboardLayout, layouts: [KeyboardLayout])] {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian"), pc = try layout("Ukrainian-PC")
        return [(ru, [abc, ru, uk]), (uk, [abc, ru, uk]), (pc, [abc, ru, pc]), (ru, [abc, ru, pc])]
    }

    func testLowercaseAbbreviationsTypedInACyrillicLayout() throws {
        let abc = try layout("ABC")
        let words = ["pdf", "url", "sql", "css", "xml", "php", "api", "usb", "cpu", "gpu", "ssd", "hdd", "dns", "vpn",
                     "ssh", "ssl", "ftp", "sdk", "seo", "smm", "crm", "kpi", "roi", "cpa", "cpm", "png", "jpg", "gif",
                     "svg", "zip", "rar", "txt", "llm", "gpt", "btc", "usd", "eur", "uah", "faq",
                     "ai", "ip", "ui", "ux", "os",
                     "html", "json", "http", "https", "wifi", "jpeg", "yaml", "docx", "xlsx"]
        for (source, layouts) in try cyrillicSetups() {
            for word in words {
                let typed = try keys(word, of: abc, on: source)
                let result = detector.suggest(typed, source: source, layouts: layouts)
                XCTAssertEqual(result?.replacement, word, "\(typed) on \(source.id)")
                XCTAssertEqual(result?.target.id, abc.id, "\(typed) on \(source.id)")
                let completed = detector.suggestCompleted(typed, source: source, layouts: layouts, preferredTargetID: source.id,
                                                          correctSpelling: true)?.replacement
                // іід, the keys of ssl on the Ukrainian PC layout, is one neighbouring key from від,
                // one of the most common words: a close call, left as typed.
                if typed == "іід" { XCTAssertNil(completed, typed) } else { XCTAssertEqual(completed, word, "\(typed) on \(source.id)") }
            }
        }
    }

    func testAbbreviationsInCapitals() throws {
        let abc = try layout("ABC")
        let words = ["PDF", "URL", "SQL", "CSS", "XML", "PHP", "API", "USB", "CPU", "GPU", "SSD", "HDD", "DNS", "VPN",
                     "SSH", "FTP", "SDK", "SEO", "SMM", "CRM", "KPI", "ROI", "PNG", "JPG", "GIF", "SVG", "ZIP",
                     "LLM", "GPT", "NFT", "USD", "EUR", "FAQ", "AI", "IP", "UX", "OS", "HTML", "JSON", "HTTP"]
        for (source, layouts) in try cyrillicSetups() {
            for word in words {
                let typed = try keys(word, of: abc, on: source)
                let result = detector.suggestCompleted(typed, source: source, layouts: layouts, preferredTargetID: source.id,
                                                       correctSpelling: true)
                XCTAssertEqual(result?.replacement, word, "\(typed) on \(source.id)")
                XCTAssertEqual(result?.target.id, abc.id, "\(typed) on \(source.id)")
            }
        }
    }

    func testCapitalsStayWhileTheWordIsStillTyped() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // ЗВА may be the start of a longer word in capitals; РЕЬД is HTML only once it is complete.
        XCTAssertNil(detector.suggestAfterPause("ЗВА", source: ru, layouts: [abc, ru, uk]))
        XCTAssertNil(detector.suggestWhileTyping("РЕЬД", source: ru, layouts: [abc, ru, uk]))
    }

    func testAbbreviationsTypedInTheirOwnLayoutStay() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian"), pc = try layout("Ukrainian-PC")
        let words = ["pdf", "PDF", "url", "URL", "sql", "css", "csv", "CSV", "api", "usb", "ai", "AI", "ip", "ui", "UI", "ux",
                     "js", "os", "OS", "pc", "PC", "html", "HTML", "json", "wifi", "mp3", "MP3", "tls", "exe", "jwt",
                     "ctr", "CTR", "b2b", "file.pdf", "index.html"]
        for layouts in [[abc, ru, uk], [abc, ru, pc]] {
            for word in words {
                XCTAssertNil(detector.suggestCompleted(word, source: abc, layouts: layouts, preferredTargetID: ru.id,
                                                       correctSpelling: true), word)
            }
        }
    }

    func testRussianAbbreviationsStay() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian"), pc = try layout("Ukrainian-PC")
        let words = ["руб", "гр", "кг", "см", "мм", "км", "мл", "тыс", "млн", "млрд", "мин", "сек", "ул", "стр",
                     "вк", "тг", "лс", "пн", "вт", "ср", "чт", "пт", "сб", "вс", "тд", "тп", "др", "рф", "ща", "ку",
                     "шт.", "руб.", "гр.", "ул.", "стр.", "кв.", "им.", "оф.", "т.д.", "т.е.", "Руб", "Гр."]
        for layouts in [[abc, ru, uk], [abc, ru, pc]] {
            for word in words {
                XCTAssertNil(detector.suggestCompleted(word, source: ru, layouts: layouts, preferredTargetID: ru.id,
                                                       correctSpelling: true), word)
                XCTAssertFalse(detector.maySuggestCompleted(word, source: ru, layouts: layouts, correctSpelling: true), word)
            }
        }
        XCTAssertNil(detector.suggestCompleted("руб", source: ru, layouts: [abc, ru, uk], context: "100 ", correctSpelling: true))
    }

    func testAnAbbreviationWithTheKeysOfAnEverydayWordFollowsTheSentence() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        func completed(_ word: String, on source: KeyboardLayout, context: String = "") -> String? {
            detector.suggestCompleted(word, source: source, layouts: [abc, ru, uk], preferredTargetID: source.id,
                                      context: context, correctSpelling: true)?.replacement
        }
        // шт has the keys of "in", which starts one English sentence in thirty; оф those of
        // the German "ja", гы of "us", ук of "er".
        for source in [ru, uk] {
            XCTAssertEqual(completed("шт", on: source), "in", source.id)
            XCTAssertEqual(completed("Шт", on: source), "In", source.id)
            // After a number it is the unit, and a mark typed with the Cyrillic layout's own key says so too.
            for context in ["5 ", "нужно 12 ", "1,5 ", "10-15 "] {
                XCTAssertNil(completed("шт", on: source, context: context), context)
            }
            XCTAssertNil(completed("шт.", on: source), source.id)
        }
        XCTAssertNil(completed("шт", on: ru, context: "мне нужно пять "))
        XCTAssertNil(completed("шт", on: uk, context: "мені треба п'ять "))
        XCTAssertEqual(completed("оф", on: ru), "ja")
        XCTAssertNil(completed("оф", on: ru, context: "это их новый "))
        XCTAssertEqual(completed("гы", on: ru), "us")
        XCTAssertNil(completed("гы", on: ru, context: "ну ты даёшь, "))
        XCTAssertEqual(completed("ук", on: ru), "er")
        XCTAssertEqual(completed("Ук", on: ru), "Er")
        XCTAssertNil(completed("УК", on: ru))
        // Units that spell no everyday Latin word stay anywhere.
        for word in ["кг", "см", "гр", "руб"] { XCTAssertNil(completed(word, on: ru), word) }
        // The Ukrainian ше, ін and ги have the keys of "it", "by" and "us".
        XCTAssertEqual(completed("ше", on: uk), "it")
        XCTAssertNil(completed("ше", on: uk, context: "він "))
        XCTAssertEqual(completed("ін", on: uk), "by")
        XCTAssertNil(completed("ін", on: uk, context: "та "))
        XCTAssertNil(completed("ін.", on: uk))
        XCTAssertEqual(completed("ги", on: uk), "us")
    }

    func testAShortLatinWordWithTheKeysOfAnEverydayCyrillicWordFollowsTheSentence() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        func completed(_ word: String, context: String = "", remembered: KeyboardLayout) -> String? {
            detector.suggestCompleted(word, source: abc, layouts: [abc, ru, uk], preferredTargetID: remembered.id,
                                      context: context, correctSpelling: true)?.replacement
        }
        // vs has the keys of мы and ми, ye those of ну.
        XCTAssertEqual(completed("vs", remembered: ru), "мы")
        XCTAssertEqual(completed("Vs", remembered: ru), "Мы")
        XCTAssertEqual(completed("vs", remembered: uk), "ми")
        XCTAssertEqual(completed("ye", remembered: ru), "ну")
        XCTAssertEqual(completed("vs", context: "Вчера ", remembered: ru), "мы")
        // Inside an English sentence they are what they say.
        for context in ["Real Madrid ", "compare React ", "it was Alien "] {
            XCTAssertNil(completed("vs", context: context, remembered: ru), context)
        }
        XCTAssertNil(completed("ye", context: "hear ", remembered: ru))
    }

    func testAnInitialInsideASentenceInItsAlphabetStays() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        func completed(_ typed: String, context: String = "", remembered: KeyboardLayout) -> Suggestion? {
            detector.suggestCompleted(typed, source: abc, layouts: [abc, ru, uk], preferredTargetID: remembered.id,
                                      context: context, correctSpelling: true)
        }
        // W. has the keys of Цю, one of the most common Ukrainian words.
        for remembered in [ru, uk] {
            XCTAssertNil(completed("W.", context: "I saw George ", remembered: remembered))
            XCTAssertNil(completed("W.", context: "George ", remembered: remembered))
        }
        // At the start of a sentence, or in lowercase, it is that word.
        XCTAssertEqual(completed("W.", remembered: uk)?.replacement, "Цю")
        XCTAssertEqual(completed("w.", context: "я бачив ", remembered: uk)?.replacement, "цю")
    }

    func testUkrainianAbbreviationsStay() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian"), pc = try layout("Ukrainian-PC")
        let words = ["грн", "кг", "см", "мм", "км", "мл", "тис", "млн", "млрд", "хв", "сек", "год", "вул", "обл",
                     "пн", "вт", "ср", "чт", "пт", "сб", "нд", "тд", "тп", "шт.", "грн.", "тис.", "вул.", "обл.", "хв."]
        for (source, layouts) in [(uk, [abc, ru, uk]), (pc, [abc, ru, pc])] {
            for word in words {
                XCTAssertNil(detector.suggestCompleted(word, source: source, layouts: layouts, preferredTargetID: source.id,
                                                       correctSpelling: true), "\(word) on \(source.id)")
            }
        }
    }

    func testNativeAcronymsInCapitalsStay() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian"), pc = try layout("Ukrainian-PC")
        let russian = ["РФ", "США", "РК", "ЦА", "ТЗ", "ДЗ", "ИП", "ЧП", "ООО", "ИИ", "ПО", "ОС", "БД", "ЗП", "ТЦ", "ЖК",
                       "НДС", "ЕС", "ДТП", "СМИ", "ИТ", "ГШ", "МК", "СВ", "ЗС", "ЗК", "ПК", "ТВ", "ВВП", "МВД", "ФСБ", "СНГ", "УК"]
        for layouts in [[abc, ru, uk], [abc, ru, pc]] {
            for word in russian {
                XCTAssertNil(detector.suggestCompleted(word, source: ru, layouts: layouts, preferredTargetID: ru.id,
                                                       correctSpelling: true), word)
            }
        }
        let ukrainian = ["ЗСУ", "СБУ", "ЄС", "ПДВ", "ЗМІ", "ФОП", "ТОВ", "ШІ", "ЗНО", "НМТ", "ТЦК", "ОВА", "ВР", "ЗС", "ГШ",
                         "США", "ДТП", "КПІ", "РФ"]
        for (source, layouts) in [(uk, [abc, ru, uk]), (pc, [abc, ru, pc])] {
            for word in ukrainian {
                XCTAssertNil(detector.suggestCompleted(word, source: source, layouts: layouts, preferredTargetID: source.id,
                                                       correctSpelling: true), "\(word) on \(source.id)")
            }
        }
    }

    func testAShortWordBeforeAPeriodOfItsOwnLayoutIsAnAbbreviation() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // нуы has the keys of "yes"; the period key of the Latin layout gives ю here.
        XCTAssertEqual(detector.suggest("нуы", source: ru, layouts: [abc, ru, uk])?.replacement, "yes")
        XCTAssertEqual(detector.suggest("нуыю", source: ru, layouts: [abc, ru, uk])?.replacement, "yes.")
        XCTAssertNil(detector.suggest("нуы.", source: ru, layouts: [abc, ru, uk]))
        XCTAssertNil(detector.suggest("нуы,", source: ru, layouts: [abc, ru, uk]))
        // The exclamation mark has one key in both layouts and says nothing.
        XCTAssertEqual(detector.suggest("нуы!", source: ru, layouts: [abc, ru, uk])?.replacement, "yes!")
        // A longer word is certain enough.
        XCTAssertEqual(detector.suggest("руддщ.", source: ru, layouts: [abc, ru, uk])?.replacement, "hello.")
        XCTAssertEqual(detector.suggest("ерфтлы.", source: ru, layouts: [abc, ru, uk])?.replacement, "thanks.")
    }

    func testAWordOfTheTypedLayoutIsNotReadAsAForeignWordAndPunctuation() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // дуб has the keys of "le,", куб of "re,", шею of "it.", еж of "t;".
        for word in ["дуб", "куб", "шею", "фею", "лью", "шью", "еж", "Дуб", "Куб"] {
            XCTAssertNil(detector.suggest(word, source: ru, layouts: [abc, ru, uk]), word)
        }
        for word in ["дуб", "куб", "дує", "кує", "шиє", "шиї"] {
            XCTAssertNil(detector.suggest(word, source: uk, layouts: [abc, ru, uk]), word)
        }
        // Text that is no word of its layout still converts with its punctuation.
        XCTAssertEqual(detector.suggest("ьуб", source: ru, layouts: [abc, ru, uk])?.replacement, "me,")
        XCTAssertEqual(detector.suggest("нщгб", source: ru, layouts: [abc, ru, uk])?.replacement, "you,")
        XCTAssertEqual(detector.suggest("руддщю", source: ru, layouts: [abc, ru, uk])?.replacement, "hello.")
    }

    func testTermsWithDigits() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        for term in ["mp3", "mp4", "MP3", "b2b", "b2c", "p2p", "web3", "ipv4", "ipv6", "utf8", "md5", "sha256", "base64",
                     "x64", "x86", "h264", "e2e"] {
            for source in [ru, uk] {
                let typed = try keys(term, of: abc, on: source)
                let result = detector.suggestCompleted(typed, source: source, layouts: [abc, ru, uk], preferredTargetID: source.id,
                                                       correctSpelling: true)
                XCTAssertEqual(result?.replacement, term, "\(typed) on \(source.id)")
                XCTAssertEqual(result?.target.id, abc.id, "\(typed) on \(source.id)")
            }
        }
        // Punctuation after the term, typed either way.
        XCTAssertEqual(detector.suggest("ьз3,", source: ru, layouts: [abc, ru, uk])?.replacement, "mp3,")
        XCTAssertEqual(detector.suggest("ьз3б", source: ru, layouts: [abc, ru, uk])?.replacement, "mp3,")
        // Numbers with units and other text with digits stay.
        for word in ["4л", "3в", "5г", "2к", "в3", "1с", "1С", "б2", "т34", "м5", "ру2", "тест1", "дом5", "100р", "2024г", "ьз", "з2"] {
            XCTAssertNil(detector.suggestCompleted(word, source: ru, layouts: [abc, ru, uk], correctSpelling: true), word)
        }
        // Only the listed terms: the subtitle corpus has 3rd, 1st, 0k and a1, the keys of 3кв, 1ые, 0л and ф1.
        for word in ["3кв", "1ые", "2тв", "0л", "ф1", "с4", "м8"] {
            XCTAssertNil(detector.suggestCompleted(word, source: ru, layouts: [abc, ru, uk], correctSpelling: true), word)
        }
    }

    func testFileNames() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian"), pc = try layout("Ukrainian-PC")
        let names = ["file.pdf", "document.docx", "photo.jpg", "index.html", "main.py", "style.css", "package.json",
                     "report2.xlsx", "otchet.pdf", "README.md", "img_1234.jpg", "video.mp4", "archive.tar.gz", "setup.exe",
                     "notes.txt", "app.js", "data.csv"]
        for (source, layouts) in [(ru, [abc, ru, uk]), (uk, [abc, ru, uk]), (pc, [abc, ru, pc])] {
            for name in names {
                let typed = try keys(name, of: abc, on: source)
                let result = detector.suggestCompleted(typed, source: source, layouts: layouts, preferredTargetID: source.id,
                                                       correctSpelling: true)
                XCTAssertEqual(result?.replacement, name, "\(typed) on \(source.id)")
                XCTAssertEqual(result?.target.id, abc.id, "\(typed) on \(source.id)")
            }
        }
        // A literal period typed in the Cyrillic layout, and punctuation after the name.
        XCTAssertEqual(detector.suggest("ашду.зва", source: ru, layouts: [abc, ru, uk])?.replacement, "file.pdf")
        XCTAssertEqual(detector.suggest("ашдуюзва,", source: ru, layouts: [abc, ru, uk])?.replacement, "file.pdf,")
        // Not while the name is still typed: ашдуюзв is not a file yet.
        XCTAssertNil(detector.suggestWhileTyping("ьфштюзн", source: ru, layouts: [abc, ru, uk]))
    }

    func testCyrillicWordsWithTheKeysOfAFileNameStay() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // ю is the period key: трюки → nh.rb, плюсы → gk.cs, союзы → cj.ps, тюле → n.kt.
        for word in ["трюки", "глюки", "плюсы", "союзы", "брюки", "клюв", "плюс", "люди", "тюле", "Юле", "люки", "индюки",
                     "уютно", "валюта", "салют", "ключ", "сюжет", "нюанс", "рюкзак", "компьютер", "бюджет"] {
            XCTAssertNil(detector.suggestCompleted(word, source: ru, layouts: [abc, ru, uk], correctSpelling: true), word)
        }
        for word in ["люди", "ключ", "плюс", "валюта", "сюжет", "бюджет", "костюм"] {
            XCTAssertNil(detector.suggestCompleted(word, source: uk, layouts: [abc, ru, uk], correctSpelling: true), word)
        }
    }

    func testNamesWithCapitalsInside() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        for name in ["iPhone", "iPad", "iOS", "macOS", "GitHub", "YouTube", "ChatGPT", "JavaScript", "WhatsApp", "WiFi", "OpenAI"] {
            for source in [ru, uk] {
                let typed = try keys(name, of: abc, on: source)
                let result = detector.suggestCompleted(typed, source: source, layouts: [abc, ru, uk], preferredTargetID: source.id,
                                                       correctSpelling: true)
                XCTAssertEqual(result?.replacement, name, "\(typed) on \(source.id)")
            }
            XCTAssertNil(detector.suggestCompleted(name, source: abc, layouts: [abc, ru, uk], correctSpelling: true), name)
        }
        // Capitals that are no listed spelling are identifiers and stay: pRize, myVar, hTML, gitHub.
        for word in ["зКшяу", "ьнМфк", "рЕЬД", "пшеРги"] {
            XCTAssertNil(detector.suggest(word, source: ru, layouts: [abc, ru, uk]), word)
        }
    }

    func testEnglishContractions() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        for word in ["I'm", "it's", "don't", "I'll", "I've", "we've", "let's", "he's", "I'd", "can't", "that's", "you're",
                     "didn't", "isn't", "won't", "they're", "what's", "It's", "Don't"] {
            for source in [ru, uk] {
                let typed = try keys(word, of: abc, on: source)
                let result = detector.suggestCompleted(typed, source: source, layouts: [abc, ru, uk], preferredTargetID: source.id,
                                                       correctSpelling: true)
                XCTAssertEqual(result?.replacement, word, "\(typed) on \(source.id)")
            }
            XCTAssertNil(detector.suggestCompleted(word, source: abc, layouts: [abc, ru, uk], correctSpelling: true), word)
        }
        // A slip in a contraction is corrected like any other, and it is no Cyrillic word:
        // it'e has the keys of шеэу, one letter from шефу.
        for (typed, intended) in [("it'e", "it's"), ("k'm", "i'm"), ("dpn't", "don't"), ("thst's", "that's"),
                                  ("dont", "don't"), ("didnt", "didn't"), ("doesnt", "doesn't"), ("thats", "that's"),
                                  ("youre", "you're"), ("Dont", "Don't")] {
            let result = detector.suggestCompleted(typed, source: abc, layouts: [abc, ru, uk], preferredTargetID: ru.id,
                                                   correctSpelling: true)
            XCTAssertEqual(result?.replacement, intended, typed)
            XCTAssertEqual(result?.target.id, abc.id, typed)
        }
        // Words that only look like a contraction without its apostrophe stay.
        for word in ["cant", "wont", "its", "lets", "were", "well", "hell", "shed", "ill"] {
            XCTAssertNil(detector.suggestCompleted(word, source: abc, layouts: [abc, ru, uk], preferredTargetID: ru.id,
                                                   correctSpelling: true), word)
        }
        // The pieces subtitles split contractions into are no words: эму is not 've.
        for word in ["эму", "эы", "эе", "эь", "эдд"] {
            XCTAssertNil(detector.suggest(word, source: ru, layouts: [abc, ru, uk]), word)
        }
    }

    func testAcronymsAreNotSpellingCorrections() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), uk = try layout("Ukrainian")
        // One slip away from pdf, url, api, cpu: never respelled into an abbreviation.
        for word in ["pdt", "urk", "apu", "cpi", "apis", "urls", "pdfs", "cpus", "gpus", "sqk", "csa"] {
            let result = detector.suggestCompleted(word, source: abc, layouts: [abc, ru, uk], correctSpelling: true)
            XCTAssertFalse(["pdf", "url", "api", "cpu", "gpu", "sql", "css", "cpa", "csv"].contains(result?.replacement ?? ""),
                           "\(word) → \(result?.replacement ?? "")")
        }
        for word in ["apis", "urls", "pdfs"] {
            XCTAssertNil(detector.suggestCompleted(word, source: abc, layouts: [abc, ru, uk], correctSpelling: true), word)
        }
    }

    func testUkrainianWordsWithTheKeysOfAnAbbreviationStillSwitch() throws {
        let abc = try layout("ABC"), ru = try layout("Russian"), pc = try layout("Ukrainian-PC")
        // сім and csv share their keys: typed on the Russian layout it is the Ukrainian word.
        XCTAssertEqual(detector.suggest("сым", source: ru, layouts: [abc, ru, pc])?.replacement, "сім")
        XCTAssertNil(detector.suggest("сім", source: pc, layouts: [abc, ru, pc]))
        // де is "where"; lt is no word.
        XCTAssertNil(detector.suggest("де", source: ru, layouts: [abc, ru, pc]))
    }
}
