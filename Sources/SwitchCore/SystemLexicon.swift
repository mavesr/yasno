#if canImport(AppKit)
import AppKit
#else
import Foundation
#endif

/// Morphology-aware word check through the macOS spelling service, which knows
/// inflected forms (песках, українці, aufgetretene) that a 50k frequency list
/// misses. Used as a veto against changing valid text, as weak evidence for a
/// converted word and to confirm a rarer dictionary correction; it never proposes
/// text by itself. Lookups are local.
public final class SystemLexicon {
    public static let shared = SystemLexicon()

    /// Guards the caches only, so cached answers never wait behind a service call.
    private let cacheLock = NSLock()
    /// NSSpellChecker is not documented as thread-safe; every call holds this lock.
    private let serviceLock = NSLock()
    private var cache: [String: Bool] = [:]
    private var guessCache: [String: [String]] = [:]
    private let available: Set<String>
    /// Tests and validation runs can switch the service off to isolate the dictionary rules.
    public var isEnabled = true

    #if canImport(AppKit)
    private init() {
        available = Set(NSSpellChecker.shared.availableLanguages)
    }
    #else
    private let service = HunspellService()
    private init() {
        available = service.languages
    }
    #endif

    private func usable(_ word: String, _ language: Language) -> Bool {
        // The service checks each word of a string separately: им]я would pass as им + я.
        // It also takes the pieces around an English apostrophe as words (it'e as it + e);
        // the frequency list has the contractions.
        isEnabled && available.contains(language.rawValue) && word.count <= 64 && WordText.isOrthographicWord(word)
            && !((language == .english || language == .german) && word.contains(where: WordText.apostrophes.contains))
    }

    /// A word in capitals is asked as it would be written in a sentence: the service passes any
    /// string in capitals (РЕЬД, CCCH), and ПРИВЕТ is a word because Привет is.
    static func asWritten(_ word: String) -> String {
        let letters = word.filter(\.isLetter)
        guard letters.count > 1, letters == letters.uppercased(), letters != letters.lowercased() else { return word }
        return word.prefix(1) + word.dropFirst().lowercased()
    }

    /// Nil when the language's spelling dictionary is not installed or the service is off.
    public func knows(_ word: String, language: Language) -> Bool? {
        let word = Self.asWritten(word)
        guard usable(word, language) else { return nil }
        let key = language.rawValue + "\u{1}" + word
        cacheLock.lock()
        let cached = cache[key]
        cacheLock.unlock()
        if let cached { return cached }
        serviceLock.lock()
        #if canImport(AppKit)
        let range = autoreleasepool {
            NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: language.rawValue,
                                                wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
        }
        serviceLock.unlock()
        let known = range.location == NSNotFound
        #else
        let known = service.spell(word, language: language.rawValue)
        serviceLock.unlock()
        #endif
        cacheLock.lock()
        if cache.count >= 100_000 { cache.removeAll(keepingCapacity: true) }
        cache[key] = known
        cacheLock.unlock()
        return known
    }

    /// The service's words one edit away from the word, lowercased. Callers ask whether there is
    /// exactly one, so Linux stops at two.
    public func oneEditGuesses(_ word: String, language: Language) -> [String] {
        guard usable(word, language) else { return [] }
        let key = language.rawValue + "\u{1}" + word
        cacheLock.lock()
        let cached = guessCache[key]
        cacheLock.unlock()
        if let cached { return cached }
        let lower = WordText.canonical(word.lowercased())
        var guesses: [String] = []
        serviceLock.lock()
        #if canImport(AppKit)
        // Each guess call returns autoreleased objects holding a Mach port. Worker threads
        // drain their pools rarely, so without a pool per call a long run (or a long-lived
        // app) exhausts the port limit and the kernel kills the process.
        let raw = autoreleasepool {
            NSSpellChecker.shared.guesses(forWordRange: NSRange(location: 0, length: (word as NSString).length), in: word,
                                          language: language.rawValue, inSpellDocumentWithTag: 0) ?? []
        }
        // The service suggesting the word itself in capitals (донбассе → Донбассе, сергій →
        // Сергій) means it is a name typed in lowercase, not a slip.
        let isName = raw.contains { WordText.canonical($0.lowercased()) == lower }
        for guess in raw where !isName {
            let candidate = WordText.canonical(guess.lowercased())
            if WordText.isOneEdit(lower, candidate), !guesses.contains(candidate) { guesses.append(candidate) }
        }
        #else
        // Accepted in capitals means the same here.
        if !service.spell(lower.uppercased(), language: language.rawValue) {
            // Both spellings of a word with ё are in the dictionary; text is mostly without it.
            guesses = service.oneEditWords(lower, language: language.rawValue, limit: 2,
                                           alphabet: Detector.alphabet(for: [language]).filter { $0 != "ё" })
        }
        #endif
        serviceLock.unlock()
        cacheLock.lock()
        if guessCache.count >= 20_000 { guessCache.removeAll(keepingCapacity: true) }
        guessCache[key] = guesses
        cacheLock.unlock()
        return guesses
    }

    /// The caches are keyed by words the user typed. Dropped when the user moves to another
    /// application or pauses, so they do not follow the user from one application to the next.
    public func forget() {
        cacheLock.lock()
        cache.removeAll(); guessCache.removeAll()
        cacheLock.unlock()
    }

    public func knows(_ word: String, languages: [Language]) -> Bool {
        languages.contains { knows(word, language: $0) == true }
    }
}
