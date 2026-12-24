import ApplicationServices
import Carbon
import Cocoa

// Types into a real browser as a keyboard does and compares what its fields hold with what was
// meant. Ясно runs meanwhile as usual. See .github/workflows/macos.yml.
setbuf(stdout, nil)
let page = CommandLine.arguments[1], profile = CommandLine.arguments[2]

func layout(_ id: String) -> TISInputSource? {
    let query = [kTISPropertyInputSourceID as String: id] as CFDictionary
    return (TISCreateInputSourceList(query, true)?.takeRetainedValue() as? [TISInputSource])?.first
}
func select(_ id: String) { if let source = layout(id) { print("select", id, TISSelectInputSource(source)) } }
func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

let codes: [Character: CGKeyCode] = [";": 41, "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, " ": 49, "\t": 48, "\n": 36, "\u{1b}": 53]
func type(_ text: String) {
    for character in text {
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: codes[character]!, keyDown: down)?.post(tap: .cghidEventTap)
            wait(0.03)
        }
    }
}

let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome")!
// Its program directly: Launch Services on a fresh runner never reports the application as opened.
let launch = Process()
launch.executableURL = Bundle(url: chrome)!.executableURL
launch.arguments = ["--user-data-dir=\(profile)", "--no-first-run", "--no-default-browser-check", "--use-mock-keychain",
    "--disable-search-engine-choice-screen", "--app=file://\(page)"]
launch.standardError = FileHandle.nullDevice
try launch.run()
var browser: NSRunningApplication? { NSRunningApplication(processIdentifier: launch.processIdentifier) }
var problem = AXError.success
func title() -> String {
    guard let browser else { return "" }
    let app = AXUIElementCreateApplication(browser.processIdentifier)
    var windows: CFTypeRef?
    problem = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
    let titles = (windows as? [AXUIElement] ?? []).map { window in
        var name: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &name)
        return name as? String ?? ""
    }
    return titles.first { $0.hasPrefix("text:") } ?? titles.first ?? ""
}
var front: String { NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-" }
print("trusted", AXIsProcessTrusted())
for attempt in 0..<90 {
    wait(1)
    let ready = title().hasPrefix("text:")
    // Since macOS 14 activate() from a tool without a window can be ignored; the attribute is not.
    if ready, front != "com.google.Chrome", let browser {
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(browser.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        browser.activate(options: [])
    }
    if ready, front == "com.google.Chrome" { break }
    if attempt % 10 == 9 {
        let screen = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
            .filter { $0[kCGWindowLayer as String] as? Int ?? 0 < 20 }.map { "\($0[kCGWindowOwnerName as String] ?? "?")" }
        print("on screen", Set(screen))
        print("waiting: Chrome", launch.isRunning, browser?.processIdentifier ?? -1, "launched", browser?.isFinishedLaunching ?? false, "window", title(), "error", problem.rawValue, "front", front)
    }
}
wait(3)
print("title", title(), "front", front)
guard title().hasPrefix("text:"), front == "com.google.Chrome" else { print("FAIL Chrome did not open the page"); exit(2) }

let keys = "ghbdtn rfr ltkf ", meant = "привет как дела "
var failed = false
/// What the fields hold, in the order of the page.
func fields() -> [String] {
    title().dropFirst("text:".count).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
}
func check(_ name: String, field index: Int, open: String, keys: String = keys, on layout: String = "ABC", expected: String = meant) {
    type(open); wait(0.7)
    select("com.apple.keylayout." + layout); wait(0.7)
    type(keys); wait(1.5)
    let current = TISCopyCurrentKeyboardInputSource().flatMap { TISGetInputSourceProperty($0.takeRetainedValue(), kTISPropertyInputSourceID) }
        .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? "-"
    let all = fields(), text = all.count > index ? all[index] : "?"
    let passed = text.hasSuffix(expected) && (layout == "ABC" || current == "com.apple.keylayout.Russian")
    failed = failed || !passed
    print(passed ? "PASS" : "FAIL", name, "|", keys, "->", text, passed ? "" : "(expected \(expected)) \(all)", "layout", current)
}
check("plain field", field: 0, open: "")
check("search that highlights a suggestion", field: 1, open: "\t")
check("search that opens with a suggestion highlighted", field: 2, open: "\t\n")
// Opened again and again: the field is a new one each time, and its first word is the hardest.
// A word of three letters is corrected only by its Space, a longer one while it is typed.
var missed: [String] = []
for attempt in 0..<12 {
    type("\u{1b}\n"); wait(0.7)
    select("com.apple.keylayout.ABC"); wait(0.5)
    let (keys, meant) = attempt % 2 == 0 ? ("rfr ", "как ") : ("ghbdtn ", "привет ")
    type(keys); wait(1)
    let text = fields().dropFirst(2).first ?? "?"
    if text != meant { missed.append("\(attempt): \(text)") }
}
print(missed.isEmpty ? "PASS" : "FAIL", "first word of a search opened again |", missed)
failed = failed || !missed.isEmpty
check("message", field: 3, open: "\t")
check("message, next paragraph", field: 3, open: "\n", expected: meant + meant)
// The same keys on the Ukrainian layout: привет is прівет there, ты где is ти где.
check("Russian on the Ukrainian layout", field: 3, open: "\n", on: "Ukrainian")
check("Russian on the Ukrainian layout, words of both languages", field: 3, open: "\n", keys: "ns e;t ljvf ", on: "Ukrainian", expected: "ты уже дома ")
// Nothing to correct: only the layout is wrong.
check("Russian spelled alike on the Ukrainian layout", field: 3, open: "\n", keys: "rfr nfv ltkf ", on: "Ukrainian", expected: "как там дела ")
// The word is corrected after its fourth letter. The next letter comes at every moment around that:
// during the edit, right after it and later. It must be typed in the new layout each time, also
// when the browser is busy at that moment and hears of the new layout only after the letter.
func sweep(_ name: String, busy: Double) {
    type("\n"); wait(0.7)
    var late: [String] = []
    for pause in stride(from: 0.0, through: 0.3, by: 0.01) {
        select("com.apple.keylayout.ABC"); wait(0.5)
        type("ghbd"); wait(pause)
        if busy > 0 { kill(launch.processIdentifier, SIGSTOP) }
        type("t")
        if busy > 0 { wait(busy); kill(launch.processIdentifier, SIGCONT) }
        type("n "); wait(0.7)
        let word = fields().last { !$0.isEmpty }?.split(separator: " ").last.map(String.init) ?? "?"
        if word != "привет" { late.append("\(Int(pause * 1000)) ms: \(word)") }
    }
    print(late.isEmpty ? "PASS" : "FAIL", name, "|", late)
    failed = failed || !late.isEmpty
}
sweep("next letter at any moment around the correction", busy: 0)
sweep("next letter at any moment, the browser is busy", busy: 0.02)
sweep("next letter at any moment, the browser is busy for longer", busy: 0.08)
launch.terminate()
exit(failed ? 1 : 0)
