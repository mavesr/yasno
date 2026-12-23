//! Port of Sources/SwitchCore/Detector.swift. Keep the two in step: every rule here has
//! the same name and order as in the Swift file, so a fix on one side maps to the other.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, OnceLock};

use crate::chars::{self, count, is_letter, is_number, is_punctuation, is_uppercase, is_whitespace, letters};
use crate::language::Language;
use crate::layout::{KeyStroke, KeyboardLayout};
use crate::lexicon::{Lexicon, NoLexicon};
use crate::file_name;
use crate::spelling;
use crate::web_address;
use crate::word_text::{self, canonical, core_and_suffix, is_apostrophe};

/// The number of ranked words in a frequency list.
pub(crate) const LIST_SIZE: usize = 50_000;

/// A word in capitals as it would be written in a sentence: ПРИВЕТ is a word because Привет is.
pub fn as_written(word: &str) -> String {
    let letters: String = word.chars().filter(|c| c.is_alphabetic()).collect();
    if letters.chars().count() < 2 || letters != letters.to_uppercase() || letters == letters.to_lowercase() {
        return word.to_string();
    }
    let mut chars = word.chars();
    chars.next().map_or(String::new(), |first| first.to_string() + &chars.as_str().to_lowercase())
}
/// The rank of the 1,000th most common word.
pub(crate) const EVERYDAY_RANK: u32 = 1_000;
/// The score of a dictionary word ranked within the 1,000 most common.
pub(crate) fn everyday_word_score() -> f64 { (50_001.0f64 / EVERYDAY_RANK as f64).log10() }
/// The score of a dictionary word ranked within the 2,000 most common.
pub(crate) fn common_word_score() -> f64 { (50_001.0f64 / 2_000.0).log10() }
/// Dictionary words score below 4.7. A listed term with a digit, an address or a file
/// name and the user's own exception are certain in other ways.
pub(crate) const TERM_SCORE: f64 = 4.0;
pub(crate) const PATTERN_SCORE: f64 = 5.0;
pub(crate) const EXCEPTION_SCORE: f64 = 6.0;

#[derive(Clone, Debug)]
pub struct Suggestion<'a> {
    pub original: String,
    pub replacement: String,
    pub target: &'a KeyboardLayout,
    pub score: f64,
    pub lead: Option<Lead>,
}

/// Words typed before this one that the same edit corrects, with the spaces after them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Lead { pub typed: String, pub read: String }

/// What surrounds a word: exceptions, the layout the user chose last, the text before it.
#[derive(Clone, Copy, Debug)]
pub struct Query<'q> {
    pub ignored: &'q HashSet<String>,
    pub preferred: Option<&'q str>,
    pub context: &'q str,
}

pub fn no_exceptions() -> &'static HashSet<String> {
    static EMPTY: OnceLock<HashSet<String>> = OnceLock::new();
    EMPTY.get_or_init(HashSet::new)
}

impl Default for Query<'_> {
    fn default() -> Self { Query { ignored: no_exceptions(), preferred: None, context: "" } }
}

impl<'q> Query<'q> {
    pub fn preferring(self, id: &'q str) -> Self { Query { preferred: Some(id), ..self } }
    pub fn preferring_opt(self, id: Option<&'q str>) -> Self { Query { preferred: id, ..self } }
    pub fn context(self, context: &'q str) -> Self { Query { context, ..self } }
    pub fn ignoring(self, ignored: &'q HashSet<String>) -> Self { Query { ignored, ..self } }
}

/// The words are pieces of the lists built into the executable, not copies of them.
struct Storage {
    ranks: HashMap<Language, HashMap<&'static str, u32>>,
    sorted_words: HashMap<Language, Vec<&'static str>>,
    /// The rank of each word of `sorted_words`, in the same order.
    sorted_ranks: HashMap<Language, Vec<u32>>,
    /// Spellings listed with capitals beyond the first letter (PDF, iPhone).
    spellings: HashMap<Language, HashSet<String>>,
    /// The lowercased abbreviations: words listed in capitals with a rank (pdf, рф).
    acronyms: HashMap<Language, HashSet<String>>,
    /// The listed terms written with a digit (mp3, sha256), lowercased.
    terms: HashMap<Language, HashSet<String>>,
    /// Every word the supplemental list names, lowercased.
    authored: HashMap<Language, HashSet<String>>,
    /// Rare forms listed after the fifty thousand words, lowercased: valid words whose keys
    /// spell a listed word of another layout (мислі, мысли). Known, without a rank.
    forms: HashMap<Language, HashSet<&'static str>>,
}

static EN: &str = include_str!("../../../Sources/SwitchCore/Resources/en.txt");
static DE: &str = include_str!("../../../Sources/SwitchCore/Resources/de.txt");
static RU: &str = include_str!("../../../Sources/SwitchCore/Resources/ru.txt");
static UK: &str = include_str!("../../../Sources/SwitchCore/Resources/uk.txt");
static EN_SUP: &str = include_str!("../../../Sources/SwitchCore/Resources/en-supplemental.txt");
static DE_SUP: &str = include_str!("../../../Sources/SwitchCore/Resources/de-supplemental.txt");
static RU_SUP: &str = include_str!("../../../Sources/SwitchCore/Resources/ru-supplemental.txt");
static UK_SUP: &str = include_str!("../../../Sources/SwitchCore/Resources/uk-supplemental.txt");

/// A listed word in lowercase, as nearly all of them are written. The few others are kept for good:
/// the lists are read once.
fn lowercased(listed: &'static str) -> &'static str {
    let lower = listed.to_lowercase();
    if lower == listed { listed } else { Box::leak(lower.into_boxed_str()) }
}

fn lines(text: &str) -> impl Iterator<Item = &str> {
    text.split('\n').map(|l| l.strip_suffix('\r').unwrap_or(l)).filter(|l| !l.is_empty())
}

fn storage() -> &'static Storage {
    static STORAGE: OnceLock<Storage> = OnceLock::new();
    STORAGE.get_or_init(|| {
        let mut storage = Storage { ranks: HashMap::new(), sorted_words: HashMap::new(), sorted_ranks: HashMap::new(),
            spellings: HashMap::new(), acronyms: HashMap::new(), terms: HashMap::new(), authored: HashMap::new(),
            forms: HashMap::new() };
        for language in Language::ALL {
            let (base, supplemental) = match language {
                Language::English => (EN, EN_SUP),
                Language::German => (DE, DE_SUP),
                Language::Russian => (RU, RU_SUP),
                Language::Ukrainian => (UK, UK_SUP),
            };
            // Fifty thousand and the supplement: one more thousand would double the table.
            let mut words: HashMap<&'static str, u32> = HashMap::with_capacity(57_000);
            let (mut cased, mut capitals, mut digits, mut added, mut rare) =
                (HashSet::new(), HashSet::new(), HashSet::new(), HashSet::new(), HashSet::new());
            // The list scripts/build-dictionaries.py builds: one word on a line, the most
            // common first. The line number is the rank. After the fifty thousandth line come
            // rare forms, which have none. A word written with capitals beyond its first
            // letter is spelled that way (iPhone), and one in capitals is an abbreviation (USA).
            for (index, listed) in lines(base).enumerate() {
                let word = lowercased(listed);
                if !has_native_letters(word, language) || words.contains_key(word) { continue; }
                if index >= LIST_SIZE { rare.insert(word); continue; }
                if word != listed && listed.chars().skip(1).any(is_uppercase) {
                    cased.insert(listed.to_string());
                    if listed == listed.to_uppercase() { capitals.insert(word.to_string()); }
                }
                words.insert(word, index as u32 + 1);
            }
            // Small, authored additions and corrections. A line may give a rank: short tech
            // words (ios, app) must rank as common to convert from three keys. They load after
            // the base list, so a removal applies to it. A word listed with capitals beyond its
            // first letter is also spelled that way (PDF, РФ, iPhone). # starts a comment.
            for line in lines(supplemental).filter(|l| !l.starts_with('#')) {
                let mut fields = line.split(' ').filter(|s| !s.is_empty());
                let Some(listed) = fields.next() else { continue };
                // "-word" drops a listed word that is mostly typed by accident in another layout.
                if let Some(removed) = listed.strip_prefix('-') {
                    words.remove(removed);
                    added.remove(removed);
                    capitals.remove(removed);
                    cased.retain(|c: &String| c.to_lowercase() != removed);
                    continue;
                }
                if !has_native_letters(listed, language) { continue; }
                let word = lowercased(listed);
                added.insert(word.to_string());
                let authored = fields.next().and_then(|f| f.parse::<u32>().ok());
                if listed.chars().skip(1).any(is_uppercase) {
                    cased.insert(listed.to_string());
                    // With a rank it is an abbreviation; without one a word that is also
                    // written in capitals (IT, OK, HTML).
                    if authored.is_some() && listed == listed.to_uppercase() { capitals.insert(word.to_string()); }
                }
                if word.chars().any(is_number) { digits.insert(word.to_string()); }
                if let Some(authored) = authored {
                    let current = words.get(word).copied().unwrap_or(u32::MAX);
                    words.insert(word, current.min(authored));
                } else {
                    words.entry(word).or_insert(10_000);
                }
            }
            rare.retain(|w| !words.contains_key(w));
            let mut sorted: Vec<&'static str> = words.keys().copied().collect();
            sorted.sort_unstable();
            storage.sorted_ranks.insert(language, sorted.iter().map(|w| words[w]).collect());
            storage.sorted_words.insert(language, sorted);
            storage.ranks.insert(language, words);
            storage.spellings.insert(language, cased);
            storage.acronyms.insert(language, capitals);
            storage.terms.insert(language, digits);
            storage.authored.insert(language, added);
            storage.forms.insert(language, rare);
        }
        storage
    })
}

/// Subtitle frequency lists contain foreign dialogue and abbreviations. Their presence
/// must not make Latin text Russian, or a word containing ы a valid Ukrainian word.
fn has_native_letters(word: &str, language: Language) -> bool {
    let lower = word.to_lowercase();
    let mut any = false;
    for s in lower.chars().filter(|&c| chars::is_letter_or_mark(c)) {
        any = true;
        let v = s as u32;
        let ok = match language {
            Language::English | Language::German =>
                (0x61..=0x7a).contains(&v) || (0xc0..=0x24f).contains(&v) || (0x1e00..=0x1eff).contains(&v),
            Language::Russian => (0x430..=0x44f).contains(&v) || s == 'ё',
            Language::Ukrainian => ((0x430..=0x44f).contains(&v) && !"ыэъ".contains(s)) || "іїєґ".contains(s),
        };
        if !ok { return false; }
    }
    any
}

const WRAPPERS: [(char, char); 7] = [('"', '"'), ('\'', '\''), ('«', '»'), ('“', '”'), ('„', '“'), ('‘', '’'), ('(', ')')];


pub struct Detector {
    storage: &'static Storage,
    pub(crate) lexicon: Arc<dyn Lexicon>,
}

impl Default for Detector {
    fn default() -> Self { Detector::new(Arc::new(NoLexicon)) }
}

impl Detector {
    pub fn new(lexicon: Arc<dyn Lexicon>) -> Self { Detector { storage: storage(), lexicon } }

    pub fn count(&self, language: Language) -> usize { self.storage.ranks[&language].len() }

    /// Read-only word → frequency rank table, for validation tools.
    pub fn vocabulary(&self, language: Language) -> &HashMap<&'static str, u32> { &self.storage.ranks[&language] }

    pub fn rank(&self, word: &str, languages: &[Language]) -> Option<u32> {
        let lower = canonical(&word.to_lowercase());
        if let Some(rank) = self.rank_lowercased(&lower, languages) { return Some(rank); }
        // Russian is mostly written without ё, and so are the words of its list: ёлка is елка.
        if !languages.contains(&Language::Russian) || !lower.contains('ё') { return None; }
        self.rank_lowercased(&lower.replace('ё', "е"), &[Language::Russian])
    }

    /// A valid word the frequency list may lack: a rare form listed after it, or one the
    /// spelling service knows (песках, українці).
    pub(crate) fn knows_form(&self, word: &str, languages: &[Language]) -> bool {
        let lower = canonical(&word.to_lowercase());
        if languages.iter().any(|l| self.storage.forms[l].contains(lower.as_str())) { return true; }
        // The spelling service passes any string in capitals (РЕЬД, CCCH): ask for the word as
        // written in a sentence. It also takes the pieces around an English apostrophe as words
        // (it'e as it + e); the frequency list has the contractions.
        let written = as_written(word);
        let apostrophe = word.chars().any(word_text::is_apostrophe);
        let asked: Vec<Language> = languages.iter().copied()
            .filter(|l| !(apostrophe && matches!(l, Language::English | Language::German))).collect();
        self.lexicon.knows_any(&written, &asked)
    }

    /// The word is listed with exactly these capitals (PDF, iPhone).
    pub(crate) fn is_listed_spelling(&self, word: &str, languages: &[Language]) -> bool {
        languages.iter().any(|l| self.storage.spellings[l].contains(word))
    }

    /// An abbreviation listed in capitals; `lower` is lowercased.
    pub(crate) fn is_acronym(&self, lower: &str, languages: &[Language]) -> bool {
        languages.iter().any(|l| self.storage.acronyms[l].contains(lower))
    }

    /// The supplemental list names the word a layout suggestion stands for.
    pub(crate) fn is_authored(&self, suggestion: &Suggestion) -> bool {
        let lower = canonical(&core_and_suffix(&suggestion.replacement).0.to_lowercase());
        suggestion.target.languages.iter().any(|l| self.storage.authored[l].contains(&lower))
    }

    /// The frequency list has the word a layout suggestion stands for.
    pub(crate) fn is_listed(&self, suggestion: &Suggestion, languages: &[Language]) -> bool {
        self.rank(&suggestion.replacement, languages).is_some()
            || self.rank(core_and_suffix(&suggestion.replacement).0, languages).is_some()
    }

    pub(crate) fn rank_lowercased(&self, lower: &str, languages: &[Language]) -> Option<u32> {
        let mut best: Option<u32> = None;
        for language in languages {
            if let Some(&r) = self.storage.ranks[language].get(lower) {
                if best.map_or(true, |b| r < b) { best = Some(r); }
            }
        }
        best
    }

    /// Frequency corpora miss compounds such as app + store and screen + shot.
    /// Accept exactly two substantial, common words from the SAME language.
    fn is_common_latin_compound(&self, word: &str, languages: &[Language]) -> bool {
        let lower = word.to_lowercase();
        if !(7..=32).contains(&lower.len()) || !lower.bytes().all(|b| b.is_ascii_lowercase()) { return false; }
        for language in languages.iter().filter(|l| matches!(l, Language::English | Language::German)) {
            let words = &self.storage.ranks[language];
            for split in 3..=(lower.len() - 3) {
                let (Some(&first), Some(&second)) = (words.get(&lower[..split]), words.get(&lower[split..])) else { continue };
                if first <= 10_000 && second <= 10_000 && (first.min(second) <= 2_000 || first + second <= 12_500) { return true; }
            }
        }
        false
    }

    /// Only reserve physical input if some contextual choice could produce a correction.
    pub fn may_suggest(&self, word: &str, source: &KeyboardLayout, layouts: &[&KeyboardLayout], ignored: &HashSet<String>) -> bool {
        layouts.iter().any(|target| target.id != source.id
            && self.suggest(word, source, layouts, Query { ignored, preferred: Some(&target.id), context: "" }).is_some())
    }

    /// The text before the word ends with a number: 5, 1,5 or 10-15.
    pub(crate) fn follows_number(context: &str) -> bool {
        let Some(last) = context.split(is_whitespace).rfind(|w| !w.is_empty()) else { return false };
        last.chars().any(is_number) && !last.chars().any(is_letter)
    }

    /// The last word of the sentence so far is written in the alphabet of `layout`.
    pub(crate) fn follows_word(layout: &KeyboardLayout, context: &str) -> bool {
        let start = context.char_indices().rev().find(|&(_, c)| ".!?\n".contains(c)).map(|(i, c)| i + c.len_utf8()).unwrap_or(0);
        let Some(last) = context[start..].split(is_whitespace).rfind(|w| w.chars().any(is_letter)) else { return false };
        last.chars().any(|c| (0x400..=0x4ff).contains(&(c as u32))) == layout.is_cyrillic()
    }

    /// Nearby completed words resolve language ambiguity; no persistent input history.
    pub(crate) fn context_preference(&self, context: &str, input: &[&KeyboardLayout]) -> Option<String> {
        let mut targets: Vec<&KeyboardLayout> = Vec::new();
        for t in input { if !targets.iter().any(|x| x.id == t.id) { targets.push(t); } }
        if targets.len() <= 1 { return targets.first().map(|t| t.id.clone()); }
        let mut evidence: HashMap<String, f64> = HashMap::new();
        let sentence_start = context.char_indices().rev().find(|&(_, c)| ".!?\n".contains(c)).map(|(i, c)| i + c.len_utf8()).unwrap_or(0);
        let sentence = &context[sentence_start..];
        let words: Vec<&str> = sentence.split(is_whitespace).filter(|w| !w.is_empty()).collect();
        let recent = &words[words.len().saturating_sub(6)..];
        for (distance, raw) in recent.iter().rev().enumerate() {
            let word = chars::trim_punctuation(raw);
            let mut matches: Vec<(&str, u32)> = targets.iter()
                .filter_map(|t| self.rank(word, &t.languages).map(|r| (t.id.as_str(), r))).collect();
            matches.sort_by_key(|m| m.1);
            let Some(&best) = matches.first() else { continue };
            let margin = if matches.len() > 1 { (matches[1].1 as f64 / best.1 as f64).log10() } else { 2.0 };
            if margin < 0.9 { continue; }
            *evidence.entry(best.0.to_string()).or_insert(0.0) += margin.min(2.0) * 0.65f64.powi(distance as i32);
        }
        let mut ordered: Vec<(String, f64)> = evidence.into_iter().collect();
        ordered.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap());
        let best = ordered.first()?;
        let second = ordered.get(1).map_or(0.0, |s| s.1);
        if best.1 >= 0.6 && best.1 - second >= 0.6 { Some(best.0.clone()) } else { None }
    }

    fn contextual_preference(&self, context: &str, candidates: &[Suggestion]) -> Option<String> {
        let targets: Vec<&KeyboardLayout> = candidates.iter().map(|c| c.target).collect();
        self.context_preference(context, &targets)
    }

    pub fn convert_text_manually(&self, text: &str, source: &KeyboardLayout, target: &KeyboardLayout,
                                 physical_keys: Option<&[KeyStroke]>) -> Option<String> {
        if !text.is_empty() && !text.chars().any(is_letter) {
            if let Some(keys) = physical_keys {
                if source.render(keys).as_deref() == Some(text) { return target.render(keys); }
            }
            return source.convert(text, target);
        }
        if let Some(address) = web_address::converted(text, source, target) { return Some(address); }
        let source_cyrillic = source.is_cyrillic();
        let convert_word = |input: &str| -> Option<String> {
            let full = source.convert(input, target);
            if let Some(f) = &full { if self.rank(f, &target.languages).is_some() { return full; } }
            // Strip only as much literal punctuation as needed. A preceding dot may still
            // be the physical ю key (lzre.! → дякую!). A currency sign is literal too.
            let mut core = input;
            let mut length = count(input);
            while let Some(last) = core.chars().last() {
                if !(word_text::is_suffix_punctuation(last) || word_text::is_closing_symbol(last)) { break; }
                core = &core[..core.len() - last.len_utf8()];
                length -= 1;
                if length > 0 && length <= 64 {
                    if let Some(translated) = source.convert(core, target) {
                        if self.rank(&translated, &target.languages).is_some() { return Some(translated + &input[core.len()..]); }
                    }
                }
            }
            // Quotes or brackets around a word keep their look: "ghbdtn" → "привет".
            let ch: Vec<char> = input.chars().collect();
            if !source_cyrillic && ch.len() > 2 {
                let (open, close) = (ch[0], ch[ch.len() - 1]);
                if WRAPPERS.iter().any(|&(o, c)| o == open && c == close) {
                    let inner: String = ch[1..ch.len() - 1].iter().collect();
                    if let Some(inner) = source.convert(&inner, target) {
                        if self.rank(&inner, &target.languages).is_some() { return Some(format!("{open}{inner}{close}")); }
                    }
                }
            }
            if source_cyrillic {
                let mut converted = String::new();
                for (i, &c) in ch.iter().enumerate() {
                    let embedded = i > 0 && i + 1 < ch.len() && is_letter(ch[i - 1]) && is_letter(ch[i + 1]);
                    let mapped = source.convert(&c.to_string(), target);
                    let apostrophe = is_apostrophe(c) || mapped.as_ref().is_some_and(|m| m.chars().any(is_apostrophe));
                    if is_punctuation(c) && !(embedded && apostrophe) { converted.push(c); }
                    else { converted.push_str(&mapped?); }
                }
                return Some(converted);
            }
            full
        };
        let mut output = String::new();
        let mut word = String::new();
        for c in text.chars() {
            if is_whitespace(c) {
                output.push_str(&convert_word(&word)?);
                output.push(c);
                word.clear();
            } else { word.push(c); }
        }
        output.push_str(&convert_word(&word)?);
        Some(output)
    }

    pub fn convert_manually<'a>(&self, text: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout],
                                preferred: Option<&str>, physical_keys: Option<&[KeyStroke]>) -> Option<Suggestion<'a>> {
        let words: Vec<&str> = text.split(is_whitespace).filter(|w| !w.is_empty()).collect();
        let source_cyrillic = source.is_cyrillic();
        let source_recognized = words.iter().any(|w| self.rank(chars::trim_punctuation(w), &source.languages).is_some());
        let available: Vec<&'a KeyboardLayout> = layouts.iter().copied().filter(|l| l.id != source.id).collect();
        let other_alphabet: Vec<&'a KeyboardLayout> = available.iter().copied().filter(|l| l.is_cyrillic() != source_cyrillic).collect();
        // An explicit conversion of already valid Cyrillic should produce Latin keystrokes.
        let targets = if source_recognized && !other_alphabet.is_empty() { other_alphabet } else { available };
        let all: Vec<Suggestion<'a>> = targets.iter().filter_map(|&target| {
            let converted = self.convert_text_manually(text, source, target, physical_keys)?;
            let score = words.iter().fold(0.0, |sum, w| {
                match self.convert_text_manually(w, source, target, None)
                    .and_then(|o| self.rank(chars::trim_punctuation(&o), &target.languages)) {
                    Some(r) => sum + (50_001.0 / r as f64).log10(),
                    None => sum,
                }
            });
            Some(Suggestion { original: text.into(), replacement: converted, target, score, lead: None })
        }).collect();
        // A glyph shared by RU and UK must still change on the first tap when
        // another available layout gives a different glyph (e.g. % → $, п → g).
        let changed: Vec<Suggestion<'a>> = all.iter().filter(|s| s.replacement != text).cloned().collect();
        let mut candidates = if changed.is_empty() { all } else { changed };
        candidates.sort_by(|a, b| {
            use std::cmp::Ordering;
            if a.score != b.score { return b.score.partial_cmp(&a.score).unwrap_or(Ordering::Equal); }
            let (ap, bp) = (Some(a.target.id.as_str()) == preferred, Some(b.target.id.as_str()) == preferred);
            if ap != bp { return if ap { Ordering::Less } else { Ordering::Greater }; }
            let (ac, bc) = (a.target.is_cyrillic(), b.target.is_cyrillic());
            if ac != bc { return if source_cyrillic != ac { Ordering::Less } else { Ordering::Greater }; }
            a.target.id.cmp(&b.target.id)
        });
        let best = candidates.first()?.clone();
        Some(candidates.iter().find(|c| Some(c.target.id.as_str()) == preferred && c.replacement == best.replacement)
            .cloned().unwrap_or(best))
    }

    pub fn suggest<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout], q: Query) -> Option<Suggestion<'a>> {
        self.suggest_full(word, source, layouts, q, false, false)
    }

    pub fn suggest_manual<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout], q: Query) -> Option<Suggestion<'a>> {
        self.suggest_full(word, source, layouts, q, true, false)
    }

    /// `live` marks an unfinished word: punctuation at its end may still become a letter.
    pub(crate) fn suggest_full<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout],
                                   q: Query, manual: bool, live: bool) -> Option<Suggestion<'a>> {
        if q.ignored.contains(&word.to_lowercase()) { return None; }
        if !manual {
            if let Some(exception) = self.suggest_exception(word, source, layouts, q) { return Some(exception); }
        }
        if self.rank(word, &source.languages).is_none() {
            if let Some(address) = self.suggest_address(word, source, layouts) {
                if manual || !self.is_valid_native_text(word, source) { return Some(address); }
            }
            // A file name is complete only with its extension: ашдуюзв is not file.pdf yet.
            if !manual && !live {
                if let Some(file) = self.suggest_file_name(word, source, layouts) {
                    if !self.is_valid_native_text(word, source) { return Some(file); }
                }
            }
        }
        if !manual && word.chars().any(is_number) { return self.suggest_term_with_digits(word, source, layouts); }
        let length = count(word);
        if !(1..=if manual { 128 } else { 64 }).contains(&length) || word.chars().any(is_number)
            || word.chars().any(|c| "@/_=".contains(c)) { return None; }
        if !manual && length == 1 { return self.suggest_single_letter(word, source, layouts, q); }
        let letters = letters(word);
        if letters.is_empty() { return None; }
        // An initial inside a sentence in its alphabet (George W. Bush): W. is not Цю.
        if !manual && length == 2 && word.ends_with('.') && word.chars().next().is_some_and(is_uppercase)
            && Self::follows_word(source, q.context) { return None; }
        // Preserve valid words. For two-letter strings, a rare dictionary abbreviation
        // alone is not enough to defeat a common pronoun in context.
        let valid_languages = &source.languages;
        let base_word = core_and_suffix(word).0;
        let base_count = count(base_word);
        let source_rank = [self.rank(word, valid_languages), self.rank(base_word, valid_languages)].into_iter().flatten().min();
        let short = base_count == 2;
        // A recognized full word is evidence of deliberate native input, even when rare.
        if !manual { if let Some(sr) = source_rank { if sr <= 5_000 || base_count >= 4 { return None; } } }
        // A word right after a number is a unit of measure: 5 шт, not 5 in.
        if !manual && source_rank.is_some() && Self::follows_number(q.context) { return None; }
        // Avoid touching code identifiers and acronyms. Title case remains supported. A
        // finished word in capitals may convert when it spells a dictionary word; shorter
        // capitals, and capitals inside a word, convert only into a spelling listed with
        // exactly these capitals (ЗВА → PDF, шЗрщту → iPhone), once the word is complete.
        let letter_count = count(&letters);
        let capitals = letter_count > 1 && letters == letters.to_uppercase();
        let capital_word = capitals && !live && letter_count >= 4;
        let unusual_capitals = !manual && if capitals { !capital_word } else { letters.chars().skip(1).any(is_uppercase) };
        if unusual_capitals && live { return None; }

        let mut candidates: Vec<Suggestion<'a>> = Vec::new();
        for &target in layouts.iter().filter(|t| t.id != source.id) {
            let Some(converted) = source.convert(word, target) else { continue };
            if converted == word { continue; }
            // Judge the word without punctuation the target layout puts at its end;
            // literal punctuation typed in the source stays literal.
            let (converted_core, converted_suffix) = core_and_suffix(&converted);
            let suffix_count = count(converted_suffix);
            // Windows only: the Russian and Ukrainian comma and period are the keys of ? and /
            // on the Latin layout (the Apple layouts put them elsewhere). «lzre.?» is «дякую,».
            let windows_comma = !source.is_cyrillic() && target.is_cyrillic() && !converted_suffix.is_empty()
                && chars::suffix(word, suffix_count).chars().zip(converted_suffix.chars())
                    .all(|pair| matches!(pair, ('?', ',') | ('/', '.')));
            let typed_symbols = windows_comma || (!converted_suffix.is_empty()
                && !chars::suffix(word, suffix_count).chars().any(word_text::is_suffix_punctuation));
            let dictionary_rank = self.rank(&converted, &target.languages).or_else(|| {
                if typed_symbols && !converted_core.is_empty() { self.rank(converted_core, &target.languages) } else { None }
            });
            let candidate_rank = if let Some(r) = dictionary_rank { r }
                else if !live && source_rank.is_none() && (converted_suffix.is_empty() || typed_symbols) && count(converted_core) >= 5
                    && (converted_core.chars().all(is_letter)
                        || (target.has_language(Language::Ukrainian) && word_text::is_orthographic_word(converted_core)))
                    && self.knows_form(converted_core, &target.languages) {
                    // A valid form outside the frequency list: weak evidence, below any dictionary word.
                    30_000
                } else { continue };
            // The word the rank belongs to: le in le, (дуб) is two letters, not three.
            let judged: &str = if typed_symbols && self.rank(&converted, &target.languages).is_none() { converted_core } else { &converted };
            if !manual {
                let output_letters = letters_of(&converted);
                let output_capitals = count(&output_letters) > 1 && output_letters == output_letters.to_uppercase();
                let listed = self.is_listed_spelling(judged, &target.languages);
                if unusual_capitals && !listed { continue; }
                if output_capitals && !listed && !(capital_word && dictionary_rank.is_some_and(|r| r <= 20_000)) { continue; }
                if !output_capitals && !listed && output_letters.chars().skip(1).any(is_uppercase) { continue; }
                // The same keys spell a word of the typed layout (дуб, шею) or a foreign word
                // and a punctuation mark (le, and it.): the word as typed is meant.
                if typed_symbols && (source_rank.is_some() || self.knows_form(base_word, valid_languages)) { continue; }
                // One letter and a mark (еж → t;) only for a letter that is a word: z^ is я,.
                if count(judged) == 1 && !is_one_letter_word(judged, &target.languages) { continue; }
            }
            let apostrophe_word = target.has_language(Language::Ukrainian) && converted.chars().any(is_apostrophe)
                && word_text::is_orthographic_word(&converted);
            // Marks typed with keys that are letters here (le, from дуб) are not part of the
            // word; symbols no one types after a word (Eds^ for Увы,) are evidence for it.
            let letter_marks = if typed_symbols && judged != converted {
                chars::suffix(word, suffix_count).chars().filter(|&c| is_letter(c)).count()
            } else { 0 };
            // One such mark or an ellipsis ends a word (нуыю is "yes."). Two in a row do not.
            if !manual && letter_marks > 1 && !(letter_marks >= 3 && converted_suffix.chars().all(|c| c == '.')) { continue; }
            let judged_length = if letter_marks > 0 { length.min(count(judged)) } else { length };
            let max_rank = if manual || apostrophe_word { 50_000 } else if judged_length <= 2 { 2_000 }
                else if judged_length == 3 { 4_000 } else { 50_000 };
            if candidate_rank > max_rank { continue; }
            let score = (50_001.0 / candidate_rank as f64).log10();
            candidates.push(Suggestion { original: word.into(), replacement: converted, target, score, lead: None });
        }
        // Unknown compounds are a fallback only. Only Cyrillic → Latin qualifies.
        if candidates.is_empty() && source_rank.is_none() && !capitals && !unusual_capitals && source.is_cyrillic() {
            for &target in layouts.iter().filter(|t| t.id != source.id && !t.is_cyrillic()) {
                let Some(converted) = source.convert(word, target) else { continue };
                if converted == word || !self.is_common_latin_compound(&converted, &target.languages) { continue; }
                candidates.push(Suggestion { original: word.into(), replacement: converted, target,
                                             score: (50_001.0f64 / 40_000.0).log10(), lead: None });
            }
        }
        // The spelling service and the rare forms after the list know inflections the
        // frequency list lacks. Such a form stays, unless the same keys give an everyday
        // word of the other Cyrillic layout: билі is a form of било, and far more often
        // были typed on the Ukrainian layout.
        let mut rare_form = false;
        if !manual && !candidates.is_empty() && source_rank.is_none() && base_count >= 4
            && self.knows_form(base_word, valid_languages) {
            candidates.retain(|c| source.is_cyrillic() && c.target.is_cyrillic() && c.score >= everyday_word_score());
            if candidates.is_empty() { return None; }
            rare_form = true;
        }
        // Between RU and UK the same keys spell both languages: a name or form missing from
        // the list stays when the sentence so far is in the source language. Not a word that
        // is one of the most common in the other language: Russian typed by habit on the
        // Ukrainian layout spells real Ukrainian words (установи → установі, версию → версію),
        // so the context looks Ukrainian, yet єтот is этот.
        if !manual && source_rank.is_none() && source.is_cyrillic() && candidates.iter().any(|c| c.target.is_cyrillic())
            && (rare_form || !candidates.iter().any(|c| c.target.is_cyrillic() && c.score >= everyday_word_score())) {
            let mut targets: Vec<&KeyboardLayout> = vec![source];
            targets.extend(candidates.iter().map(|c| c.target));
            if self.context_preference(q.context, &targets).as_deref() == Some(source.id.as_str()) {
                candidates.retain(|c| !c.target.is_cyrillic());
            }
        }
        candidates.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap());
        let Some(best) = candidates.first().cloned() else {
            // A punctuation key may itself represent a Cyrillic letter (e.g. . → ю).
            // Try the complete key sequence first; only then treat punctuation as a suffix.
            let last = word.chars().last();
            let core = if last.is_some_and(|c| ".,!?;:…\"'’)]}".contains(c)) { chars::drop_last(word, 1) } else { word };
            if !live && !core.is_empty() && core != word {
                if let Some(inner) = self.suggest_full(core, source, layouts, q, manual, false) {
                    // The Cyrillic layouts type the period and the comma with other keys than the
                    // Latin ones. After a short word such a mark was typed by someone who knew the
                    // layout: гр. and оф. are abbreviations, not uh. and ja.
                    let mark = &word[core.len()..];
                    if !manual && source.is_cyrillic() && !inner.target.is_cyrillic() && count(&letters_of(core)) < 4
                        && source.convert(mark, inner.target).as_deref() != Some(mark) { return None; }
                    return Some(Suggestion { original: word.into(), replacement: inner.replacement + mark,
                                             target: inner.target, score: inner.score, lead: None });
                }
            }
            return None;
        };
        // A rare short word of the typed layout stays inside a sentence in its language,
        // after a word in its alphabet: шт after «мне нужно пять», vs after "Real Madrid".
        if !manual && source_rank.is_some() && Self::follows_word(source, q.context) {
            let mut targets: Vec<&KeyboardLayout> = candidates.iter().map(|c| c.target).collect();
            targets.push(source);
            if self.context_preference(q.context, &targets).as_deref() == Some(source.id.as_str()) { return None; }
        }
        if !manual {
            if let (Some(sr), Some(tr)) = (source_rank, self.rank(&best.replacement, &best.target.languages)) {
                if tr > 2_000 || (sr as f64 / tr as f64) < if short { 40.0 } else { 20.0 } { return None; }
            }
        }
        let preference = self.contextual_preference(q.context, &candidates).or_else(|| q.preferred.map(String::from));
        // Identical output in RU/UK is not a reason to change an already active Cyrillic layout.
        if !manual {
            if let Some(second) = candidates.iter().find(|c| c.replacement != best.replacement) {
                if best.score - second.score < 0.9 {
                    // Only resolve near-tied Cyrillic alternatives with an actual language preference.
                    if candidates.iter().all(|c| c.target.is_cyrillic()) {
                        if let Some(p) = candidates.iter().find(|c| Some(&c.target.id) == preference.as_ref() && best.score - c.score < 0.9) {
                            return Some(p.clone());
                        }
                    }
                    return None;
                }
            }
        }
        if let Some(p) = candidates.iter().find(|c| c.replacement == best.replacement && Some(&c.target.id) == preference.as_ref()) {
            return Some(p.clone());
        }
        let same: Vec<&Suggestion<'a>> = candidates.iter().filter(|c| c.replacement == best.replacement).collect();
        if !manual && same.iter().any(|c| c.target.languages != best.target.languages) {
            // Two Latin layouts that type the same word (US and German for "hello"): the word is
            // right either way; take the layout whose own language knows it best. Windows only:
            // the Mac rarely has two Latin layouts with the same letters.
            if same.iter().all(|c| !c.target.is_cyrillic()) {
                let rank = |c: &&&Suggestion<'a>| c.target.languages.first()
                    .and_then(|l| self.rank(&best.replacement, std::slice::from_ref(l))).unwrap_or(u32::MAX);
                return same.iter().min_by_key(rank).map(|c| (*c).clone());
            }
            return None;
        }
        Some(best)
    }

    /// The user's exceptions are words they write. Text that another layout turns into one of
    /// them with the same keys was meant as that word (ueuk → гугл, Зушефкщ → Peitaro), unless
    /// it is itself a word of the layout it was typed in: "of" has the keys of ща.
    fn suggest_exception<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout],
                             q: Query) -> Option<Suggestion<'a>> {
        if q.ignored.is_empty() || !(2..=64).contains(&count(word)) { return None; }
        let mut matches: Vec<Suggestion<'a>> = Vec::new();
        for &target in layouts.iter().filter(|t| t.id != source.id) {
            let Some(converted) = source.convert(word, target) else { continue };
            if converted == word { continue; }
            let lower = canonical(&converted.to_lowercase());
            // Also before punctuation the target layout has on these keys (ueuk^ → гугл,).
            let core = core_and_suffix(&lower).0;
            if !(q.ignored.contains(&lower) || (!core.is_empty() && q.ignored.contains(core))) { continue; }
            matches.push(Suggestion { original: word.into(), replacement: converted, target, score: EXCEPTION_SCORE, lead: None });
        }
        if matches.is_empty() { return None; }
        let base = core_and_suffix(word).0;
        if self.rank(word, &source.languages).is_some() || self.rank(base, &source.languages).is_some()
            || self.knows_form(base, &source.languages) { return None; }
        let preference = self.contextual_preference(q.context, &matches).or_else(|| q.preferred.map(String::from));
        let index = matches.iter().position(|m| Some(&m.target.id) == preference.as_ref()).unwrap_or(0);
        Some(matches.swap_remove(index))
    }

    /// The typed text may still grow into one of the user's exceptions.
    fn is_exception_prefix(word: &str, ignored: &HashSet<String>) -> bool {
        if ignored.is_empty() { return false; }
        let lower = canonical(&word.to_lowercase());
        ignored.iter().any(|e| count(e) > count(&lower) && e.starts_with(&lower))
    }

    /// A Cyrillic word whose ю key happens to spell a domain is text, not an address.
    fn is_valid_native_text(&self, word: &str, source: &KeyboardLayout) -> bool {
        if !source.is_cyrillic() { return false; }
        let core = core_and_suffix(word).0;
        if count(core) < 2 || !core.chars().all(is_letter) { return false; }
        // Either Cyrillic language: a Russian word may be typed on the Ukrainian layout.
        let languages = [Language::Russian, Language::Ukrainian];
        self.rank(core, &languages).is_some() || self.knows_form(core, &languages)
    }

    /// While a word is still being typed only an unmistakable address converts.
    pub(crate) fn is_explicit_address(output: &str) -> bool {
        let lower = output.to_lowercase();
        if lower.contains("://") || lower.starts_with("www.") || lower.contains('/') { return true; }
        let host: &str = lower.split([':', '/', '?', '#']).next().unwrap_or("");
        let labels: Vec<&str> = host.split('.').filter(|l| !l.is_empty()).collect();
        labels.len() >= 3 || labels.last().map_or(0, |l| count(l)) >= 3
            || host.chars().any(|c| is_number(c) || c == '-')
    }

    fn suggest_address<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout]) -> Option<Suggestion<'a>> {
        if count(word) > 512 { return None; }
        for &target in layouts.iter().filter(|t| t.id != source.id) {
            if let Some(output) = web_address::converted(word, source, target) {
                return Some(Suggestion { original: word.into(), replacement: output, target, score: PATTERN_SCORE, lead: None });
            }
        }
        None
    }

    /// A name with a known extension (ашдуюзва → file.pdf). With a two-letter extension the
    /// name must be a word or carry a digit, "_" or "-": трюки has the keys of nh.rb.
    fn suggest_file_name<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout]) -> Option<Suggestion<'a>> {
        if count(word) > 128 { return None; }
        for &target in layouts.iter().filter(|t| t.id != source.id) {
            let Some(output) = file_name::converted(word, source, target) else { continue };
            let labels: Vec<&str> = output.split('.').filter(|l| !l.is_empty()).collect();
            if let (Some(first), Some(last)) = (labels.first(), labels.last()) {
                if count(last) == 2 && !first.chars().any(|c| is_number(c) || c == '_' || c == '-')
                    && self.rank(first, &target.languages).is_none() { continue; }
            }
            return Some(Suggestion { original: word.into(), replacement: output, target, score: PATTERN_SCORE, lead: None });
        }
        None
    }

    /// Terms written with digits switch only when the supplemental list has them (mp3, b2b,
    /// sha256). Any other text with a digit is left alone: 4л, 1с and т34 mean what they say.
    fn suggest_term_with_digits<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout]) -> Option<Suggestion<'a>> {
        if !(3..=32).contains(&count(word)) || word.chars().any(|c| "@/_=".contains(c)) { return None; }
        let (core, suffix) = core_and_suffix(word);
        if self.rank(core, &source.languages).is_some() { return None; }
        let is_term = |text: &str, target: &KeyboardLayout| {
            let lower = text.to_lowercase();
            target.languages.iter().any(|l| self.storage.terms[l].contains(&lower))
        };
        for &target in layouts.iter().filter(|t| t.id != source.id) {
            // The whole key sequence first (ьз3б → mp3,), then punctuation typed as itself (ьз3, → mp3,).
            if let Some(converted) = source.convert(word, target) {
                if converted != word && is_term(core_and_suffix(&converted).0, target) {
                    return Some(Suggestion { original: word.into(), replacement: converted, target, score: TERM_SCORE, lead: None });
                }
            }
            if !suffix.is_empty() {
                if let Some(converted) = source.convert(core, target) {
                    if converted != core && is_term(&converted, target) {
                        return Some(Suggestion { original: word.into(), replacement: converted + suffix, target, score: TERM_SCORE, lead: None });
                    }
                }
            }
        }
        None
    }

    /// The rank of the most common word that starts with `prefix`. An abbreviation is never
    /// what a slip was meant to be, so a search for one leaves them out.
    pub(crate) fn best_rank_starting_with(&self, prefix: &str, languages: &[Language], abbreviations: bool) -> Option<u32> {
        let mut best: Option<u32> = None;
        for language in languages {
            let words = &self.storage.sorted_words[language];
            let ranks = &self.storage.sorted_ranks[language];
            let mut index = prefix_start(prefix, words);
            while index < words.len() && words[index].starts_with(prefix) {
                if best.map_or(true, |b| ranks[index] < b)
                    && (abbreviations || !self.storage.acronyms[language].contains(words[index])) { best = Some(ranks[index]); }
                index += 1;
            }
        }
        best
    }

    /// The likeliest native word the text typed so far starts with one slip in it: кувшы… is
    /// кувши… (кувшин), пукт… is пут… (пути), щлюб… is люб… (люблю). Its frequency times the
    /// likelihood of that slip; 0 when no native word starts like that.
    pub(crate) fn native_prefix_slip_weight(&self, word: &str, source: &KeyboardLayout) -> f64 {
        let typed = canonical(&word.to_lowercase());
        let letters: Vec<char> = typed.chars().collect();
        if !(4..=32).contains(&letters.len()) { return 0.0; }
        let mut best = 0.0f64;
        let mut consider = |text: &[char]| {
            let prefix: String = text.iter().collect();
            if let Some(rank) = self.best_rank_starting_with(&prefix, &source.languages, false) {
                best = best.max(spelling::slip_likelihood(&typed, &prefix, source) / rank as f64);
            }
        };
        let mut buffer = letters.clone();
        // A stray key; the last one typed may be it.
        for index in 0..letters.len() {
            buffer.remove(index);
            consider(&buffer);
            buffer.insert(index, letters[index]);
        }
        for index in 0..letters.len() - 1 {
            if letters[index] == letters[index + 1] { continue; }
            buffer.swap(index, index + 1);
            consider(&buffer);
            buffer.swap(index, index + 1);
        }
        let alphabet: Vec<char> = spelling::alphabet(&source.languages).chars().collect();
        // Another key instead of the right one.
        for index in 0..letters.len() {
            for &letter in alphabet.iter().filter(|&&l| l != letters[index]) {
                buffer[index] = letter;
                consider(&buffer);
            }
            buffer[index] = letters[index];
        }
        // A missed key. After the last one the text itself would start a native word.
        for index in 0..letters.len() {
            buffer.insert(index, ' ');
            for &letter in &alphabet {
                buffer[index] = letter;
                consider(&buffer);
            }
            buffer.remove(index);
        }
        best
    }

    /// A native word may still be incomplete. Do not switch its recognized prefixes.
    pub(crate) fn is_native_prefix(&self, word: &str, languages: &[Language]) -> bool {
        let prefix = canonical(&word.to_lowercase());
        languages.iter().any(|l| {
            let words = &self.storage.sorted_words[l];
            let low = prefix_start(&prefix, words);
            low < words.len() && words[low].starts_with(&prefix)
        })
    }

    /// A partial word is weaker evidence than an exact match. Require at least two
    /// common completions in one language. Return the typed prefix, never a completion.
    fn suggest_prefix_while_typing<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout],
                                       q: Query) -> Option<Suggestion<'a>> {
        let letters = letters(word);
        if !(4..=32).contains(&count(word)) || count(&letters) < 4 || letters == letters.to_uppercase()
            || letters.chars().skip(1).any(is_uppercase)
            || word.chars().any(|c| is_number(c) || "@/_=".contains(c)) { return None; }
        let source_cyrillic = source.is_cyrillic();
        let mut candidates: Vec<Suggestion<'a>> = Vec::new();
        for &target in layouts.iter().filter(|t| t.id != source.id) {
            if source_cyrillic == target.is_cyrillic() { continue; }
            let Some(converted) = source.convert(word, target) else { continue };
            if converted == word || !converted.chars().all(is_letter) || q.ignored.contains(&converted.to_lowercase())
                || self.rank(&converted, &target.languages).is_some() { continue; }
            let prefix = canonical(&converted.to_lowercase());
            let confident = target.languages.iter().any(|l| {
                let words = &self.storage.sorted_words[l];
                let ranks = &self.storage.sorted_ranks[l];
                let mut index = prefix_start(&prefix, words);
                let mut matches = 0;
                while index < words.len() && words[index].starts_with(&prefix) {
                    if ranks[index] <= 10_000 {
                        matches += 1;
                        if matches == 2 { return true; }
                    }
                    index += 1;
                }
                false
            });
            if confident { candidates.push(Suggestion { original: word.into(), replacement: converted, target, score: 0.0, lead: None }); }
        }
        let preference = self.contextual_preference(q.context, &candidates).or_else(|| q.preferred.map(String::from));
        if let Some(p) = candidates.iter().find(|c| Some(&c.target.id) == preference.as_ref()) { return Some(p.clone()); }
        if candidates.len() == 1 { candidates.pop() } else { None }
    }

    /// Text typed on a Ukrainian layout is not switched to Russian while the word is typed.
    fn live_targets<'a>(&self, layouts: &[&'a KeyboardLayout], word: &str, source: &KeyboardLayout) -> Vec<&'a KeyboardLayout> {
        // услу… starts услугами: on the Ukrainian layout, as on the Russian one, it is not Ecke.
        let cyrillic_word = count(word) >= 4 && Self::counterpart(source, layouts).is_some_and(|other| source.convert(word, other)
            .is_some_and(|read| self.is_native_prefix(&read, &other.languages)));
        let layouts: Vec<&'a KeyboardLayout> = layouts.iter().copied().filter(|l| !cyrillic_word || l.is_cyrillic()).collect();
        if !source.has_language(Language::Ukrainian) { return layouts; }
        layouts.into_iter().filter(|l| !l.has_language(Language::Russian)).collect()
    }

    pub fn suggest_while_typing<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout],
                                    q: Query, spelling_aware: bool) -> Option<Suggestion<'a>> {
        let layouts = self.live_targets(layouts, word, source);
        if count(word) < 4 || q.ignored.contains(&word.to_lowercase()) { return None; }
        if self.is_native_prefix(word, &source.languages) || Self::is_exception_prefix(word, q.ignored) { return None; }
        if let Some(address) = self.suggest_address(word, source, &layouts) {
            return (Self::is_explicit_address(&address.replacement) && !self.is_valid_native_text(word, source)).then_some(address);
        }
        let exact = self.suggest_full(word, source, &layouts, q, false, true);
        let exact_found = exact.is_some();
        let result = exact.or_else(|| self.suggest_prefix_while_typing(word, source, &layouts, q))?;
        if spelling_aware {
            let mut slips = NativeSlips::new(word, source);
            if slips.outweigh(&result, exact_found, false, self) { return None; }
        }
        if self.waits_for_remembered_cyrillic(&result, word, source, &layouts, q.preferred) { return None; }
        Some(result)
    }

    /// Between the Cyrillic layouts the remembered one may still be meant: the keys of
    /// грош are the start of гроші, those of Пути the start of Путін, a name no list
    /// has. The whole word decides.
    fn waits_for_remembered_cyrillic(&self, result: &Suggestion, word: &str, source: &KeyboardLayout,
                                     layouts: &[&KeyboardLayout], preferred: Option<&str>) -> bool {
        let Some(preferred_id) = preferred else { return false };
        if result.target.id == preferred_id { return false; }
        let Some(preferred) = layouts.iter().find(|l| l.id == preferred_id) else { return false };
        if !preferred.is_cyrillic() || !result.target.is_cyrillic() { return false; }
        let Some(alternative) = source.convert(word, preferred) else { return false };
        alternative != result.replacement || self.is_native_prefix(&alternative, &preferred.languages)
    }

    pub fn may_suggest_while_typing(&self, word: &str, source: &KeyboardLayout, layouts: &[&KeyboardLayout],
                                    ignored: &HashSet<String>, spelling_aware: bool) -> bool {
        let layouts = self.live_targets(layouts, word, source);
        if count(word) < 4 || ignored.contains(&word.to_lowercase()) || self.is_native_prefix(word, &source.languages)
            || Self::is_exception_prefix(word, ignored) { return false; }
        if let Some(address) = self.suggest_address(word, source, &layouts) {
            return Self::is_explicit_address(&address.replacement) && !self.is_valid_native_text(word, source);
        }
        let mut slips = NativeSlips::new(word, source);
        layouts.iter().any(|target| {
            if target.id == source.id { return false; }
            let q = Query { ignored, preferred: Some(&target.id), context: "" };
            let exact = self.suggest_full(word, source, &layouts, q, false, true);
            let exact_found = exact.is_some();
            let Some(result) = exact.or_else(|| self.suggest_prefix_while_typing(word, source, &layouts, q)) else { return false };
            if spelling_aware && slips.outweigh(&result, exact_found, false, self) { return false; }
            !self.waits_for_remembered_cyrillic(&result, word, source, &layouts, Some(&target.id))
        })
    }

    /// Typing stopped on a word that did not switch while it was typed: too short for that
    /// (Countries on Unity: гыф → usa), or close to a native word (рфму: have, next to раму).
    /// A search field gets no Space to check it, so it is checked as a complete word, unless
    /// it may still grow into a native word (рус → руслан).
    pub fn suggest_after_pause<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout],
                                   q: Query, spelling_aware: bool) -> Option<Suggestion<'a>> {
        let layouts = self.live_targets(layouts, word, source);
        if count(word) < 2 || q.ignored.contains(&word.to_lowercase()) || self.is_native_prefix(word, &source.languages)
            || Self::is_exception_prefix(word, q.ignored) { return None; }
        // As while typing: a bare name.tld may be the start of a word (зароютс → pfhj.nc).
        if count(word) >= 4 {
            if let Some(address) = self.suggest_address(word, source, &layouts) {
                return (Self::is_explicit_address(&address.replacement) && !self.is_valid_native_text(word, source)).then_some(address);
            }
        }
        let result = self.suggest_full(word, source, &layouts, q, false, true)?;
        if spelling_aware {
            let mut slips = NativeSlips::new(word, source);
            if slips.outweigh(&result, true, true, self) { return None; }
        }
        if count(word) >= 4 && self.waits_for_remembered_cyrillic(&result, word, source, &layouts, q.preferred) { return None; }
        Some(result)
    }

    pub fn may_suggest_after_pause(&self, word: &str, source: &KeyboardLayout, layouts: &[&KeyboardLayout],
                                   ignored: &HashSet<String>, spelling_aware: bool) -> bool {
        layouts.iter().any(|t| t.id != source.id
            && self.suggest_after_pause(word, source, layouts, Query { ignored, preferred: Some(&t.id), context: "" }, spelling_aware).is_some())
    }

    /// Frequency corpora include initials (b, f, z). Only actual one-letter words count.
    fn suggest_single_letter<'a>(&self, word: &str, source: &'a KeyboardLayout, layouts: &[&'a KeyboardLayout],
                                 q: Query) -> Option<Suggestion<'a>> {
        let first = word.chars().next()?;
        if !is_letter(first) || is_one_letter_word(word, &source.languages) { return None; }
        let candidates: Vec<Suggestion<'a>> = layouts.iter().filter_map(|&target| {
            if target.id == source.id { return None; }
            let output = source.convert(word, target)?;
            (output != word && is_one_letter_word(&output, &target.languages))
                .then(|| Suggestion { original: word.into(), replacement: output, target, score: 1.0, lead: None })
        }).collect();
        // An initial inside English text (D, P) stays when the context is the source language.
        if is_uppercase(first) && !candidates.is_empty() {
            let mut targets: Vec<&KeyboardLayout> = vec![source];
            targets.extend(candidates.iter().map(|c| c.target));
            if self.context_preference(q.context, &targets).as_deref() == Some(source.id.as_str()) { return None; }
        }
        let preference = self.contextual_preference(q.context, &candidates).or_else(|| q.preferred.map(String::from));
        if let Some(p) = candidates.iter().find(|c| Some(&c.target.id) == preference.as_ref()) { return Some(p.clone()); }
        if candidates.len() == 1 { candidates.into_iter().next() } else { None }
    }
}

pub(crate) fn is_one_letter_word(value: &str, languages: &[Language]) -> bool {
    let lower = value.to_lowercase();
    languages.iter().any(|l| match l {
        Language::English => value == "a" || value == "A" || value == "I",
        Language::German => false,
        Language::Russian => count(&lower) == 1 && "яиауксвзо".contains(lower.as_str()),
        Language::Ukrainian => count(&lower) == 1 && "яіауйвзсоє".contains(lower.as_str()),
    })
}

/// The native words one slip away from a word that is still being typed, weighed against
/// what another layout makes of it. The neighbour search runs once for all targets.
struct NativeSlips<'w> {
    word: &'w str,
    source: &'w KeyboardLayout,
    weight: Option<f64>,
    any: Option<bool>,
}

impl<'w> NativeSlips<'w> {
    fn new(word: &'w str, source: &'w KeyboardLayout) -> Self { NativeSlips { word, source, weight: None, any: None } }

    /// A word of four letters or more may still grow, and so may a native word with a slip
    /// in it: пукт has the keys of gern and starts пути. Three letters are next to the start
    /// of too many words for that, and a word with a mark after it is finished.
    fn slip_weight(&mut self, result: &Suggestion, suffix: &str, detector: &Detector) -> f64 {
        if let Some(weight) = self.weight { return weight; }
        let value = if count(self.word) >= 4 && suffix.is_empty() { detector.native_prefix_slip_weight(self.word, self.source) }
            else { detector.native_slip_weight(self.word, self.source, &result.replacement, 2) };
        self.weight = Some(value);
        value
    }

    /// `complete`: typing stopped, so the word is judged like a finished one.
    fn outweigh(&mut self, result: &Suggestion, exact: bool, complete: bool, detector: &Detector) -> bool {
        // A symbol at the end that the other layout turns into a letter is no suffix of a native word.
        let suffix = core_and_suffix(self.word).1;
        if !(suffix.is_empty() || result.replacement.ends_with(suffix)) { return false; }
        if exact {
            // The user's own word is what they meant; capitals are typed on purpose.
            let letters = letters(self.word);
            if result.score >= EXCEPTION_SCORE || (count(&letters) > 1 && letters == letters.to_uppercase()) { return false; }
        }
        // The two Cyrillic layouts share most keys: while the word may still grow, a native
        // word one slip away leaves it alone, and its end decides.
        if self.source.is_cyrillic() == result.target.is_cyrillic() {
            if !exact { return false; }
            let (word, source) = (self.word, self.source);
            return *self.any.get_or_insert_with(|| detector.native_slip_weight(word, source, &result.replacement, 4) > 0.0);
        }
        let slip = self.slip_weight(result, suffix, detector);
        if slip <= 0.0 { return false; }
        // Typing stopped on a short word: it is a finished one.
        if count(self.word) < 4 { return detector.layout_frequency(result) * spelling::LAYOUT_OVER_SLIP < slip; }
        // A rare word is as often the start of a misspelt native one (abitr… for arbitrary
        // has the keys of фишек): its end decides, or a pause.
        if exact && !complete && result.score < common_word_score() { return true; }
        // For the start of a word, the likeliest word that begins so stands for the layout.
        let frequency = if exact { detector.layout_frequency(result) } else {
            detector.best_rank_starting_with(&canonical(&result.replacement.to_lowercase()), &result.target.languages, true)
                .map_or(0.0, |r| 1.0 / r as f64)
        };
        frequency * spelling::LAYOUT_OVER_SLIP_WHILE_TYPING < slip
    }
}

fn letters_of(s: &str) -> String { letters(s) }

fn prefix_start(prefix: &str, words: &[&str]) -> usize {
    words.partition_point(|w| *w < prefix)
}
