import Foundation

public struct Suggestion {
    public let original: String
    public let replacement: String
    public let target: KeyboardLayout
    public let score: Double
    /// Words typed before this one that the same edit corrects, with the spaces after them.
    public var lead = ""
    public var leadReplacement = ""

    init(original: String, replacement: String, target: KeyboardLayout, score: Double) {
        self.original = original; self.replacement = replacement; self.target = target; self.score = score
    }
    /// The text is right in the new layout too: only the layout changes.
    public var changesText: Bool { lead + original != leadReplacement + replacement }
    /// Only the word itself is corrected.
    public mutating func dropLead() { lead = ""; leadReplacement = "" }
}

/// Immutable frequency dictionaries. All analysis happens locally, off the event-tap thread.
public final class Detector {
    private struct Storage {
        let ranks: [Language: [String: Int]]
        let sortedWords: [Language: [String]]
        let counts: [Language: Int]
        /// Spellings listed with capitals beyond the first letter (PDF, iPhone).
        let spellings: [Language: Set<String>]
        /// The lowercased abbreviations: words listed in capitals with a rank (pdf, рф).
        let acronyms: [Language: Set<String>]
        /// The listed terms written with a digit (mp3, sha256), lowercased.
        let terms: [Language: Set<String>]
        /// Every word the supplemental list names, lowercased: the terms and everyday words
        /// people also write inside a sentence of another alphabet (pdf, wifi).
        let authored: [Language: Set<String>]
        /// The rank of each word of `sortedWords`, in the same order.
        let sortedRanks: [Language: [Int32]]
        /// Rare forms listed after the fifty thousand words, lowercased: valid words whose
        /// keys spell a listed word of another layout (мислі, мысли). They are known as the
        /// spelling service knows a word, and have no rank.
        let forms: [Language: Set<String>]
    }
    private static let shared = loadStorage()
    // One reference per instance: hot loops then avoid the static once-check on every lookup.
    private let storage: Storage
    private var ranks: [Language: [String: Int]] { storage.ranks }
    private var sortedWords: [Language: [String]] { storage.sortedWords }
    public var counts: [Language: Int] { storage.counts }

    public init() { storage = Self.shared }

    /// The words of one language, as `Storage` keeps them.
    private struct Words {
        let ranks: [String: Int], sorted: [String], sortedRanks: [Int32]
        let spellings: Set<String>, acronyms: Set<String>, terms: Set<String>, authored: Set<String>, forms: Set<String>
    }

    /// Reads the four languages side by side: one after another they took 0.7 s after every start.
    private static func loadStorage() -> Storage {
        let languages = Language.allCases
        let files = languages.map { language in
            [language.rawValue, language.rawValue + "-supplemental"].map {
                Bundle.module.url(forResource: $0, withExtension: "txt", subdirectory: "Resources")
            }
        }
        var loaded: [Language: Words] = [:]
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: languages.count) { index in
            let words = load(languages[index], list: files[index][0], supplement: files[index][1])
            lock.lock(); loaded[languages[index]] = words; lock.unlock()
        }
        return Storage(ranks: loaded.mapValues(\.ranks), sortedWords: loaded.mapValues(\.sorted), counts: loaded.mapValues(\.ranks.count),
                       spellings: loaded.mapValues(\.spellings), acronyms: loaded.mapValues(\.acronyms), terms: loaded.mapValues(\.terms),
                       authored: loaded.mapValues(\.authored), sortedRanks: loaded.mapValues(\.sortedRanks), forms: loaded.mapValues(\.forms))
    }

    private static func load(_ language: Language, list: URL?, supplement: URL?) -> Words {
        var words: [String: Int] = [:]
        words.reserveCapacity(60_000)
        var cased: Set<String> = [], capitals: Set<String> = [], digits: Set<String> = [], added: Set<String> = []
        var rare: Set<String> = []
        // The list scripts/build-dictionaries.py builds: one word on a line, the most
        // common first. The line number is the rank. After the fifty thousandth line come
        // rare forms, which have none. A word written with capitals beyond its first
        // letter is spelled that way (iPhone), and one in capitals is an abbreviation (USA).
        if let url = list, let text = try? String(contentsOf: url, encoding: .utf8) {
            // Line by line, and by bytes. Looking for the ends of characters took longer than all the
            // rest, and arrays of the lines of four languages at once left 10 to 15 MB that the
            // allocator of macOS holds on to after they are freed.
            let newline = UInt8(ascii: "\n")
            var rest = text.utf8[...], index = -1
            while let start = rest.firstIndex(where: { $0 != newline }) {
                let line = rest[start...].prefix { $0 != newline }
                rest = rest[line.endIndex...]
                index += 1
                let listed = String(Substring(line)), word = listed.lowercased()
                guard Self.hasNativeLetters(word, language: language), words[word] == nil else { continue }
                guard index < Self.listSize else { rare.insert(word); continue }
                words[word] = index + 1
                if word != listed, listed.dropFirst().contains(where: \.isUppercase) {
                    cased.insert(listed)
                    if listed == listed.uppercased() { capitals.insert(word) }
                }
            }
        }
        // Small, authored additions and corrections. A line may give a rank: short
        // tech words (ios, app) must rank as common to convert from three keys, where
        // rarer matches are mostly accidents.
        // Supplemental lines load after the base list, so a removal applies to it.
        // A word listed with capitals beyond its first letter is also spelled that way
        // (PDF, РФ, iPhone). A line that starts with # is a comment.
        if let url = supplement, let text = try? String(contentsOf: url, encoding: .utf8) {
            for line in text.split(separator: "\n") where !line.hasPrefix("#") {
                let fields = line.split(separator: " ")
                guard let first = fields.first else { continue }
                let listed = String(first)
                // "-word" drops a listed word that is mostly typed by accident
                // in another layout: German 'nen is "тут" typed on ABC.
                if listed.hasPrefix("-") {
                    let removed = String(listed.dropFirst())
                    words.removeValue(forKey: removed); added.remove(removed)
                    if capitals.remove(removed) != nil || cased.contains(where: { $0.lowercased() == removed }) {
                        cased = cased.filter { $0.lowercased() != removed }
                    }
                    continue
                }
                guard Self.hasNativeLetters(listed, language: language) else { continue }
                let word = listed.lowercased()
                added.insert(word)
                let authored = fields.dropFirst().first.flatMap { Int($0) }
                if listed.dropFirst().contains(where: \.isUppercase) {
                    cased.insert(listed)
                    // With a rank it is an abbreviation; without one a word that is
                    // also written in capitals (IT, OK, HTML).
                    if authored != nil, listed == listed.uppercased() { capitals.insert(word) }
                }
                if word.contains(where: \.isNumber) { digits.insert(word) }
                if let authored {
                    words[word] = min(words[word] ?? .max, authored)
                } else if words[word] == nil { words[word] = 10_000 }
            }
        }
        // The order of the bytes is the order of the words: the lists are written in composed characters.
        let sorted = words.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        return Words(ranks: words, sorted: sorted, sortedRanks: sorted.map { Int32(clamping: words[$0]!) },
                     spellings: cased, acronyms: capitals, terms: digits, authored: added, forms: rare.filter { words[$0] == nil })
    }

    /// The number of ranked words in a frequency list.
    static let listSize = 50_000

    /// A valid word the frequency list may lack: a rare form listed after it, or one the
    /// spelling service knows (песках, українці).
    func knowsForm(_ word: String, languages: [Language]) -> Bool {
        let lower = WordText.canonical(word.lowercased())
        return languages.contains { storage.forms[$0]?.contains(lower) == true }
            || SystemLexicon.shared.knows(word, languages: languages)
    }

    /// Read-only word → frequency rank table, for validation tools that need to
    /// reason about the same vocabulary independently of the lookup code.
    public func vocabulary(_ language: Language) -> [String: Int] { storage.ranks[language] ?? [:] }

    public func rank(_ word: String, languages: [Language]) -> Int? {
        let lower = WordText.canonical(word.lowercased())
        if let rank = rankLowercased(lower, languages: languages) { return rank }
        // Russian is mostly written without ё, and so are the words of its list: ёлка is елка.
        guard languages.contains(.russian), lower.contains("ё") else { return nil }
        return rankLowercased(lower.replacingOccurrences(of: "ё", with: "е"), languages: [.russian])
    }

    func rankLowercased(_ lower: String, languages: [Language]) -> Int? {
        // Called for every spelling neighbor candidate; avoid an array per lookup.
        var best: Int?
        for language in languages {
            if let rank = storage.ranks[language]?[lower], best.map({ rank < $0 }) ?? true { best = rank }
        }
        return best
    }

    /// The word is listed with exactly these capitals (PDF, iPhone).
    func isListedSpelling(_ word: String, languages: [Language]) -> Bool {
        languages.contains { storage.spellings[$0]?.contains(word) == true }
    }

    /// An abbreviation listed in capitals; `lower` is lowercased.
    func isAcronym(_ lower: String, languages: [Language]) -> Bool {
        languages.contains { storage.acronyms[$0]?.contains(lower) == true }
    }

    /// The supplemental list names the word a layout suggestion stands for.
    func isAuthored(_ suggestion: Suggestion) -> Bool {
        let lower = WordText.canonical(WordText.coreAndSuffix(suggestion.replacement).core.lowercased())
        return suggestion.target.languages.contains { storage.authored[$0]?.contains(lower) == true }
    }

    /// The frequency list has the word a layout suggestion stands for. The spelling service
    /// and the compound rule also accept words it lacks.
    func isListed(_ suggestion: Suggestion) -> Bool { isListed(suggestion, languages: suggestion.target.languages) }

    func isListed(_ suggestion: Suggestion, languages: [Language]) -> Bool {
        rank(suggestion.replacement, languages: languages) != nil
            || rank(WordText.coreAndSuffix(suggestion.replacement).core, languages: languages) != nil
    }

    /// Frequency corpora miss compounds such as app + store and screen + shot.
    /// Accept exactly two substantial, common words from the SAME language, never
    /// arbitrary syllables, recursive segmentations, abbreviations or identifiers.
    /// This is weaker evidence than dictionary membership and is not used as a rank
    /// by context resolution or for overriding a recognized source word.
    private func isCommonLatinCompound(_ word: String, languages: [Language]) -> Bool {
        let lower = word.lowercased()
        guard (7...32).contains(lower.utf8.count),
              lower.utf8.allSatisfy({ (97...122).contains($0) }) else { return false }
        let letters = Array(lower)
        for language in languages where language == .english || language == .german {
            guard let words = ranks[language] else { continue }
            for split in 3...(letters.count - 3) {
                guard let first = words[String(letters[..<split])], first <= 10_000,
                      let second = words[String(letters[split...])], second <= 10_000,
                      (min(first, second) <= 2_000 || first + second <= 12_500) else { continue }
                return true
            }
        }
        return false
    }

    /// Only reserve physical input if some contextual choice could produce a correction.
    /// Trying each preference preserves ambiguous RU/UK candidates while common valid
    /// words and protected patterns never enter the AX editing queue.
    public func maySuggest(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                           ignored: Set<String> = []) -> Bool {
        layouts.contains { target in
            target.id != source.id && suggest(word, source: source, layouts: layouts,
                ignored: ignored, preferredTargetID: target.id) != nil
        }
    }

    // Subtitle frequency lists contain foreign dialogue and abbreviations. Their presence
    // must not make Latin text Russian, or a word containing ы a valid Ukrainian word.
    private static func hasNativeLetters(_ word: String, language: Language) -> Bool {
        var found = false
        for scalar in word.lowercased().unicodeScalars where isLetter(scalar) {
            let native = switch language {
            case .english, .german:
                (0x61...0x7a).contains(scalar.value) || (0xc0...0x24f).contains(scalar.value) || (0x1e00...0x1eff).contains(scalar.value)
            case .russian:
                (0x430...0x44f).contains(scalar.value) || scalar == "ё"
            case .ukrainian:
                switch scalar {
                case "ы", "э", "ъ": false
                case "і", "ї", "є", "ґ": true
                default: (0x430...0x44f).contains(scalar.value)
                }
            }
            guard native else { return false }
            found = true
        }
        return found
    }

    /// A lowercase letter. CharacterSet is asked about the rare ones only: two million questions
    /// to it were half of the time the dictionaries took to load.
    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x61...0x7a, 0x430...0x45f: true
        case 0..<0x80: false
        default: CharacterSet.letters.contains(scalar)
        }
    }

    /// The text before the word ends with a number: 5, 1,5 or 10-15.
    static func followsNumber(_ context: String) -> Bool {
        guard let last = context.split(whereSeparator: \.isWhitespace).last else { return false }
        return last.contains(where: \.isNumber) && !last.contains(where: \.isLetter)
    }

    /// The last word of the sentence so far is written in the alphabet of `layout`.
    static func followsWord(writtenFor layout: KeyboardLayout, _ context: String) -> Bool {
        let sentence = String(context.reversed().prefix(while: { !".!?\n".contains($0) }).reversed())
        guard let last = sentence.split(whereSeparator: \.isWhitespace).last(where: { $0.contains(where: \.isLetter) }) else { return false }
        return last.unicodeScalars.contains { (0x400...0x4ff).contains($0.value) } == isCyrillic(layout)
    }

    /// Nearby completed words resolve language ambiguity; no persistent input history.
    private func contextualPreference(_ context: String, candidates: [Suggestion]) -> String? {
        contextPreference(context, targets: candidates.map(\.target))
    }

    func contextPreference(_ context: String, targets input: [KeyboardLayout]) -> String? {
        var targets: [KeyboardLayout] = []
        for target in input where !targets.contains(where: { $0.id == target.id }) {
            targets.append(target)
        }
        guard targets.count > 1 else { return targets.first?.id }
        var evidence: [String: Double] = [:]
        let sentence = String(context.reversed().prefix(while: { !".!?\n".contains($0) }).reversed())
        let words = sentence.split(whereSeparator: \.isWhitespace).suffix(6).reversed()
        for (distance, raw) in words.enumerated() {
            let word = String(raw).trimmingCharacters(in: .punctuationCharacters)
            let matches = targets.compactMap { target -> (String, Int)? in
                rank(word, languages: target.languages).map { (target.id, $0) }
            }.sorted { $0.1 < $1.1 }
            guard let best = matches.first else { continue }
            let margin = matches.count > 1 ? log10(Double(matches[1].1) / Double(best.1)) : 2
            guard margin >= 0.9 else { continue }
            evidence[best.0, default: 0] += min(margin, 2) * pow(0.65, Double(distance))
        }
        let ordered = evidence.sorted { $0.value > $1.value }
        guard let best = ordered.first, best.value >= 0.6,
              best.value - (ordered.dropFirst().first?.value ?? 0) >= 0.6 else { return nil }
        return best.key
    }

    private static let wrappers: [Character: Character] = ["\"": "\"", "'": "'", "«": "»", "“": "”", "„": "“", "‘": "’", "(": ")"]

    public func convertTextManually(_ text: String, source: KeyboardLayout, target: KeyboardLayout,
                                    physicalKeys: [KeyboardLayout.KeyStroke]? = nil) -> String? {
        if !text.isEmpty, !text.contains(where: \.isLetter) {
            if let physicalKeys, source.render(physicalKeys) == text { return target.render(physicalKeys) }
            return source.convert(text, to: target)
        }
        if let address = WebAddress.converted(text, source: source, target: target) { return address }
        let sourceCyrillic = source.languages.contains(.russian) || source.languages.contains(.ukrainian)
        var output = "", word = ""
        func convertWord(_ input: String) -> String? {
            let full = source.convert(input, to: target)
            if let full, rank(full, languages: target.languages) != nil { return full }
            var core = input, length = input.count
            // Strip only as much literal punctuation as needed. A preceding dot
            // may still be the physical ю key (lzre.! → дякую!). A currency sign is
            // literal too: nsc$ → тыс$, not тыс%.
            while let last = core.last, WordText.suffixPunctuation.contains(last) || WordText.closingSymbols.contains(last) {
                core.removeLast(); length -= 1
                // No dictionary word is longer than 64: a long run of dots is not converted
                // and looked up again for every dot it loses.
                if length > 0, length <= 64, let translated = source.convert(core, to: target),
                   rank(translated, languages: target.languages) != nil {
                    return translated + input.dropFirst(core.count)
                }
            }
            // Quotes or brackets around a word keep their look: "ghbdtn" → "привет", not ЭприветЭ.
            if !sourceCyrillic, input.count > 2, let open = input.first, let close = input.last,
               Self.wrappers[open] == close,
               let inner = source.convert(String(input.dropFirst().dropLast()), to: target),
               rank(inner, languages: target.languages) != nil {
                return String(open) + inner + String(close)
            }
            if sourceCyrillic {
                var converted = ""
                let chars = Array(input)
                for (i, char) in chars.enumerated() {
                    let embedded = i > 0 && i + 1 < chars.count && chars[i-1].isLetter && chars[i+1].isLetter
                    let mapped = source.convert(String(char), to: target)
                    let apostrophe = WordText.apostrophes.contains(char) || mapped?.contains(where: { WordText.apostrophes.contains($0) }) == true
                    if char.isPunctuation && !(embedded && apostrophe) { converted += String(char) }
                    else { guard let mapped else { return nil }; converted += mapped }
                }
                return converted
            }
            return full
        }
        for character in text {
            if character.isWhitespace {
                guard let converted = convertWord(word) else { return nil }
                output += converted + String(character); word = ""
            } else { word.append(character) }
        }
        guard let converted = convertWord(word) else { return nil }
        return output + converted
    }

    public func convertManually(_ text: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                preferredTargetID: String? = nil,
                                physicalKeys: [KeyboardLayout.KeyStroke]? = nil) -> Suggestion? {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let sourceCyrillic = source.languages.contains(.russian) || source.languages.contains(.ukrainian)
        let sourceRecognized = words.contains {
            rank($0.trimmingCharacters(in: .punctuationCharacters), languages: source.languages) != nil
        }
        let available = layouts.filter { $0.id != source.id }
        let otherAlphabet = available.filter {
            let cyrillic = $0.languages.contains(.russian) || $0.languages.contains(.ukrainian)
            return cyrillic != sourceCyrillic
        }
        // An explicit conversion of already valid Cyrillic should produce Latin keystrokes,
        // rather than manufacturing a different RU/UK spelling that happens to be a word.
        let targets = sourceRecognized && !otherAlphabet.isEmpty ? otherAlphabet : available
        let allCandidates = targets.compactMap { target -> Suggestion? in
            guard let converted = convertTextManually(text, source: source, target: target, physicalKeys: physicalKeys) else { return nil }
            let score = words.reduce(0.0) { sum, word in
                guard let output = convertTextManually(word, source: source, target: target),
                      let rank = rank(output.trimmingCharacters(in: .punctuationCharacters), languages: target.languages) else { return sum }
                return sum + log10(50_001.0 / Double(rank))
            }
            return Suggestion(original: text, replacement: converted, target: target, score: score)
        }
        // A glyph shared by RU and UK must still change on the first tap when
        // another available layout gives a different glyph (e.g. % → $, п → g).
        let changed = allCandidates.filter { $0.replacement != text }
        let candidates = (changed.isEmpty ? allCandidates : changed).sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if ($0.target.id == preferredTargetID) != ($1.target.id == preferredTargetID) { return $0.target.id == preferredTargetID }
            let firstCyrillic = $0.target.languages.contains(.russian) || $0.target.languages.contains(.ukrainian)
            let secondCyrillic = $1.target.languages.contains(.russian) || $1.target.languages.contains(.ukrainian)
            if firstCyrillic != secondCyrillic {
                return sourceCyrillic != firstCyrillic
            }
            return $0.target.id < $1.target.id
        }
        guard let best = candidates.first else { return nil }
        return candidates.first(where: { $0.target.id == preferredTargetID && $0.replacement == best.replacement }) ?? best
    }

    public func suggest(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                        ignored: Set<String> = [], manual: Bool = false,
                        preferredTargetID: String? = nil, context: String = "") -> Suggestion? {
        suggest(word, source: source, layouts: layouts, ignored: ignored, manual: manual,
                preferredTargetID: preferredTargetID, context: context, live: false)
    }

    /// `live` marks an unfinished word: punctuation at its end may still become a letter.
    func suggest(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                 ignored: Set<String> = [], manual: Bool = false,
                 preferredTargetID: String? = nil, context: String = "", live: Bool) -> Suggestion? {
        guard !ignored.contains(word.lowercased()) else { return nil }
        if !manual, let exception = suggestException(word, source: source, layouts: layouts, ignored: ignored,
                                                     preferredTargetID: preferredTargetID, context: context) { return exception }
        if rank(word, languages: source.languages) == nil {
            if let address = suggestAddress(word, source: source, layouts: layouts),
               manual || !isValidNativeText(word, source: source) { return address }
            // A file name is complete only with its extension: ашдуюзв is not file.pdf yet.
            if !manual, !live, let file = suggestFileName(word, source: source, layouts: layouts),
               !isValidNativeText(word, source: source) { return file }
        }
        if !manual, word.contains(where: \.isNumber) { return suggestTermWithDigits(word, source: source, layouts: layouts) }
        guard (manual ? 1...128 : 1...64).contains(word.count),
              !word.contains(where: { $0.isNumber }),
              !word.contains(where: { "@/_=".contains($0) }) else { return nil }
        if !manual, word.count == 1 {
            return suggestSingleLetter(word, source: source, layouts: layouts,
                                      preferredTargetID: preferredTargetID, context: context)
        }
        let letters = word.filter(\.isLetter)
        guard !letters.isEmpty else { return nil }
        // An initial inside a sentence in its alphabet (George W. Bush): W. is not Цю.
        if !manual, word.count == 2, word.last == ".", word.first?.isUppercase == true,
           Self.followsWord(writtenFor: source, context) { return nil }
        // Preserve valid words. For two-letter strings, a rare dictionary abbreviation
        // (e.g. English "ns") alone is not enough to defeat a common pronoun in context.
        let validLanguages = source.languages
        let baseWord = WordText.coreAndSuffix(word).core
        let sourceRank = [rank(word, languages: validLanguages), rank(baseWord, languages: validLanguages)].compactMap { $0 }.min()
        let short = baseWord.count == 2
        // A recognized full word is evidence of deliberate native input, even when
        // rare (e.g. English herb). Frequency may resolve only short abbreviations.
        if !manual, let sourceRank, sourceRank <= 5_000 || baseWord.count >= 4 { return nil }
        // A word right after a number is a unit of measure: 5 шт, not 5 in.
        if !manual, sourceRank != nil, Self.followsNumber(context) { return nil }
        // Avoid touching code identifiers and acronyms. Title case remains supported.
        // A finished word in capitals (HFCNDJHS → РАСТВОРЫ) may convert when it spells a
        // dictionary word; shorter capitals are usually acronyms. Those, and capitals inside
        // a word, convert only into a spelling listed with exactly these capitals
        // (ЗВА → PDF, шЗрщту → iPhone), and only once the word is complete.
        let capitals = letters.count > 1 && letters == letters.uppercased()
        let capitalWord = capitals && !live && letters.count >= 4
        let unusualCapitals = !manual && (capitals ? !capitalWord : letters.dropFirst().contains(where: \.isUppercase))
        if unusualCapitals && live { return nil }

        var candidates: [Suggestion] = []
        for target in layouts where target.id != source.id {
            guard let converted = source.convert(word, to: target), converted != word else { continue }
            // Judge the word without punctuation the target layout puts at its end: the Mac
            // Russian layout types , and . with Shift-6/7, which ABC renders as ^ and &.
            // Literal punctuation typed in the source (ымёя, → імʼя,) stays literal; the
            // fallback below keeps it as typed.
            let (convertedCore, convertedSuffix) = WordText.coreAndSuffix(converted)
            let typedSymbols = !convertedSuffix.isEmpty &&
                !word.suffix(convertedSuffix.count).contains(where: WordText.suffixPunctuation.contains)
            let dictionaryRank = rank(converted, languages: target.languages)
                ?? (typedSymbols && !convertedCore.isEmpty ? rank(convertedCore, languages: target.languages) : nil)
            let candidateRank: Int
            if let dictionaryRank { candidateRank = dictionaryRank }
            else if !live, sourceRank == nil, convertedSuffix.isEmpty || typedSymbols, convertedCore.count >= 5,
                    convertedCore.allSatisfy(\.isLetter) || (target.languages.contains(.ukrainian) && WordText.isOrthographicWord(convertedCore)),
                    knowsForm(convertedCore, languages: target.languages) {
                // A valid form outside the frequency list (медучреждениях): weak evidence,
                // below any dictionary word, so every ambiguity rule below still applies.
                // Never for an unfinished word: Павлови is the start of Павловичу, not Павловы.
                candidateRank = 30_000
            } else { continue }
            // The word the rank belongs to: le in le, (дуб) is two letters, not three.
            let judged = typedSymbols && rank(converted, languages: target.languages) == nil ? convertedCore : converted
            if !manual {
                let outputLetters = converted.filter(\.isLetter)
                let outputCapitals = outputLetters.count > 1 && outputLetters == outputLetters.uppercased()
                let listed = isListedSpelling(judged, languages: target.languages)
                if unusualCapitals && !listed { continue }
                if outputCapitals && !listed && !(capitalWord && dictionaryRank.map { $0 <= 20_000 } == true) { continue }
                if !outputCapitals && !listed && outputLetters.dropFirst().contains(where: \.isUppercase) { continue }
                // The same keys spell a word of the typed layout (дуб, шею) or a foreign word
                // and a punctuation mark (le, and it.): the word as typed is meant.
                if typedSymbols, sourceRank != nil || knowsForm(baseWord, languages: validLanguages) { continue }
                // One letter and a mark (еж → t;) only for a letter that is a word: z^ is я,.
                if judged.count == 1, !Self.isOneLetterWord(judged, in: target.languages) { continue }
            }
            let apostropheWord = target.languages.contains(.ukrainian) && converted.contains(where: { WordText.apostrophes.contains($0) }) && WordText.isOrthographicWord(converted)
            // Marks typed with keys that are letters here (le, from дуб) are not part of the
            // word; symbols no one types after a word (Eds^ for Увы,) are evidence for it.
            let letterMarks = typedSymbols && judged != converted ? word.suffix(convertedSuffix.count).filter(\.isLetter).count : 0
            let marksAreLetters = letterMarks > 0
            // One such mark or an ellipsis ends a word (нуыю is "yes."). Two in a row do not:
            // щлюб is the start of люблю with a stray key, not "ok.,".
            if !manual, letterMarks > 1, !(letterMarks >= 3 && convertedSuffix.allSatisfy { $0 == "." }) { continue }
            let length = marksAreLetters ? min(word.count, judged.count) : word.count
            let maxRank = manual || apostropheWord ? 50_000 : (length <= 2 ? 2_000 : (length == 3 ? 4_000 : 50_000))
            guard candidateRank <= maxRank else { continue }
            let score = log10(50_001.0 / Double(candidateRank))
            candidates.append(Suggestion(original: word, replacement: converted, target: target, score: score))
        }
        // Unknown compounds are a fallback only: preserve all exact dictionary
        // decisions, recognized source words and RU/UK language disambiguation.
        // Only Cyrillic → Latin qualifies; never invent Cyrillic words by splitting.
        if candidates.isEmpty, sourceRank == nil, !capitals, !unusualCapitals,
           source.languages.contains(where: { $0 == .russian || $0 == .ukrainian }) {
            for target in layouts where target.id != source.id &&
                !target.languages.contains(where: { $0 == .russian || $0 == .ukrainian }) {
                guard let converted = source.convert(word, to: target), converted != word,
                      isCommonLatinCompound(converted, languages: target.languages) else { continue }
                // Keep inferred compounds below strong dictionary evidence. Automatic
                // case/identifier protection above still applies; manual Shift remains
                // available for arbitrary words through convertManually.
                candidates.append(Suggestion(original: word, replacement: converted, target: target,
                                             score: log10(50_001.0 / 40_000.0)))
            }
        }
        // The spelling service knows inflections the frequency list lacks (песках,
        // aufgetretene). Asked only once some conversion is on the table: it is slow.
        // Such a form stays, unless the same keys give an everyday word of the other Cyrillic
        // layout: билі is a form of било, and far more often были typed on the Ukrainian layout.
        var rareForm = false
        if !manual, !candidates.isEmpty, sourceRank == nil, baseWord.count >= 4,
           knowsForm(baseWord, languages: validLanguages) {
            candidates.removeAll { !(Self.isCyrillic(source) && Self.isCyrillic($0.target) && $0.score >= Self.everydayWordScore) }
            if candidates.isEmpty { return nil }
            rareForm = true
        }

        // Between RU and UK the same keys spell both languages: a name or form missing
        // from the list (Анатолій) stays when the sentence so far is in the source language.
        // Not a word that is one of the most common in the other language: on the Apple
        // Ukrainian layout Russian typed by habit spells real Ukrainian words (установи →
        // установі, версию → версію), so the context looks Ukrainian, yet єтот is этот.
        if !manual, sourceRank == nil, Self.isCyrillic(source),
           candidates.contains(where: { Self.isCyrillic($0.target) }),
           rareForm || !candidates.contains(where: { Self.isCyrillic($0.target) && $0.score >= Self.everydayWordScore }),
           contextPreference(context, targets: [source] + candidates.map(\.target)) == source.id {
            candidates.removeAll { Self.isCyrillic($0.target) }
        }
        candidates.sort { $0.score > $1.score }
        guard let best = candidates.first else {
            // A punctuation key may itself represent a Cyrillic letter (e.g. . → ю).
            // Try the complete key sequence first; only then treat punctuation as a suffix.
            // Peel one suffix character at a time. In lzre.! the period belongs
            // to the physical Ukrainian word (ю), whereas ! is punctuation.
            // While typing, the punctuation may still be a letter key (Nfr; → Такж…).
            let core = word.last.map { ".,!?;:…\"'’)]}".contains($0) } == true ? String(word.dropLast()) : word
            if !live, !core.isEmpty, core != word,
               let inner = suggest(core, source: source, layouts: layouts, ignored: ignored, manual: manual,
                                   preferredTargetID: preferredTargetID, context: context) {
                // The Cyrillic layouts type the period and the comma with other keys than the
                // Latin ones. After a short word such a mark was typed by someone who knew the
                // layout: гр. and оф. are abbreviations, not uh. and ja.
                let mark = String(word.dropFirst(core.count))
                if !manual, Self.isCyrillic(source), !Self.isCyrillic(inner.target), core.filter(\.isLetter).count < 4,
                   source.convert(mark, to: inner.target) != mark { return nil }
                return Suggestion(original: word, replacement: inner.replacement + mark,
                                  target: inner.target, score: inner.score)
            }
            return nil
        }
        // A rare short word of the typed layout stays inside a sentence in its language,
        // after a word in its alphabet: шт after «мне нужно пять», vs after "Real Madrid".
        if !manual, sourceRank != nil, Self.followsWord(writtenFor: source, context),
           contextPreference(context, targets: candidates.map(\.target) + [source]) == source.id { return nil }
        if !manual, let sourceRank,
           let targetRank = rank(best.replacement, languages: best.target.languages),
           (targetRank > 2_000 || Double(sourceRank) / Double(targetRank) < (short ? 40 : 20)) { return nil }
        let preference = contextualPreference(context, candidates: candidates) ?? preferredTargetID
        // Identical output in RU/UK is not a reason to change an already active Cyrillic layout.
        let differentOutputs = candidates.filter { $0.replacement != best.replacement }
        if !manual, let second = differentOutputs.first, best.score - second.score < 0.9 {
            // Only resolve near-tied Cyrillic alternatives with an actual language preference.
            // A Latin/Cyrillic ambiguity must still be left alone.
            if candidates.allSatisfy({ $0.target.languages.contains(.russian) || $0.target.languages.contains(.ukrainian) }),
               let preferred = candidates.first(where: { $0.target.id == preference && best.score - $0.score < 0.9 }) {
                return preferred
            }
            return nil
        }
        if let preferred = candidates.first(where: {
            $0.replacement == best.replacement && $0.target.id == preference
        }) { return preferred }
        if !manual, candidates.contains(where: {
            $0.replacement == best.replacement && $0.target.languages != best.target.languages
        }) { return nil }
        return best
    }

    /// The user's exceptions are words they write. Text that another layout turns into one of
    /// them with the same keys was meant as that word (ueuk → гугл, Зушефкщ → Peitaro), unless
    /// it is itself a word of the layout it was typed in: "of" has the keys of ща.
    private func suggestException(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                  ignored: Set<String>, preferredTargetID: String?, context: String) -> Suggestion? {
        guard !ignored.isEmpty, (2...64).contains(word.count) else { return nil }
        var matches: [Suggestion] = []
        for target in layouts where target.id != source.id {
            guard let converted = source.convert(word, to: target), converted != word else { continue }
            let lower = WordText.canonical(converted.lowercased())
            // Also before punctuation the target layout has on these keys (ueuk^ → гугл,).
            let core = WordText.coreAndSuffix(lower).core
            guard ignored.contains(lower) || (!core.isEmpty && ignored.contains(core)) else { continue }
            matches.append(Suggestion(original: word, replacement: converted, target: target, score: Self.exceptionScore))
        }
        guard !matches.isEmpty else { return nil }
        let base = WordText.coreAndSuffix(word).core
        guard rank(word, languages: source.languages) == nil, rank(base, languages: source.languages) == nil,
              !knowsForm(base, languages: source.languages) else { return nil }
        let preference = contextualPreference(context, candidates: matches) ?? preferredTargetID
        return matches.first(where: { $0.target.id == preference }) ?? matches[0]
    }

    /// The typed text may still grow into one of the user's exceptions.
    private func isExceptionPrefix(_ word: String, ignored: Set<String>) -> Bool {
        guard !ignored.isEmpty else { return false }
        let lower = WordText.canonical(word.lowercased())
        return ignored.contains { $0.count > lower.count && $0.hasPrefix(lower) }
    }

    /// The score of a dictionary word ranked within the 1,000 most common.
    static let everydayRank = 1_000
    static let everydayWordScore = log10(50_001.0 / Double(everydayRank))
    /// The score of a dictionary word ranked within the 2,000 most common.
    static let commonWordScore = log10(50_001.0 / 2_000.0)
    /// Dictionary words score below 4.7. A listed term with a digit, an address or a file
    /// name and the user's own exception are certain in other ways.
    static let termScore = 4.0
    static let patternScore = 5.0
    static let exceptionScore = 6.0

    static func isCyrillic(_ layout: KeyboardLayout) -> Bool {
        layout.languages.contains { $0 == .russian || $0 == .ukrainian }
    }

    /// A Cyrillic word whose ю key happens to spell a domain (действующее → ltqcnde.ott,
    /// звертаюсь → pdthnf.cm) is text, not an address.
    private func isValidNativeText(_ word: String, source: KeyboardLayout) -> Bool {
        guard source.languages.contains(where: { $0 == .russian || $0 == .ukrainian }) else { return false }
        let core = WordText.coreAndSuffix(word).core
        guard core.count >= 2, core.allSatisfy(\.isLetter) else { return false }
        // Either Cyrillic language: a Russian word may be typed on the Ukrainian layout.
        let languages: [Language] = [.russian, .ukrainian]
        return rank(core, languages: languages) != nil || knowsForm(core, languages: languages)
    }

    /// While a word is still being typed only an unmistakable address converts. A
    /// bare name.tld with a two-letter TLD may be the start of a word whose ю key
    /// made the dot (зароютс → pfhj.nc), so it waits for Space.
    static func isExplicitAddress(_ output: String) -> Bool {
        let lower = output.lowercased()
        if lower.contains("://") || lower.hasPrefix("www.") || lower.contains("/") { return true }
        let host = lower.prefix(while: { !":/?#".contains($0) })
        let labels = host.split(separator: ".")
        return labels.count >= 3 || (labels.last?.count ?? 0) >= 3 ||
            host.contains(where: { $0.isNumber || $0 == "-" })
    }

    private func suggestAddress(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout]) -> Suggestion? {
        guard word.count <= 512 else { return nil }
        for target in layouts where target.id != source.id {
            if let output = WebAddress.converted(word, source: source, target: target) {
                return Suggestion(original: word, replacement: output, target: target, score: Self.patternScore)
            }
        }
        return nil
    }

    /// A name with a known extension (ашдуюзва → file.pdf). With a two-letter extension the
    /// name must be a word or carry a digit, "_" or "-": трюки has the keys of nh.rb.
    private func suggestFileName(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout]) -> Suggestion? {
        guard word.count <= 128 else { return nil }
        for target in layouts where target.id != source.id {
            guard let output = FileName.converted(word, source: source, target: target) else { continue }
            let labels = output.split(separator: ".")
            if let last = labels.last, last.count == 2, let first = labels.first,
               !first.contains(where: { $0.isNumber || $0 == "_" || $0 == "-" }),
               rank(String(first), languages: target.languages) == nil { continue }
            return Suggestion(original: word, replacement: output, target: target, score: Self.patternScore)
        }
        return nil
    }

    /// Terms written with digits switch only when the supplemental list has them (mp3, b2b,
    /// sha256). Any other text with a digit is left alone: 4л, 1с and т34 mean what they say,
    /// and the subtitle corpus is no guide here (3rd has the keys of 3кв, a1 of ф1).
    private func suggestTermWithDigits(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout]) -> Suggestion? {
        guard (3...32).contains(word.count), !word.contains(where: { "@/_=".contains($0) }) else { return nil }
        let (core, suffix) = WordText.coreAndSuffix(word)
        guard rank(core, languages: source.languages) == nil else { return nil }
        func isTerm(_ text: String, _ target: KeyboardLayout) -> Bool {
            let lower = text.lowercased()
            return target.languages.contains { storage.terms[$0]?.contains(lower) == true }
        }
        for target in layouts where target.id != source.id {
            // The whole key sequence first (ьз3б → mp3,), then punctuation typed as itself (ьз3, → mp3,).
            if let converted = source.convert(word, to: target), converted != word,
               isTerm(WordText.coreAndSuffix(converted).core, target) {
                return Suggestion(original: word, replacement: converted, target: target, score: Self.termScore)
            }
            if !suffix.isEmpty, let converted = source.convert(core, to: target), converted != core, isTerm(converted, target) {
                return Suggestion(original: word, replacement: converted + suffix, target: target, score: Self.termScore)
            }
        }
        return nil
    }

    /// A native word may still be incomplete. Do not switch its recognized prefixes
    /// into a foreign word while the user is continuing to type.
    private func isNativePrefix(_ word: String, languages: [Language]) -> Bool {
        let prefix = WordText.canonical(word.lowercased())
        return languages.contains { language in
            guard let words = sortedWords[language] else { return false }
            let low = prefixStart(prefix, in: words)
            return low < words.count && words[low].hasPrefix(prefix)
        }
    }

    /// The rank of the most common word that starts with `prefix`. An abbreviation is never
    /// what a slip was meant to be, so a search for one leaves them out.
    func bestRank(startingWith prefix: String, languages: [Language], abbreviations: Bool = true) -> Int? {
        var best: Int32?
        for language in languages {
            guard let words = sortedWords[language], let ranks = storage.sortedRanks[language] else { continue }
            var index = prefixStart(prefix, in: words)
            while index < words.count, words[index].hasPrefix(prefix) {
                if best.map({ ranks[index] < $0 }) ?? true,
                   abbreviations || storage.acronyms[language]?.contains(words[index]) != true { best = ranks[index] }
                index += 1
            }
        }
        return best.map(Int.init)
    }

    /// The likeliest native word the text typed so far starts with one slip in it: кувшы… is
    /// кувши… (кувшин), пукт… is пут… (пути), щлюб… is люб… (люблю). Its frequency times the
    /// likelihood of that slip; 0 when no native word starts like that.
    func nativePrefixSlipWeight(_ word: String, source: KeyboardLayout) -> Double {
        let typed = WordText.canonical(word.lowercased())
        let letters = Array(typed)
        guard (4...32).contains(letters.count) else { return 0 }
        var best = 0.0
        func consider(_ text: [Character]) {
            let prefix = String(text)
            guard let rank = bestRank(startingWith: prefix, languages: source.languages, abbreviations: false) else { return }
            best = max(best, Self.slipLikelihood(typed: typed, intended: prefix, layout: source) / Double(rank))
        }
        var buffer = letters
        // A stray key; the last one typed may be it.
        for index in letters.indices {
            buffer.remove(at: index)
            consider(buffer)
            buffer.insert(letters[index], at: index)
        }
        for index in letters.indices.dropLast() where letters[index] != letters[index + 1] {
            buffer.swapAt(index, index + 1)
            consider(buffer)
            buffer.swapAt(index, index + 1)
        }
        let alphabet = Self.alphabet(for: source.languages)
        // Another key instead of the right one.
        for index in letters.indices {
            for letter in alphabet where letter != letters[index] {
                buffer[index] = letter
                consider(buffer)
            }
            buffer[index] = letters[index]
        }
        // A missed key. After the last one the text itself would start a native word.
        for index in letters.indices {
            buffer.insert(" ", at: index)
            for letter in alphabet {
                buffer[index] = letter
                consider(buffer)
            }
            buffer.remove(at: index)
        }
        return best
    }

    private func prefixStart(_ prefix: String, in words: [String]) -> Int {
        var low = 0, high = words.count
        while low < high {
            let middle = low + (high - low) / 2
            if words[middle] < prefix { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// A partial word is weaker evidence than an exact match. Require at least two
    /// common completions in one language, and use it only during live typing.
    /// Return the typed prefix unchanged in length, never an invented completion.
    private func suggestPrefixWhileTyping(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                          ignored: Set<String>, preferredTargetID: String?, context: String = "") -> Suggestion? {
        let letters = word.filter(\.isLetter)
        guard (4...32).contains(word.count), letters.count >= 4,
              letters != letters.uppercased(), !letters.dropFirst().contains(where: \.isUppercase),
              !word.contains(where: { $0.isNumber || "@/_=".contains($0) }) else { return nil }
        let sourceCyrillic = source.languages.contains { $0 == .russian || $0 == .ukrainian }
        var candidates: [Suggestion] = []
        for target in layouts where target.id != source.id {
            let targetCyrillic = target.languages.contains { $0 == .russian || $0 == .ukrainian }
            guard sourceCyrillic != targetCyrillic,
                  let converted = source.convert(word, to: target), converted != word,
                  converted.allSatisfy(\.isLetter), !ignored.contains(converted.lowercased()),
                  rank(converted, languages: target.languages) == nil else { continue }
            let prefix = WordText.canonical(converted.lowercased())
            let confident = target.languages.contains { language in
                guard let words = sortedWords[language], let ranks = ranks[language] else { return false }
                var index = prefixStart(prefix, in: words), matches = 0
                while index < words.count, words[index].hasPrefix(prefix) {
                    if let rank = ranks[words[index]], rank <= 10_000 {
                        matches += 1
                        if matches == 2 { return true }
                    }
                    index += 1
                }
                return false
            }
            if confident { candidates.append(Suggestion(original: word, replacement: converted, target: target, score: 0)) }
        }
        let preference = contextualPreference(context, candidates: candidates) ?? preferredTargetID
        if let preferred = candidates.first(where: { $0.target.id == preference }) { return preferred }
        return candidates.count == 1 ? candidates.first : nil
    }

    /// Text typed on a Ukrainian layout is not switched to Russian while the word is typed,
    /// only once it is complete: a correct Ukrainian form the frequency list lacks (Включіть)
    /// starts like a Russian word (Включит, Включи). Ukrainian typed on the Russian layout
    /// (памъять) still switches early.
    private func liveTargets(_ layouts: [KeyboardLayout], word: String, source: KeyboardLayout) -> [KeyboardLayout] {
        var layouts = layouts
        // услу… starts услугами: on the Ukrainian layout, as on the Russian one, it is not Ecke.
        if word.count >= 4, let other = counterpart(of: source, layouts: layouts), let read = source.convert(word, to: other),
           isNativePrefix(read, languages: other.languages) {
            layouts = layouts.filter { Self.isCyrillic($0) }
        }
        guard source.languages.contains(.ukrainian) else { return layouts }
        return layouts.filter { !$0.languages.contains(.russian) }
    }

    public func suggestWhileTyping(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                   ignored: Set<String> = [], preferredTargetID: String? = nil,
                                   context: String = "", spellingAware: Bool = false) -> Suggestion? {
        let layouts = liveTargets(layouts, word: word, source: source)
        guard word.count >= 4, !ignored.contains(word.lowercased()) else { return nil }
        guard !isNativePrefix(word, languages: source.languages), !isExceptionPrefix(word, ignored: ignored) else { return nil }
        if let address = suggestAddress(word, source: source, layouts: layouts) {
            return Self.isExplicitAddress(address.replacement) && !isValidNativeText(word, source: source) ? address : nil
        }
        let exact = suggest(word, source: source, layouts: layouts, ignored: ignored,
                            preferredTargetID: preferredTargetID, context: context, live: true)
        guard let result = exact
            ?? suggestPrefixWhileTyping(word, source: source, layouts: layouts, ignored: ignored,
                                        preferredTargetID: preferredTargetID, context: context) else { return nil }
        if spellingAware {
            var slips = NativeSlips(word: word, source: source)
            if slips.outweigh(result, exact: exact != nil, detector: self) { return nil }
        }
        if waitsForRememberedCyrillic(result, word: word, source: source, layouts: layouts,
                                      preferredTargetID: preferredTargetID) { return nil }
        return result
    }

    /// Between the Cyrillic layouts the remembered one may still be meant: the keys of
    /// грош are the start of гроші, those of Пути the start of Путін, a name no list
    /// has. The whole word decides.
    private func waitsForRememberedCyrillic(_ result: Suggestion, word: String, source: KeyboardLayout,
                                            layouts: [KeyboardLayout], preferredTargetID: String?) -> Bool {
        guard let preferredTargetID, result.target.id != preferredTargetID,
              let preferred = layouts.first(where: { $0.id == preferredTargetID }),
              Self.isCyrillic(preferred), Self.isCyrillic(result.target),
              let alternative = source.convert(word, to: preferred) else { return false }
        return alternative != result.replacement || isNativePrefix(alternative, languages: preferred.languages)
    }

    public func maySuggestWhileTyping(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                      ignored: Set<String> = [], spellingAware: Bool = false) -> Bool {
        let layouts = liveTargets(layouts, word: word, source: source)
        guard word.count >= 4, !ignored.contains(word.lowercased()),
              !isNativePrefix(word, languages: source.languages), !isExceptionPrefix(word, ignored: ignored) else { return false }
        if let address = suggestAddress(word, source: source, layouts: layouts) {
            return Self.isExplicitAddress(address.replacement) && !isValidNativeText(word, source: source)
        }
        var slips = NativeSlips(word: word, source: source)
        return layouts.contains { target in
            guard target.id != source.id else { return false }
            let exact = suggest(word, source: source, layouts: layouts, ignored: ignored,
                                preferredTargetID: target.id, live: true)
            guard let result = exact
                    ?? suggestPrefixWhileTyping(word, source: source, layouts: layouts, ignored: ignored,
                                                preferredTargetID: target.id) else { return false }
            if spellingAware, slips.outweigh(result, exact: exact != nil, detector: self) { return false }
            return !waitsForRememberedCyrillic(result, word: word, source: source, layouts: layouts, preferredTargetID: target.id)
        }
    }

    /// The native words one slip away from a word that is still being typed, weighed against
    /// what another layout makes of it. The neighbour search runs once for all targets.
    private struct NativeSlips {
        let word: String
        let source: KeyboardLayout
        private var weight: Double?
        private var any: Bool?

        init(word: String, source: KeyboardLayout) { self.word = word; self.source = source }

        /// A word of four letters or more may still grow, and so may a native word with a slip
        /// in it: пукт has the keys of gern and starts пути, кувшы those of redis and starts
        /// кувшин. Three letters are next to the start of too many words for that, and a word
        /// with a mark after it is finished: there only a whole native word counts.
        private mutating func slipWeight(_ result: Suggestion, suffix: String, detector: Detector) -> Double {
            if let weight { return weight }
            let value = word.count >= 4 && suffix.isEmpty ? detector.nativePrefixSlipWeight(word, source: source)
                : detector.nativeSlipWeight(word, source: source, replacement: result.replacement)
            weight = value
            return value
        }

        /// `complete`: typing stopped, so the word is judged like a finished one.
        mutating func outweigh(_ result: Suggestion, exact: Bool, complete: Bool = false, detector: Detector) -> Bool {
            // A symbol at the end that the other layout turns into a letter is no suffix of a native word.
            let suffix = WordText.coreAndSuffix(word).suffix
            guard suffix.isEmpty || result.replacement.hasSuffix(suffix) else { return false }
            if exact {
                // The user's own word is what they meant; capitals are typed on purpose.
                let letters = word.filter(\.isLetter)
                if result.score >= Detector.exceptionScore || (letters.count > 1 && letters == letters.uppercased()) { return false }
            }
            // The two Cyrillic layouts share most keys: while the word may still grow, a native
            // word one slip away leaves it alone, and its end decides.
            if Detector.isCyrillic(source) == Detector.isCyrillic(result.target) {
                guard exact else { return false }
                if any == nil { any = detector.nativeSlipWeight(word, source: source, replacement: result.replacement, shortest: 4) > 0 }
                return any == true
            }
            let slip = slipWeight(result, suffix: suffix, detector: detector)
            guard slip > 0 else { return false }
            // Typing stopped on a short word: it is a finished one.
            if word.count < 4 { return detector.layoutFrequency(result) * Detector.layoutOverSlip < slip }
            // A rare word is as often the start of a misspelt native one (abitr… for arbitrary
            // has the keys of фишек): its end decides, or a pause.
            if exact, !complete, result.score < Detector.commonWordScore { return true }
            // For the start of a word, the likeliest word that begins so stands for the layout:
            // bpex starts изучения and is one unlikely slip from apex.
            let frequency = exact ? detector.layoutFrequency(result)
                : detector.bestRank(startingWith: WordText.canonical(result.replacement.lowercased()),
                                    languages: result.target.languages).map { 1 / Double($0) } ?? 0
            return frequency * Detector.layoutOverSlipWhileTyping < slip
        }
    }

    /// Typing stopped on a word that did not switch while it was typed: too short for that
    /// (Countries on Unity: гыф → usa), or close to a native word (рфму: have, next to раму).
    /// A search field gets no Space to check it, so it is checked as a complete word, unless
    /// it may still grow into a native word (рус → руслан).
    public func suggestAfterPause(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                  ignored: Set<String> = [], preferredTargetID: String? = nil,
                                  context: String = "", spellingAware: Bool = false) -> Suggestion? {
        let layouts = liveTargets(layouts, word: word, source: source)
        guard word.count >= 2, !ignored.contains(word.lowercased()),
              !isNativePrefix(word, languages: source.languages), !isExceptionPrefix(word, ignored: ignored) else { return nil }
        // As while typing: a bare name.tld may be the start of a word (зароютс → pfhj.nc).
        if word.count >= 4, let address = suggestAddress(word, source: source, layouts: layouts) {
            return Self.isExplicitAddress(address.replacement) && !isValidNativeText(word, source: source) ? address : nil
        }
        guard let result = suggest(word, source: source, layouts: layouts, ignored: ignored,
                                   preferredTargetID: preferredTargetID, context: context, live: true) else { return nil }
        if spellingAware {
            var slips = NativeSlips(word: word, source: source)
            if slips.outweigh(result, exact: true, complete: true, detector: self) { return nil }
        }
        if word.count >= 4, waitsForRememberedCyrillic(result, word: word, source: source, layouts: layouts,
                                                       preferredTargetID: preferredTargetID) { return nil }
        return result
    }

    public func maySuggestAfterPause(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                     ignored: Set<String> = [], spellingAware: Bool = false) -> Bool {
        layouts.contains { target in
            target.id != source.id && suggestAfterPause(word, source: source, layouts: layouts, ignored: ignored,
                                                        preferredTargetID: target.id, spellingAware: spellingAware) != nil
        }
    }

    static func isOneLetterWord(_ value: String, in languages: [Language]) -> Bool {
        languages.contains { language in
            switch language {
            case .english: return value == "a" || value == "A" || value == "I"
            case .german: return false
            case .russian: return "яиауксвзо".contains(value.lowercased())
            case .ukrainian: return "яіауйвзсоє".contains(value.lowercased())
            }
        }
    }

    /// Frequency corpora include initials (b, f, z). Only actual one-letter words
    /// count here; valid source words remain unchanged, including English a and I.
    private func suggestSingleLetter(_ word: String, source: KeyboardLayout, layouts: [KeyboardLayout],
                                     preferredTargetID: String?, context: String) -> Suggestion? {
        guard word.first?.isLetter == true, !Self.isOneLetterWord(word, in: source.languages) else { return nil }
        let candidates = layouts.compactMap { target -> Suggestion? in
            guard target.id != source.id, let output = source.convert(word, to: target),
                  output != word, Self.isOneLetterWord(output, in: target.languages) else { return nil }
            return Suggestion(original: word, replacement: output, target: target, score: 1)
        }
        // An initial inside English text (D, P) stays when the context is the source language.
        // Lowercase b, z, f are not words there either: they are и, я, а typed in the wrong layout.
        if word.first?.isUppercase == true, !candidates.isEmpty,
           contextPreference(context, targets: [source] + candidates.map(\.target)) == source.id { return nil }
        let preference = contextualPreference(context, candidates: candidates) ?? preferredTargetID
        if let preferred = candidates.first(where: { $0.target.id == preference }) { return preferred }
        return candidates.count == 1 ? candidates.first : nil
    }
}
