import Foundation

/// Russian typed on the Ukrainian layout, and Ukrainian on the Russian one, is mostly made of
/// words both layouts spell alike (привет, как, где) and of words that are something else in the
/// other language (ты → ти, мы → ми, и → і). No word alone says that the layout is wrong; the
/// sentence does. Its words are weighed together, as each layout reads their keys.
extension Detector {
    /// The sentence evidence that switches the layout, in natural logarithms of the odds.
    static let sentenceSwitch = 5.0
    /// The same once a word alone was found to belong to the other layout: enough to read the
    /// words before it the same way.
    static let sentenceLead = -1.0
    /// What the words before must say at least for a word to be changed because of them.
    private static let sentenceHint = 1.0
    /// What one word may add: a sentence is not settled by a single unusual one.
    private static let wordLimit = 6.0
    /// What all the sentences before this one may add: below `sentenceSwitch`.
    private static let earlierLimit = 3.0
    /// A word the frequency list lacks and the spelling service knows, and one nobody knows.
    private static let formWeight = -12.0, unknownWeight = -16.0

    /// One of the three thousand most common words.
    private static let everydayWeight = -8.0

    /// How far back the sentence is read, and how many of its words one edit corrects.
    private static let sentenceWords = 10, leadWords = 8
    /// Where the text cannot be read the edit presses a key for every character of it.
    private static let leadLength = 48

    /// The other Cyrillic layout; nil unless exactly one is enabled.
    func counterpart(of source: KeyboardLayout, layouts: [KeyboardLayout]) -> KeyboardLayout? {
        guard Self.isCyrillic(source) else { return nil }
        let others = layouts.filter { $0.id != source.id && Self.isCyrillic($0) && $0.languages != source.languages }
        return others.count == 1 ? others[0] : nil
    }

    private func weight(_ core: String, languages: [Language]) -> Double {
        if let rank = rank(core, languages: languages) { return -log(Double(rank)) }
        return core.count > 1 && knowsForm(core, languages: languages) ? Self.formWeight : Self.unknownWeight
    }

    /// The word as the other layout reads its keys; punctuation after it stays as typed.
    private func reading(of word: String, source: KeyboardLayout, target: KeyboardLayout) -> (core: String, other: String, suffix: String)? {
        let (core, suffix) = WordText.coreAndSuffix(word)
        guard !core.isEmpty, core.contains(where: \.isLetter), !core.contains(where: \.isNumber),
              let other = source.convert(core, to: target), WordText.isOrthographicWord(other) || other == core else { return nil }
        return (core, other, suffix)
    }

    /// What the words before the one being judged say: positive when their keys make better sense
    /// in `target`. `context` is everything before it and ends in `run`, the text typed there on
    /// the same layout with nothing in between; the rest was in the field and is right as it stands.
    private func evidence(run: String, context: String, source: KeyboardLayout, target: KeyboardLayout) -> Double {
        // Another line, or after a Tab another field, is another text.
        let line = context.reversed().prefix { $0 != "\t" && !$0.isNewline }.count
        let run = run.suffix(line), before = context.suffix(line).dropLast(run.count)
        let typed = run.split(whereSeparator: \.isWhitespace), earlier = before.split(whereSeparator: \.isWhitespace)
        let words = earlier.map { ($0, false) } + typed.map { ($0, true) }
        // The sentences before this one: they may be in the other language, and never decide alone.
        var sentence = 0.0, others = 0.0, ended = false
        for (word, typed) in words.suffix(Self.sentenceWords).reversed() {
            if word.last.map({ ".!?".contains($0) }) == true { ended = true }
            guard let read = reading(of: String(word), source: source, target: target) else { continue }
            let odds = weight(typed ? read.other : read.core, languages: target.languages) - weight(read.core, languages: source.languages)
            let capped = min(max(odds, -Self.wordLimit), Self.wordLimit)
            if ended { others += capped } else { sentence += capped }
        }
        return sentence + min(max(others / 2, -Self.earlierLimit), Self.earlierLimit)
    }

    /// Judges a word by its sentence. `own` is what the word alone gave: another layout, a
    /// spelling fix, or nothing.
    func sentenceCorrection(_ request: CorrectionRequest, context: String, own: Suggestion?) -> Suggestion? {
        let source = request.source
        guard let target = counterpart(of: source, layouts: request.layouts) else { return own }
        let run = context.hasSuffix(request.run) ? request.run : ""
        if request.whileTyping {
            // An unfinished word is not weighed; one that switched has said what it is.
            guard let own, own.target.id == target.id,
                  evidence(run: run, context: context, source: source, target: target) + Self.wordLimit >= Self.sentenceLead else { return own }
            return withLead(own, run: run, request: request)
        }
        guard let current = reading(of: request.text, source: source, target: target) else { return own }
        let native = weight(current.core, languages: source.languages), other = weight(current.other, languages: target.languages)
        let before = evidence(run: run, context: context, source: source, target: target)
        let total = before + min(max(other - native, -Self.wordLimit), Self.wordLimit)
        if let own, own.target.id == target.id {
            // A name the typed language lacks stays in a sentence of that language; этот and если
            // are no names, whatever the words before them look like.
            if before <= -Self.sentenceSwitch, total < Self.sentenceSwitch, other < Self.everydayWeight { return nil }
            return total >= Self.sentenceLead ? withLead(own, run: run, request: request) : own
        }
        // A word only the typed layout knows stays: a name, or a quoted word.
        guard total >= Self.sentenceSwitch, other > Self.unknownWeight || native <= Self.unknownWeight else { return own }
        // Ру is He before it is a Ukrainian ру: only the words before it can say otherwise.
        if let own, !Self.isCyrillic(own.target), other <= Self.unknownWeight || before < Self.sentenceSwitch { return own }
        // Alone a rarer word may as well be a slip in the typed language: ид is из rather than ід.
        if current.other != current.core, before < Self.sentenceHint, other < Self.everydayWeight { return own }
        var text = current.other
        if other <= Self.unknownWeight, request.correctSpelling,
           let fixed = suggestSpelling(text, source: target, layouts: [target], ignored: request.ignored,
                                       preferredTargetID: target.id, context: context) { text = fixed.replacement }
        return withLead(Suggestion(original: request.text, replacement: text + current.suffix, target: target,
                                   score: Self.everydayWordScore), run: run, request: request)
    }

    /// The words of this sentence typed before it on the same layout are read the same way:
    /// «ти де» stayed as typed until «где» told the language, and becomes «ты где».
    private func withLead(_ suggestion: Suggestion, run: String, request: CorrectionRequest) -> Suggestion {
        var pieces: [(typed: String, read: String)] = []
        var rest = Substring(run)
        while !rest.isEmpty, pieces.count < Self.leadWords {
            let gap = rest.reversed().prefix(while: { $0 == " " }).count
            let body = rest.dropLast(gap)
            let word = String(body.suffix(body.reversed().prefix(while: { !$0.isWhitespace }).count))
            guard gap > 0, Self.isPlain(word),
                  run.count - rest.count + word.count + gap <= Self.leadLength else { break }
            let space = String(repeating: " ", count: gap)
            pieces.insert((word + space, read(word, request: request, target: suggestion.target) + space), at: 0)
            rest = body.dropLast(word.count)
        }
        guard let first = pieces.firstIndex(where: { $0.typed != $0.read }) else { return suggestion }
        var result = suggestion
        result.lead = pieces[first...].map(\.typed).joined()
        result.leadReplacement = pieces[first...].map(\.read).joined()
        return result
    }

    /// Letters, and a comma after them. Applications turn other signs into something else (:) into a
    /// picture, -- into a dash), and a word erased by count must still be what was typed.
    private static func isPlain(_ word: String) -> Bool {
        let core = word.last.map { ",;:".contains($0) } == true ? word.dropLast() : word[...]
        return !core.isEmpty && core.allSatisfy { $0.isLetter || $0.isNumber || WordText.apostrophes.contains($0) }
    }

    private func read(_ word: String, request: CorrectionRequest, target: KeyboardLayout) -> String {
        guard let read = reading(of: word, source: request.source, target: target), read.other != read.core,
              !request.ignored.contains(WordText.canonical(read.core.lowercased())),
              weight(read.other, languages: target.languages) > Self.unknownWeight
                || weight(read.core, languages: request.source.languages) <= Self.unknownWeight else { return word }
        return read.other + read.suffix
    }
}
