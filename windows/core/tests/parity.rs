//! The rules added to the Mac in Tests/SwitchCoreTests (AbbreviationTests, ExceptionTargetTests,
//! CyrillicLayoutTests, WrongLayoutSlipTests): computer abbreviations, terms with digits and
//! file names typed in a Cyrillic layout, exceptions typed in another layout, Russian words
//! typed on the Ukrainian layout and back. Inputs are typed with the Windows key positions:
//! each is the intended word converted to the layout it was typed in.

use std::collections::HashSet;
use yasno_core::detector::Query;
use yasno_core::{layouts, Detector, KeyboardLayout, Suggestion};

struct Fx { d: Detector, abc: KeyboardLayout, ru: KeyboardLayout, uk: KeyboardLayout }

fn fx() -> Fx { Fx { d: Detector::default(), abc: layouts::us(), ru: layouts::russian(), uk: layouts::ukrainian() } }

impl Fx {
    fn all(&self) -> [&KeyboardLayout; 3] { [&self.abc, &self.ru, &self.uk] }

    fn completed<'a>(&'a self, typed: &str, source: &'a KeyboardLayout, remembered: &'a KeyboardLayout, context: &str)
                     -> Option<Suggestion<'a>> {
        self.d.suggest_completed(typed, source, &self.all(), Query::default().preferring(&remembered.id).context(context), true)
    }

    /// `word` of `target` as typed on `source`.
    fn keys(&self, word: &str, target: &KeyboardLayout, source: &KeyboardLayout) -> String {
        target.convert(word, source).unwrap_or_else(|| panic!("{word} cannot be typed on {}", source.id))
    }

    fn assert_switches(&self, typed: &str, source: &KeyboardLayout, expected: &str, target: &KeyboardLayout) {
        let result = self.completed(typed, source, source, "");
        assert_eq!(result.as_ref().map(|r| r.replacement.as_str()), Some(expected), "{typed} on {}", source.id);
        assert_eq!(result.unwrap().target.id, target.id, "{typed} on {}", source.id);
    }
}

#[test]
fn computer_abbreviations_typed_in_a_cyrillic_layout() {
    let f = fx();
    let lower = ["pdf", "url", "sql", "css", "xml", "php", "api", "usb", "cpu", "gpu", "ssd", "hdd", "dns", "vpn", "ssh",
                 "ftp", "sdk", "seo", "crm", "kpi", "png", "jpg", "gif", "svg", "zip", "txt", "llm", "gpt", "faq",
                 "ai", "ip", "ui", "ux", "os", "html", "json", "http", "https", "wifi", "jpeg", "docx", "xlsx"];
    let capitals = ["PDF", "URL", "SQL", "API", "USB", "CPU", "GPU", "SSD", "VPN", "SEO", "CRM", "KPI", "NFT", "FAQ",
                    "AI", "IP", "UX", "OS", "HTML", "JSON", "HTTP"];
    for source in [&f.ru, &f.uk] {
        for word in lower.iter().chain(capitals.iter()) {
            let typed = f.keys(word, &f.abc, source);
            // іід, the keys of ssl on the Ukrainian layout, is one neighbouring key from від.
            if typed == "іід" { continue; }
            f.assert_switches(&typed, source, word, &f.abc);
        }
    }
    // Typed in their own layout they stay.
    for word in ["pdf", "PDF", "api", "json"] {
        assert!(f.completed(word, &f.abc, &f.ru, "").is_none(), "{word}");
    }
}

#[test]
fn terms_with_digits_file_names_and_contractions() {
    let f = fx();
    for source in [&f.ru, &f.uk] {
        for word in ["mp3", "MP3", "b2b", "p2p", "web3", "ipv6", "utf8", "md5", "sha256", "base64", "x64", "h264",
                     "file.pdf", "document.docx", "photo.jpg", "index.html", "report2.xlsx", "video.mp4", "setup.exe",
                     "don't", "it's", "I'm", "can't", "you're", "that's"] {
            let typed = f.keys(word, &f.abc, source);
            f.assert_switches(&typed, source, word, &f.abc);
        }
    }
    // Numbers with units and other Cyrillic text with digits stay.
    for word in ["4л", "2024г", "1С", "тест1", "3кв", "ф1"] {
        assert!(f.completed(word, &f.ru, &f.ru, "").is_none(), "{word}");
    }
    // Cyrillic words with the keys of a file name stay: ю is the period key.
    for word in ["трюки", "плюсы", "люди", "валюта", "бюджет"] {
        assert!(f.completed(word, &f.ru, &f.ru, "").is_none(), "{word}");
    }
    // A missing apostrophe is restored; words that only look like a contraction stay.
    for (typed, intended) in [("dont", "don't"), ("thats", "that's"), ("Dont", "Don't")] {
        assert_eq!(f.completed(typed, &f.abc, &f.ru, "").map(|r| r.replacement), Some(intended.to_string()), "{typed}");
    }
    for word in ["cant", "wont", "its", "were", "well"] {
        assert!(f.completed(word, &f.abc, &f.ru, "").is_none(), "{word}");
    }
}

#[test]
fn exceptions_typed_in_another_layout_switch_to_them() {
    let f = fx();
    let exceptions: HashSet<String> = ["баер", "гео", "трафик", "фармер", "peitaro", "гугл", "гугла", "ща"]
        .into_iter().map(String::from).collect();
    let all = f.all();
    for word in ["гугл", "Гугл", "гугла", "фармер", "трафик", "гео"] {
        let typed = f.keys(word, &f.ru, &f.abc);
        let q = Query::default().ignoring(&exceptions).preferring(&f.ru.id);
        let result = f.d.suggest(&typed, &f.abc, &all, q);
        assert_eq!(result.as_ref().map(|r| r.replacement.as_str()), Some(word), "{typed}");
        assert_eq!(result.unwrap().target.id, f.ru.id, "{typed}");
    }
    for source in [&f.ru, &f.uk] {
        let typed = f.keys("Peitaro", &f.abc, source);
        let result = f.d.suggest(&typed, source, &all, Query::default().ignoring(&exceptions));
        assert_eq!(result.as_ref().map(|r| r.replacement.to_lowercase()), Some("peitaro".to_string()), "{typed}");
    }
    // Typed as listed they stay, and a valid word of the typed layout is never turned into one.
    for (word, source) in [("гугл", &f.ru), ("peitaro", &f.abc), ("of", &f.abc)] {
        assert!(f.d.suggest(word, source, &all, Query::default().ignoring(&exceptions)).is_none(), "{word}");
    }
}

#[test]
fn russian_and_ukrainian_words_typed_in_each_others_layout() {
    let f = fx();
    // On Windows и is on the same key in both layouts: only words with ы, э or ъ look different.
    for (intended, target, source) in [("этот", &f.ru, &f.uk), ("это", &f.ru, &f.uk), ("были", &f.ru, &f.uk),
                                       ("должны", &f.ru, &f.uk), ("объём", &f.ru, &f.uk),
                                       ("мені", &f.uk, &f.ru), ("більше", &f.uk, &f.ru), ("тільки", &f.uk, &f.ru),
                                       ("після", &f.uk, &f.ru), ("їжак", &f.uk, &f.ru)] {
        let typed = f.keys(intended, target, source);
        assert_ne!(typed, intended);
        for context in ["", "Добре. ", "Хорошо. "] {
            let result = f.completed(&typed, source, source, context);
            assert_eq!(result.as_ref().map(|r| r.replacement.as_str()), Some(intended), "{typed} after {context:?}");
            assert_eq!(result.unwrap().target.id, target.id, "{typed}");
        }
    }
}

#[test]
fn short_text_is_as_often_an_abbreviation_or_an_initial() {
    let f = fx();
    // ее, как, вас and раз with one slip have the keys of ttf, rft, ddc and hrp.
    for typed in ["ttf", "rft", "ddc", "hrp"] {
        assert!(f.completed(typed, &f.abc, &f.ru, "").is_none(), "{typed}");
    }
    // W. has the keys of Цю; inside a Latin sentence it is an initial.
    for remembered in [&f.ru, &f.uk] {
        assert!(f.completed("W.", &f.abc, remembered, "I saw George ").is_none());
    }
    assert_eq!(f.completed("W.", &f.abc, &f.uk, "").map(|r| r.replacement), Some("Цю".to_string()));
}

/// Like NSSpellChecker, ISpellChecker passes any string in capitals and checks the pieces
/// around an apostrophe on their own. A detector asks it for words as written in a sentence.
struct LenientLexicon;

impl yasno_core::Lexicon for LenientLexicon {
    fn knows(&self, word: &str, _: yasno_core::Language) -> Option<bool> {
        let letters: String = word.chars().filter(|c| c.is_alphabetic()).collect();
        Some(letters == letters.to_uppercase() || word.contains('\''))
    }
    fn one_edit_guesses(&self, _: &str, _: yasno_core::Language) -> Vec<String> { Vec::new() }
}

#[test]
fn abbreviations_in_capitals_and_contractions_with_a_lenient_spelling_service() {
    let f = Fx { d: Detector::new(std::sync::Arc::new(LenientLexicon)), ..fx() };
    assert_eq!(yasno_core::detector::as_written("РЕЬД"), "Реьд");
    for word in ["HTML", "JSON", "HTTP", "NATO"] {
        let typed = f.keys(word, &f.abc, &f.ru);
        f.assert_switches(&typed, &f.ru, word, &f.abc);
    }
    for (typed, intended) in [("it'e", "it's"), ("dpn't", "don't")] {
        assert_eq!(f.completed(typed, &f.abc, &f.ru, "").map(|r| r.replacement), Some(intended.to_string()), "{typed}");
    }
}
