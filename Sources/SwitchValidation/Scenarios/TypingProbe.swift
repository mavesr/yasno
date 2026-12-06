import Foundation
import SwitchCore

/// Types lines of intended text key by key through the shipped decision, the way the
/// scenario suite does, and reports what ends up in the field. A tool for looking at single
/// words and sentences while working on the dictionaries:
///
///     printf 'привет как дела\n' | YasnoValidate --suite type --start ABC
///
/// Each word is typed with the keys of the layout that writes its script (`--cyrillic`,
/// `--latin`), whatever layout is active; `--start` is the layout active at the first key.
public struct TypingProbe {
    public struct Result {
        public let typed: String
        public let text: String
        public let finalLayout: String
        public let edits: [(original: String, replacement: String, live: Bool)]
    }

    let detector = Detector()
    let layouts: [KeyboardLayout]
    let keyboards: [String: PhysicalKeyboard]
    let simulator: TypingSimulator
    let start: KeyboardLayout
    let cyrillic: KeyboardLayout
    let latin: KeyboardLayout
    let preferred: String?

    /// Layout names are the last part of an Apple input source ID: ABC, Russian, Ukrainian
    /// (the Legacy layout), Ukrainian-PC, German.
    public init(layouts names: [String], start: String, cyrillic: String, latin: String, preferred: String?,
                ignored: Set<String> = [], correctSpelling: Bool = true, liveTicks: Bool = true) throws {
        let installed = KeyboardLayout.installed(enabledOnly: false)
        func layout(_ name: String) throws -> KeyboardLayout {
            guard let found = installed.first(where: { $0.id == "com.apple.keylayout." + name }) else {
                throw NSError(domain: "YasnoValidation", code: 2, userInfo: [NSLocalizedDescriptionKey: "Layout missing: \(name)"])
            }
            return found
        }
        layouts = try names.map(layout)
        self.start = try layout(start); self.cyrillic = try layout(cyrillic); self.latin = try layout(latin)
        self.preferred = try preferred.map { try layout($0).id }
        var keyboards: [String: PhysicalKeyboard] = [:]
        for item in layouts + [self.start, self.cyrillic, self.latin] { keyboards[item.id] = PhysicalKeyboard(item) }
        self.keyboards = keyboards
        simulator = TypingSimulator(detector: detector, layouts: layouts, correctSpelling: correctSpelling,
                                    liveTicks: liveTicks, ignored: ignored)
    }

    public func type(_ line: String) -> Result? {
        guard let plan = TypingPlan.make(line, keyboards: keyboards, cyrillic: cyrillic.id, latin: latin.id) else { return nil }
        let steps = plan.steps(ensureLayouts: false)
        var typed = ""
        for step in steps {
            switch step {
            case .key(let stroke): typed += start.character(key: stroke.key, shift: stroke.shift) ?? "?"
            case .space: typed += " "
            case .ensure: break
            }
        }
        let outcome = simulator.type(steps, start: start, preferred: preferred)
        return Result(typed: String(typed.dropLast()), text: String(outcome.text.dropLast()),
                      finalLayout: outcome.finalLayout.replacingOccurrences(of: "com.apple.keylayout.", with: ""),
                      edits: outcome.edits.map { ($0.original, $0.replacement, $0.live) })
    }
}
