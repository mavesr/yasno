//! Port of Sources/SwitchCore/SentenceLanguage.swift.
//!
//! Russian typed on the Ukrainian layout, and Ukrainian on the Russian one, is mostly made of
//! words both layouts spell alike (привет, как, где) and of words that are something else in the
//! other language (ты → ти, мы → ми, и → і). No word alone says that the layout is wrong; the
//! sentence does. Its words are weighed together, as each layout reads their keys.

use crate::chars::{count, drop_last, is_letter, is_newline, is_number, is_whitespace, suffix};
use crate::detector::{everyday_word_score, Detector, Lead, Query, Suggestion};
use crate::language::Language;
use crate::layout::KeyboardLayout;
use crate::policy::CorrectionRequest;
use crate::word_text::{canonical, core_and_suffix, is_apostrophe, is_orthographic_word};

/// The sentence evidence that switches the layout, in natural logarithms of the odds.
const SENTENCE_SWITCH: f64 = 5.0;
/// The same once a word alone was found to belong to the other layout: enough to read the
/// words before it the same way.
const SENTENCE_LEAD: f64 = -1.0;
/// What the words before must say at least for a word to be changed because of them.
const SENTENCE_HINT: f64 = 1.0;
/// What one word may add: a sentence is not settled by a single unusual one.
const WORD_LIMIT: f64 = 6.0;
/// What all the sentences before this one may add: below `SENTENCE_SWITCH`.
const EARLIER_LIMIT: f64 = 3.0;
/// A word the frequency list lacks and the spelling service knows, and one nobody knows.
const FORM_WEIGHT: f64 = -12.0;
const UNKNOWN_WEIGHT: f64 = -16.0;
/// One of the three thousand most common words.
const EVERYDAY_WEIGHT: f64 = -8.0;
/// How far back the sentence is read, and how many of its words one edit corrects.
const SENTENCE_WORDS: usize = 10;
const LEAD_WORDS: usize = 8;
/// The edit presses Backspace for every character of it.
const LEAD_LENGTH: usize = 48;

fn capped(odds: f64) -> f64 { odds.clamp(-WORD_LIMIT, WORD_LIMIT) }
fn ends_sentence(word: &str) -> bool { word.ends_with(['.', '!', '?']) }

/// Letters, and a comma after them. Applications turn other signs into something else (:) into a
/// picture, -- into a dash), and a word erased by count must still be what was typed.
fn is_plain(word: &str) -> bool {
    let core = word.strip_suffix([',', ';', ':']).unwrap_or(word);
    !core.is_empty() && core.chars().all(|c| is_letter(c) || is_number(c) || is_apostrophe(c))
}

struct Reading<'w> { core: &'w str, other: String, suffix: &'w str }

impl Detector {
    /// The other Cyrillic layout; None unless exactly one is enabled.
    pub(crate) fn counterpart<'a>(source: &KeyboardLayout, layouts: &[&'a KeyboardLayout]) -> Option<&'a KeyboardLayout> {
        if !source.is_cyrillic() { return None; }
        let mut others = layouts.iter().copied().filter(|l| l.id != source.id && l.is_cyrillic() && l.languages != source.languages);
        let first = others.next()?;
        others.next().is_none().then_some(first)
    }

    fn weight(&self, core: &str, languages: &[Language]) -> f64 {
        if let Some(rank) = self.rank(core, languages) { return -f64::from(rank).ln(); }
        if count(core) > 1 && self.knows_form(core, languages) { FORM_WEIGHT } else { UNKNOWN_WEIGHT }
    }

    /// The word as the other layout reads its keys; punctuation after it stays as typed.
    fn reading<'w>(word: &'w str, source: &KeyboardLayout, target: &KeyboardLayout) -> Option<Reading<'w>> {
        let (core, suffix) = core_and_suffix(word);
        if !core.chars().any(is_letter) || core.chars().any(is_number) { return None; }
        let other = source.convert(core, target)?;
        (is_orthographic_word(&other) || other == core).then_some(Reading { core, other, suffix })
    }

    /// What the words before the one being judged say: positive when their keys make better sense
    /// in `target`. `context` is everything before it and ends in `run`, the text typed there on
    /// the same layout with nothing in between; the rest was in the field and is right as it stands.
    fn evidence(&self, run: &str, context: &str, source: &KeyboardLayout, target: &KeyboardLayout) -> f64 {
        // Another line, or after a Tab another field, is another text.
        let line = context.rsplit(|c| c == '\t' || is_newline(c)).next().unwrap_or("");
        let run = suffix(run, count(line));
        let earlier = drop_last(line, count(run));
        let words: Vec<(&str, bool)> = earlier.split(is_whitespace).map(|w| (w, false))
            .chain(run.split(is_whitespace).map(|w| (w, true))).filter(|(w, _)| !w.is_empty()).collect();
        // The sentences before this one: they may be in the other language, and never decide alone.
        let (mut sentence, mut others, mut ended) = (0.0, 0.0, false);
        for &(word, typed) in words.iter().rev().take(SENTENCE_WORDS) {
            if ends_sentence(word) { ended = true; }
            let Some(read) = Self::reading(word, source, target) else { continue };
            let odds = capped(self.weight(if typed { &read.other } else { read.core }, &target.languages)
                - self.weight(read.core, &source.languages));
            if ended { others += odds } else { sentence += odds }
        }
        sentence + (others / 2.0f64).clamp(-EARLIER_LIMIT, EARLIER_LIMIT)
    }

    /// Judges a word by its sentence. `own` is what the word alone gave: another layout, a
    /// spelling fix, or nothing.
    pub(crate) fn sentence_correction<'a>(&self, r: &CorrectionRequest<'a>, context: &str, own: Option<Suggestion<'a>>)
                                          -> Option<Suggestion<'a>> {
        let source = r.source;
        let Some(target) = Self::counterpart(source, &r.layouts) else { return own };
        let run = if context.ends_with(&r.run) { r.run.as_str() } else { "" };
        let to_target = own.as_ref().is_some_and(|o| o.target.id == target.id);
        if r.while_typing {
            // An unfinished word is not weighed; one that switched has said what it is.
            if !to_target || self.evidence(run, context, source, target) + WORD_LIMIT < SENTENCE_LEAD { return own; }
            return own.map(|o| self.with_lead(o, run, r));
        }
        let Some(current) = Self::reading(&r.text, source, target) else { return own };
        let native = self.weight(current.core, &source.languages);
        let other = self.weight(&current.other, &target.languages);
        let before = self.evidence(run, context, source, target);
        let total = before + capped(other - native);
        if to_target {
            // A name the typed language lacks stays in a sentence of that language; этот and если
            // are no names, whatever the words before them look like.
            if before <= -SENTENCE_SWITCH && total < SENTENCE_SWITCH && other < EVERYDAY_WEIGHT { return None; }
            return if total >= SENTENCE_LEAD { own.map(|o| self.with_lead(o, run, r)) } else { own };
        }
        // A word only the typed layout knows stays: a name, or a quoted word.
        if total < SENTENCE_SWITCH || (other <= UNKNOWN_WEIGHT && native > UNKNOWN_WEIGHT) { return own; }
        // Ру is He before it is a Ukrainian ру: only the words before it can say otherwise.
        if (other <= UNKNOWN_WEIGHT || before < SENTENCE_SWITCH) && own.as_ref().is_some_and(|o| !o.target.is_cyrillic()) { return own; }
        // Alone a rarer word may as well be a slip in the typed language: ид is из rather than ід.
        if current.other != current.core && before < SENTENCE_HINT && other < EVERYDAY_WEIGHT { return own; }
        let mut text = current.other;
        if other <= UNKNOWN_WEIGHT && r.correct_spelling {
            let q = Query { ignored: &r.ignored, preferred: Some(&target.id), context };
            if let Some(fixed) = self.suggest_spelling(&text, target, &[target], q) { text = fixed.replacement; }
        }
        Some(self.with_lead(Suggestion { original: r.text.clone(), replacement: text + current.suffix, target,
                                         score: everyday_word_score(), lead: None }, run, r))
    }

    /// The words of this sentence typed before it on the same layout are read the same way:
    /// «ти де» stayed as typed until «где» told the language, and becomes «ты где».
    fn with_lead<'a>(&self, suggestion: Suggestion<'a>, run: &str, r: &CorrectionRequest) -> Suggestion<'a> {
        let mut pieces: Vec<(String, String)> = Vec::new();
        let mut rest = run;
        let mut length = 0;
        while !rest.is_empty() && pieces.len() < LEAD_WORDS {
            let body = rest.trim_end_matches(' ');
            let gap = &rest[body.len()..];
            let start = body.char_indices().rev().take_while(|&(_, c)| !is_whitespace(c)).last().map_or(body.len(), |(i, _)| i);
            let word = &body[start..];
            length += count(word) + gap.len();
            if gap.is_empty() || !is_plain(word) || length > LEAD_LENGTH { break; }
            pieces.insert(0, (format!("{word}{gap}"), self.read(word, r, suggestion.target) + gap));
            rest = &body[..start];
        }
        let Some(first) = pieces.iter().position(|(typed, read)| typed != read) else { return suggestion };
        let (typed, read) = pieces.drain(first..).unzip::<String, String, Vec<_>, Vec<_>>();
        Suggestion { lead: Some(Lead { typed: typed.concat(), read: read.concat() }), ..suggestion }
    }

    fn read(&self, word: &str, r: &CorrectionRequest, target: &KeyboardLayout) -> String {
        match Self::reading(word, r.source, target) {
            Some(read) if read.other != read.core && !r.ignored.contains(&canonical(&read.core.to_lowercase()))
                && (self.weight(&read.other, &target.languages) > UNKNOWN_WEIGHT
                    || self.weight(read.core, &r.source.languages) <= UNKNOWN_WEIGHT) => read.other + read.suffix,
            _ => word.to_string(),
        }
    }
}
