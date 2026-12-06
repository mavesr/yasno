import Foundation

extension Detector {
    /// Spelling is deliberately a completed-word operation. It never sees prefixes
    /// through suggestWhileTyping and can be disabled independently of layout repair.
    public func suggestCompleted(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                 ignored: Set<String> = [], preferredTargetID: String? = nil,
                                 context: String = "", correctSpelling: Bool = false) -> Suggestion? {
        if let layout = suggest(word, source: source, layouts: layouts, ignored: ignored,
                                preferredTargetID: preferredTargetID, context: context) {
            // The user's own word is what they meant.
            guard correctSpelling, layout.score < Self.exceptionScore else { return layout }
            // Capitals are typed on purpose and never respelled: ТАЕ is NFT, not a slip in ТАК.
            let letters = word.filter(\.isLetter)
            if letters.count > 1, letters == letters.uppercased() { return layout }
            // The two Cyrillic layouts share most keys, and three letters typed in the other
            // one are next to many words here: єто is это, whatever хто is.
            let crossScript = Self.isCyrillic(source) != Self.isCyrillic(layout.target)
            let slip = nativeSlipWeight(word, source: source, replacement: layout.replacement, shortest: crossScript ? 2 : 4)
            guard slip > 0 else { return layout }
            // The text is a word of another layout and one slip away from a native word.
            // The sentence so far decides, then the layout the user chose last.
            let contextual = contextPreference(context, targets: [source, layout.target])
            if contextual == layout.target.id || (contextual == nil && preferredTargetID == layout.target.id) { return layout }
            let native = { self.suggestSpelling(word, source: source, layouts: [source], ignored: ignored,
                                                preferredTargetID: source.id, context: context) }
            // An address or a file name is a pattern, not a word with a frequency: a bare
            // name.tld next to a native word (олюди: люди, not jk.ls) is the slip.
            if layout.score >= Self.patternScore {
                return Self.isExplicitAddress(layout.replacement) || FileName.recognizes(layout.replacement) ? layout : native()
            }
            // The likelier reading wins. Cyrillic text that spells a common Latin word (рфму:
            // have) is that word, whatever rare word is one letter away (раму); a rare Latin
            // word next to a common native one is a slip (ссем: всем, not cctv). The
            // remembered layout is always a Cyrillic one, so it cannot speak for a Latin word.
            // A listed Latin term is written inside a Cyrillic sentence as readily as at its
            // start (скинь мне pdf); other Latin words less so, and a Cyrillic word inside a
            // Latin sentence is rare.
            var inSentence = !Self.isCyrillic(source) ? 1
                : (isAuthored(layout) ? Self.layoutOverSlip : Self.layoutOverSlipInSentence)
            if !crossScript {
                // Russian typed on the Ukrainian layout looks almost right (спасібо, билі, єтот)
                // and is weighed the same way. Inside a sentence of the typed language a word of
                // the other one is rare, and a word both spell alike belongs to the sentence:
                // люді there is люди with a slip.
                if contextual == source.id, isListed(layout, languages: source.languages) { return native() }
                inSentence = Self.otherCyrillicOverSlipInSentence
            }
            let weight = layoutFrequency(layout) * (contextual == source.id ? inSentence : Self.layoutOverSlip)
            if weight >= slip { return layout }
            // Outside a sentence of the typed language a close call is left as typed:
            // respelling a word that was meant for the other layout is worse than leaving a slip.
            return contextual == source.id || slip >= weight * Self.slipOverLayoutToRespell ? native() : nil
        }
        guard correctSpelling else { return nil }
        return suggestSpelling(word, source: source, layouts: layouts, ignored: ignored,
                               preferredTargetID: preferredTargetID, context: context)
    }

    /// How much likelier a word typed in the wrong layout is than one particular slip in a
    /// word of the same frequency: a slip is one of some fifty a word can suffer. Inside a
    /// sentence of the typed language the wrong layout is less likely.
    static let layoutOverSlip = 20.0
    static let layoutOverSlipInSentence = 4.0
    /// The same for a word of the other Cyrillic layout inside a sentence that is clearly in
    /// the language of the typed one: there нічего is нічого far more often than ничего.
    static let otherCyrillicOverSlipInSentence = 0.02
    /// While the word is typed it may still grow in many ways, and switching a native word in
    /// the middle is worse than waiting for its end: only a clear case switches early.
    static let layoutOverSlipWhileTyping = 0.2
    /// How much likelier than the other layout's word the slip must be to be corrected.
    static let slipOverLayoutToRespell = 5.0

    /// The relative frequency of the word a layout suggestion stands for (Zipf: 1/rank).
    static func frequency(of suggestion: Suggestion) -> Double { pow(10, suggestion.score) / 50_001 }

    /// The same for a finished word. One the frequency list lacks, which only the spelling
    /// service knows or the compound rule accepts, is rarer than any listed word: celps is
    /// cells with a slip, not судзи.
    func layoutFrequency(_ suggestion: Suggestion) -> Double {
        suggestion.score < Self.termScore && !isListed(suggestion) ? 1e-6 : Self.frequency(of: suggestion)
    }

    /// The likeliest native word one slip away from `word`, as its frequency times the
    /// likelihood of that slip; 0 when there is none. Two or three letters are next to
    /// too many words (вты to ты, вы, втык) to count a key from across the keyboard:
    /// there only a neighbouring key, a doubled, dropped or swapped letter is a slip.
    func nativeSlipWeight(_ word: String, source: KeyboardLayout, replacement: String, shortest: Int = 2) -> Double {
        guard let core = slipCore(word, source: source, replacement: replacement, shortest: shortest) else { return 0 }
        let floor = core.count < 4 ? Self.naturalSlip : 0
        var best = 0.0
        visitSpellingNeighbors(core, languages: source.languages) { text, rank in
            let slip = Self.slipLikelihood(typed: core, intended: text, layout: source)
            if slip >= floor { best = max(best, slip / Double(rank)) }
            return false
        }
        return best
    }

    /// The typed word, ready for a neighbour search, when it can be a slip in a native word.
    private func slipCore(_ word: String, source: KeyboardLayout, replacement: String, shortest: Int) -> String? {
        let (core, suffix) = WordText.coreAndSuffix(word)
        // A symbol at the end may encode a letter, e.g. lzre. → дякую.
        // It is a literal suffix only when the layout result preserves it too.
        guard suffix.isEmpty || replacement.hasSuffix(suffix) else { return nil }
        guard (shortest...32).contains(core.count), WordText.isOrthographicWord(core),
              rank(core, languages: source.languages) == nil else { return nil }
        return WordText.canonical(core.lowercased())
    }

    public func maySuggestCompleted(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                    ignored: Set<String> = [], correctSpelling: Bool = false) -> Bool {
        if maySuggest(word, source: source, layouts: layouts, ignored: ignored) { return true }
        guard correctSpelling else { return false }
        return spellingSuggestion(word, source: source, layouts: layouts, ignored: ignored,
                                  allowUnresolvedPreference: true) != nil
    }

    public func suggestSpelling(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                ignored: Set<String> = [], preferredTargetID: String? = nil,
                                context: String = "") -> Suggestion? {
        spellingSuggestion(word, source: source, layouts: layouts, ignored: ignored,
                           preferredTargetID: preferredTargetID, context: context)
    }

    private func spellingSuggestion(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                    ignored: Set<String> = [], preferredTargetID: String? = nil,
                                    context: String = "", allowUnresolvedPreference: Bool = false) -> Suggestion? {
        guard !ignored.contains(word.lowercased()), word.count <= 40 else { return nil }
        let (rawCore, suffix) = WordText.coreAndSuffix(word)
        // An exception stays one when punctuation follows it.
        guard !ignored.contains(rawCore.lowercased()) else { return nil }
        let core = WordText.canonical(rawCore)
        let letters = core.filter(\.isLetter)
        guard (3...32).contains(core.count), !letters.isEmpty,
              core.allSatisfy({ $0.isLetter || ",.;:'[]\\`".contains($0) }),
              letters != letters.uppercased(), !letters.dropFirst().contains(where: \.isUppercase),
              !WebAddress.recognizes(word), !FileName.recognizes(rawCore) else { return nil }
        // Frequency corpora contain a few well-known misspellings. These authored
        // exceptions are distinct from valid-word confusions such as form/from.
        if let correction = Self.commonMisspellings[core.lowercased()],
           rank(correction, languages: source.languages) != nil,
           !ignored.contains(correction) {
            let text = core.first?.isUppercase == true ? correction.prefix(1).uppercased() + correction.dropFirst() : correction
            return Suggestion(original: word, replacement: text + suffix, target: source, score: 1)
        }
        guard rank(core, languages: source.languages) == nil else { return nil }
        // The apostrophe of a contraction is left out more often than any letter is mistyped.
        if let whole = contraction(for: core, languages: source.languages), !ignored.contains(whole) {
            let text = whole.hasPrefix("i'") || core.first?.isUppercase == true ? whole.prefix(1).uppercased() + whole.dropFirst() : whole
            return Suggestion(original: word, replacement: text + suffix, target: source, score: 1)
        }
        // Valid text is never respelled: a form the frequency list lacks (песках, українці)
        // or a word of another language typed with this alphabet (должна, будешь on the
        // Ukrainian layout).
        let sourceCyrillic = source.languages.contains { $0 == .russian || $0 == .ukrainian }
        let sameAlphabet = layouts.filter {
            $0.languages.contains { $0 == .russian || $0 == .ukrainian } == sourceCyrillic
        }.flatMap(\.languages) + source.languages
        guard rank(core, languages: sameAlphabet) == nil else { return nil }
        struct Candidate {
            let text: String
            let target: KeyboardLayout
            let rank: Int
            /// The typed text as the target layout renders it, as typed and ready to compare.
            let rendered: String
            let typed: String
            let prior: Double
            var slip: Double { Detector.slipLikelihood(typed: typed, intended: text, layout: target) }
            /// Frequency (Zipf: 1/rank) times how likely this slip is on the keyboard. A slip
            /// in a word typed in the wrong layout needs both mistakes at once.
            var weight: Double { slip / Double(rank) * prior }
        }
        var candidates: [Candidate] = []
        for target in layouts {
            // Preserve the source alphabet first. Do not reinterpret ordinary Cyrillic
            // spelling mistakes as the other Cyrillic language without direct evidence.
            let targetCyrillic = target.languages.contains { $0 == .russian || $0 == .ukrainian }
            if target.id != source.id && sourceCyrillic == targetCyrillic { continue }
            // Ukrainian words and English contractions have an apostrophe inside.
            guard let rendered = target.id == source.id ? core : source.convert(core, to: target),
                  (rendered.allSatisfy(\.isLetter) || (target.languages.contains(where: { $0 == .ukrainian || $0 == .english })
                                                        && WordText.isOrthographicWord(rendered))),
                  rank(rendered, languages: target.languages) == nil else { continue }
            let neighbors = spellingNeighbors(WordText.canonical(rendered.lowercased()), languages: target.languages)
            // A valid word in another alphabet is a layout question, not a typo.
            if neighbors.isEmpty || (target.id != source.id && knowsForm(rendered, languages: target.languages)) { continue }
            let prior = sourceCyrillic == targetCyrillic ? 1
                : wrongLayoutPrior(source: source, target: target, context: context)
            if prior == 0 { continue }
            let typed = WordText.canonical(rendered.lowercased())
            for (text, frequency) in neighbors {
                // Two mistakes at once in a short word take a natural slip: рчеез has the keys
                // of hxttp, which is not http with an x from across the keyboard. Short text
                // is one key away from many words; seven letters and more are next to one.
                if sourceCyrillic != targetCyrillic, core.count < Self.longWord,
                   Self.slipLikelihood(typed: typed, intended: text, layout: target) < Self.naturalSlip { continue }
                candidates.append(Candidate(text: text, target: target, rank: frequency, rendered: rendered, typed: typed, prior: prior))
            }
        }
        // Merge identical RU/UK output for probability comparison, retaining the chosen
        // layout only when context / explicit preference can resolve that ambiguity.
        candidates.sort { $0.rank == $1.rank ? ($0.text, $0.target.id) < ($1.text, $1.target.id) : $0.rank < $1.rank }
        // Most long Russian and Ukrainian words a slip lands near are inflections the 50k
        // list lacks (Вселенной, коробкой). The spelling service knows them: accept its
        // guess when it is the only one, one natural slip away, and the word is lowercase
        // (capitals are names: Балеевой, Анатолій). German is left out: the service
        // flags every lowercase noun there.
        if candidates.isEmpty, sourceCyrillic, core.count >= 6, core.first?.isUppercase != true,
           !knowsForm(rawCore, languages: sameAlphabet) {
            let typed = WordText.canonical(rawCore.lowercased())
            let guesses = Set(source.languages.flatMap { SystemLexicon.shared.oneEditGuesses(rawCore, language: $0) })
            // A doubled letter is left alone here: loanwords the service lacks keep theirs
            // (голливудском), so dropping one is a guess the scenario runs showed often wrong.
            if guesses.count == 1, let guess = guesses.first, !ignored.contains(guess),
               !Self.dropsDoubledLetter(typed: typed, intended: guess),
               Self.slipLikelihood(typed: typed, intended: guess, layout: source) >= 0.5 {
                let style = rawCore.first(where: { WordText.apostrophes.contains($0) }).map(String.init) ?? source.apostropheGlyph
                return Suggestion(original: word, replacement: guess.replacingOccurrences(of: "'", with: style) + suffix,
                                  target: source, score: 0.2)
            }
        }
        guard let best = candidates.first,
              !knowsForm(rawCore, languages: sameAlphabet) else { return nil }
        // Frequency is not proof of intent: even a rare alternative can be the
        // intended inflection. Another candidate means abstention unless the best one
        // is far likelier (much more frequent and an equally or more natural slip).
        // The same word spelled the RU and the UK way (компьютер / комп'ютер) is a
        // language choice: it needs the sentence so far to be in the winner's language.
        // A capitalized word may be a name (Danek), so it needs a wider margin.
        if let rival = candidates.filter({ $0.text != best.text }).max(by: { $0.weight < $1.weight }) {
            let leader = candidates.filter { $0.text != rival.text }.max(by: { $0.weight < $1.weight }) ?? best
            let margin = Self.ambiguityMargin * (core.first?.isUppercase == true ? 3 : 1)
            guard leader.text == best.text, leader.weight >= margin * rival.weight else { return nil }
            let counterparts = candidates.filter {
                $0.target.id != best.target.id && Self.areCognates($0.text, best.text)
            }
            if !counterparts.isEmpty {
                guard contextPreference(context, targets: [best.target] + counterparts.map(\.target)) == best.target.id else { return nil }
            }
        }
        // Three letters are as often an abbreviation no list has (ttf, rft): a slip is read
        // into them in another layout only when the sentence so far is in its language.
        // Without that its word still stands against a native slip: выф is вы as likely as das.
        if best.target.id != source.id, core.count < 4,
           contextPreference(context, targets: [source, best.target]) != best.target.id { return nil }
        // A rarer word (приобррел → приобрел) needs the spelling service to agree that it
        // is the only close word, in the layout it was typed in or in the other one
        // (rjveyhbcnbd → комуністів). Scenario runs showed that vetoing on the service's
        // rare suggestions, or letting it propose words beyond the narrow case above, costs
        // more than it gains.
        if best.rank > 20_000 {
            guard best.rank <= 50_000, core.count >= 6,
                  best.target.languages.contains(where: {
                      SystemLexicon.shared.oneEditGuesses(best.target.id == source.id ? rawCore : best.rendered, language: $0) == [best.text]
                  }) else { return nil }
        }
        // A capital inside a sentence marks a name (Shaikh, Балеевой), except for German
        // nouns, which are capitalized everywhere. The Latin layouts write English as well,
        // so a word English also has (Nirmal → Normal, Agence → Agency) needs a German sentence.
        if core.first?.isUppercase == true, Self.isInsideSentence(context),
           !(best.target.languages.contains(.german) && rank(best.text, languages: [.german]) != nil
             && (rank(best.text, languages: [.english]) == nil || leansGerman(context))) { return nil }
        let identical = candidates.filter { $0.text == best.text }
        let contextual = spellingContextPreference(context, candidates: identical.map(\.target)) ?? preferredTargetID
        let chosen: Candidate
        if let preferred = identical.first(where: { $0.target.id == contextual }) { chosen = preferred }
        else if allowUnresolvedPreference || Set(identical.map { $0.target.id }).count == 1 { chosen = best }
        else { return nil }
        let style = rawCore.first(where: { WordText.apostrophes.contains($0) }).map(String.init) ?? chosen.target.apostropheGlyph
        let styled = chosen.text.replacingOccurrences(of: "'", with: style)
        let output = core.first?.isUppercase == true ? styled.prefix(1).uppercased() + styled.dropFirst() : styled
        guard !ignored.contains(output.lowercased()), !ignored.contains(WordText.canonical(output.lowercased())) else { return nil }
        return Suggestion(original: word, replacement: output + suffix, target: chosen.target,
                          score: log10(50_001 / Double(chosen.rank)))
    }

    /// How much rarer a word with a slip typed in the wrong layout is than one typed in the
    /// right one. A sentence starts in the wrong layout far more often than it goes on in
    /// it. Inside a sentence of the typed language a slip is a native one, or a word the
    /// list lacks: рупр there is рупор, not "heh" with a neighbouring key.
    func wrongLayoutPrior(source: KeyboardLayout, target: KeyboardLayout, context: String) -> Double {
        guard Self.isInsideSentence(context) else { return 0.2 }
        switch contextPreference(context, targets: [source, target]) {
        case source.id: return 0
        case target.id: return 1
        default: return 0.05
        }
    }

    /// The contraction that `word` is without its apostrophe (dont, youre, thats), when
    /// exactly one place for the apostrophe gives a common one.
    private func contraction(for word: String, languages: [Language]) -> String? {
        guard languages.contains(.english), (3...10).contains(word.count), word.allSatisfy(\.isLetter) else { return nil }
        let letters = Array(word.lowercased())
        var found: String?
        for index in 1..<letters.count {
            let candidate = String(letters[..<index]) + "'" + String(letters[index...])
            guard let rank = rankLowercased(candidate, languages: [.english]), rank <= 20_000 else { continue }
            if found != nil { return nil }
            found = candidate
        }
        return found
    }

    /// The last words of the sentence are clearly more German than English.
    func leansGerman(_ context: String) -> Bool {
        let sentence = context.reversed().prefix(while: { !".!?\n".contains($0) }).reversed()
        var score = 0
        for raw in String(sentence).split(whereSeparator: \.isWhitespace).suffix(6) {
            let word = String(raw).trimmingCharacters(in: .punctuationCharacters)
            let german = rank(word, languages: [.german]), english = rank(word, languages: [.english])
            if let german, english.map({ german * 4 < $0 }) ?? true { score += 1 }
            if let english, german.map({ english * 4 < $0 }) ?? true { score -= 1 }
        }
        return score > 0
    }

    /// From this length on a word typed in the wrong layout may also have a key from across
    /// the keyboard in it. Chosen on the scenario suite.
    static let longWord = 7

    /// The least likely slip that comes naturally: a neighbouring key, a swap, a doubled or
    /// a missed letter. A key from across the keyboard is below it.
    static let naturalSlip = 0.4

    /// How much likelier the best of several close words must be. Chosen on the
    /// scenario suite: lower values fix more slips but start changing intended words.
    static let ambiguityMargin = 30.0

    static func isInsideSentence(_ context: String) -> Bool {
        guard let last = context.last(where: { !$0.isWhitespace }) else { return false }
        return !".!?…\n".contains(last) && !"\"«“„(".contains(last)
    }

    private static let cognateLetters: Set<Set<Character>> = [
        ["ь", "'"], ["ъ", "'"], ["ы", "и"], ["и", "і"], ["э", "е"], ["е", "є"], ["ё", "е"], ["г", "ґ"], ["ї", "і"]
    ]

    /// One word in its Russian and Ukrainian spelling: same length, differing only in
    /// letters the two orthographies swap.
    static func areCognates(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        guard x.count == y.count, x != y else { return false }
        return x.indices.allSatisfy { x[$0] == y[$0] || cognateLetters.contains([x[$0], y[$0]]) }
    }

    /// `intended` is `typed` with one of two equal neighbouring letters removed.
    static func dropsDoubledLetter(typed: String, intended: String) -> Bool {
        let t = Array(typed), w = Array(intended)
        guard t.count == w.count + 1 else { return false }
        var i = 0
        while i < w.count, t[i] == w[i] { i += 1 }
        return (i > 0 && t[i - 1] == t[i]) || (i + 1 < t.count && t[i + 1] == t[i])
    }

    /// Relative likelihood that `typed` came from `intended` by one slip, on this layout.
    /// Neighbouring keys, doubled and dropped double letters and swaps are common;
    /// a substitution or insertion far across the keyboard is not.
    /// Words further apart than one edit (spelling-service guesses can be) are no slip.
    static func slipLikelihood(typed: String, intended: String, layout: KeyboardLayout) -> Double {
        let t = Array(typed), w = Array(intended)
        guard abs(t.count - w.count) <= 1 else { return 0 }
        func near(_ a: Character, _ b: Character) -> Bool {
            guard let x = layout.key(for: a), let y = layout.key(for: b) else { return false }
            return KeyboardGeometry.areNeighbours(x, y)
        }
        if t.count == w.count {
            let diff = t.indices.filter { t[$0] != w[$0] }
            if diff.count == 1 { return near(t[diff[0]], w[diff[0]]) ? 1 : 0.05 }
            return 0.7 // a swap of neighbouring letters
        }
        if t.count == w.count + 1 {
            var i = 0
            while i < w.count, t[i] == w[i] { i += 1 }
            let extra = t[i]
            let before = i > 0 ? t[i - 1] : nil, after = i + 1 < t.count ? t[i + 1] : nil
            if extra == before || extra == after { return 0.7 }
            if before.map({ near(extra, $0) }) == true || after.map({ near(extra, $0) }) == true { return 0.5 }
            return 0.05
        }
        var i = 0
        while i < t.count, t[i] == w[i] { i += 1 }
        let missing = w[i]
        if (i > 0 && w[i - 1] == missing) || (i + 1 < w.count && w[i + 1] == missing) { return 0.8 }
        return 0.4
    }

    private static let commonMisspellings = [
        "recieve": "receive", "recieved": "received", "recieving": "receiving",
        "seperate": "separate", "seperately": "separately", "definately": "definitely",
        "occured": "occurred", "occurence": "occurrence", "untill": "until",
        "wierd": "weird", "beleive": "believe", "becuase": "because",
        "accomodation": "accommodation",
        "пожалуста": "пожалуйста", "пожалуйсто": "пожалуйста", "пожайлуста": "пожалуйста",
        "извените": "извините", "извени": "извини", "спосибо": "спасибо"
    ]

    private func spellingContextPreference(_ context: String, candidates: [KeyboardLayout]) -> String? {
        // Reuse the same language evidence as ordinary layout disambiguation.
        contextPreference(context, targets: candidates)
    }

    static func alphabet(for languages: [Language]) -> [Character] {
        languages.count == 1 ? alphabets[languages[0]]! : latinAlphabet
    }

    private static let alphabets: [Language: [Character]] = [
        .russian: Array("абвгдеёжзийклмнопрстуфхцчшщъыьэюя"),
        .ukrainian: Array("абвгґдеєжзиіїйклмнопрстуфхцчшщьюя'"),
        .english: Array("abcdefghijklmnopqrstuvwxyz'"),
        .german: Array("abcdefghijklmnopqrstuvwxyzäöüß")
    ]
    private static let latinAlphabet = Array("abcdefghijklmnopqrstuvwxyzäöüß'")

    /// The visitor can stop as soon as existence is proved, without allocating a
    /// dictionary of every neighbor. Both existence and enumeration use this path.
    private func visitSpellingNeighbors(_ word: String, languages: [Language],
                                        visit: (String, Int) -> Bool) {
        let letters = Array(word)
        let alphabet = Self.alphabet(for: languages)
        func consider(_ text: String) -> Bool {
            // An abbreviation is never what a slip was meant to be: pdt is not pdf. Nor are
            // two letters the list has as an abbreviation or an interjection (пр, шт, гы),
            // unlike the everyday ones (вы, не, of).
            guard let frequency = rankLowercased(text, languages: languages),
                  !isAcronym(text, languages: languages),
                  text.count > 2 || frequency <= Self.everydayRank else { return false }
            return visit(text, frequency)
        }
        var buffer = letters
        for index in letters.indices {
            buffer.remove(at: index)
            if consider(String(buffer)) { return }
            buffer.insert(letters[index], at: index)
            if index + 1 < letters.count, letters[index] != letters[index + 1] {
                buffer.swapAt(index, index + 1)
                if consider(String(buffer)) { return }
                buffer.swapAt(index, index + 1)
            }
            for letter in alphabet where letter != letters[index] {
                buffer[index] = letter
                if consider(String(buffer)) { return }
            }
            buffer[index] = letters[index]
        }
        for index in 0...letters.count {
            buffer.insert(" ", at: index)
            for letter in alphabet {
                buffer[index] = letter
                if consider(String(buffer)) { return }
            }
            buffer.remove(at: index)
        }
    }

    private func spellingNeighbors(_ word: String, languages: [Language]) -> [String: Int] {
        var found: [String: Int] = [:]
        visitSpellingNeighbors(word, languages: languages) { text, rank in found[text] = rank; return false }
        return found
    }
}
