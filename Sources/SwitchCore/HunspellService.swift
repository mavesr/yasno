#if !canImport(AppKit)
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The Linux counterpart of the macOS spelling service: the distribution's Hunspell
/// dictionaries (the ones LibreOffice and Firefox use), loaded at run time. A language whose
/// dictionary is not installed is simply not offered, exactly like a missing macOS language.
final class HunspellService {
    private typealias Create = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> OpaquePointer?
    private typealias Spell = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> Int32
    private typealias Encoding = @convention(c) (OpaquePointer) -> UnsafePointer<CChar>?

    private struct Dictionary { let handle: OpaquePointer; let encoding: String }
    private var dictionaries: [String: Dictionary] = [:]
    private var spellFn: Spell?

    var languages: Set<String> { Set(dictionaries.keys) }

    static let directories = ["/usr/share/hunspell", "/usr/share/myspell", "/usr/share/myspell/dicts",
                              "/usr/local/share/hunspell", "/app/share/hunspell"]
    static let names: [String: [String]] = [
        "en": ["en_US", "en_GB", "en_AU", "en_CA"], "de": ["de_DE", "de_DE_frami", "de_AT", "de_CH"],
        "ru": ["ru_RU"], "uk": ["uk_UA"]]

    init() {
        guard ProcessInfo.processInfo.environment["YASNO_NO_HUNSPELL"] == nil else { return }
        var library: UnsafeMutableRawPointer?
        for name in ["libhunspell-1.7.so.0", "libhunspell-1.7.so", "libhunspell-1.6.so.0", "libhunspell.so"] {
            if let handle = dlopen(name, RTLD_NOW) { library = handle; break }
        }
        guard let library,
              let create = dlsym(library, "Hunspell_create"), let spell = dlsym(library, "Hunspell_spell"),
              let encoding = dlsym(library, "Hunspell_get_dic_encoding") else { return }
        let createFn = unsafeBitCast(create, to: Create.self)
        let encodingFn = unsafeBitCast(encoding, to: Encoding.self)
        spellFn = unsafeBitCast(spell, to: Spell.self)
        let manager = FileManager.default
        for (language, candidates) in Self.names {
            search: for directory in Self.directories {
                for name in candidates {
                    let aff = directory + "/" + name + ".aff", dic = directory + "/" + name + ".dic"
                    guard manager.fileExists(atPath: aff), manager.fileExists(atPath: dic),
                          let handle = createFn(aff, dic) else { continue }
                    let enc = encodingFn(handle).map { String(cString: $0) } ?? "UTF-8"
                    dictionaries[language] = Dictionary(handle: handle, encoding: enc.uppercased())
                    break search
                }
            }
        }
    }

    private func encode(_ word: String, _ encoding: String) -> [CChar]? {
        if encoding == "UTF-8" || encoding == "UTF8" { return Array(word.utf8CString) }
        return Self.iconv(Array(word.utf8), from: "UTF-8", to: encoding).map { $0.map { CChar(bitPattern: $0) } + [0] }
    }

    func spell(_ word: String, language: String) -> Bool {
        guard let dictionary = dictionaries[language], let spellFn, let bytes = encode(word, dictionary.encoding) else { return false }
        return bytes.withUnsafeBufferPointer { spellFn(dictionary.handle, $0.baseAddress!) } != 0
    }

    /// The words one insertion, deletion, substitution or swap away from a lowercase word, found by
    /// asking about each: a few milliseconds. Hunspell's own `suggest` always goes on to compare the
    /// word with the whole dictionary by sound, 70–200 ms with the user's keys held, for guesses
    /// further away than any caller of this class can use. The search stops at `limit` words.
    func oneEditWords(_ word: String, language: String, limit: Int, alphabet: [Character]) -> [String] {
        guard let dictionary = dictionaries[language], let spellFn else { return [] }
        struct Letter { let character: Character; let small: [CChar], capital: [CChar] }
        func letter(_ character: Character) -> Letter? {
            guard let small = encode(String(character), dictionary.encoding),
                  let capital = encode(String(character).uppercased(), dictionary.encoding) else { return nil }
            return Letter(character: character, small: small.dropLast(), capital: capital.dropLast())
        }
        let typed = word.compactMap(letter), known = alphabet.compactMap(letter)
        guard typed.count == word.count, typed.count > 1 else { return [] }
        var found: [String] = [], bytes: [CChar] = []
        /// True once there are enough words.
        func check(_ letters: [Letter]) -> Bool {
            // With a capital: a name is listed with one only, and any other word may have it.
            bytes.removeAll(keepingCapacity: true)
            bytes += letters[0].capital
            for letter in letters.dropFirst() { bytes += letter.small }
            bytes.append(0)
            guard bytes.withUnsafeBufferPointer({ spellFn(dictionary.handle, $0.baseAddress!) }) != 0 else { return false }
            let text = String(letters.map(\.character))
            if !found.contains(text) { found.append(text) }
            return found.count >= limit
        }
        var letters = typed
        for index in typed.indices {
            letters.remove(at: index)
            if check(letters) { return found }
            letters.insert(typed[index], at: index)
            if index + 1 < typed.count, typed[index].character != typed[index + 1].character {
                letters.swapAt(index, index + 1)
                if check(letters) { return found }
                letters.swapAt(index, index + 1)
            }
            for other in known where other.character != typed[index].character {
                letters[index] = other
                if check(letters) { return found }
            }
            letters[index] = typed[index]
        }
        for index in 0...typed.count {
            // Next to the same letter it is the word already asked about one place earlier.
            for other in known where index == 0 || typed[index - 1].character != other.character {
                letters.insert(other, at: index)
                if check(letters) { return found }
                letters.remove(at: index)
            }
        }
        return found
    }

    private static func iconv(_ input: [UInt8], from: String, to: String) -> [UInt8]? {
        let converter = iconv_open(to, from)
        guard converter != iconv_t(bitPattern: -1) else { return nil }
        defer { iconv_close(converter) }
        var source = input.map { CChar(bitPattern: $0) }
        var output = [CChar](repeating: 0, count: input.count * 4 + 8)
        let produced: Int? = source.withUnsafeMutableBufferPointer { inBuffer in
            output.withUnsafeMutableBufferPointer { outBuffer in
                var inPointer: UnsafeMutablePointer<CChar>? = inBuffer.baseAddress
                var inLeft = inBuffer.count
                var outPointer: UnsafeMutablePointer<CChar>? = outBuffer.baseAddress
                var outLeft = outBuffer.count
                guard Glibc.iconv(converter, &inPointer, &inLeft, &outPointer, &outLeft) != -1 else { return nil }
                return outBuffer.count - outLeft
            }
        }
        return produced.map { Array(output.prefix($0)).map { UInt8(bitPattern: $0) } }
    }
}
#endif
