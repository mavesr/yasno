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

let codes: [Character: CGKeyCode] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, " ": 49, "\t": 48, "\n": 36]
func type(_ text: String) {
    for character in text {
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: codes[character]!, keyDown: down)?.post(tap: .cghidEventTap)
            wait(0.03)
        }
    }
}

let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome")!
let configuration = NSWorkspace.OpenConfiguration()
configuration.createsNewApplicationInstance = true
configuration.arguments = ["--user-data-dir=\(profile)", "--no-first-run", "--no-default-browser-check", "--app=file://\(page)"]
var browser: NSRunningApplication?
NSWorkspace.shared.openApplication(at: chrome, configuration: configuration) { app, error in
    if let error { print("Chrome:", error) }
    DispatchQueue.main.async { browser = app }
}
func title() -> String {
    guard let browser else { return "" }
    let app = AXUIElementCreateApplication(browser.processIdentifier)
    var window: CFTypeRef?, name: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success, let window,
          AXUIElementCopyAttributeValue(unsafeBitCast(window, to: AXUIElement.self), kAXTitleAttribute as CFString, &name) == .success
    else { return "" }
    return name as? String ?? ""
}
print("trusted", AXIsProcessTrusted())
for _ in 0..<300 where !title().hasPrefix("text:") { wait(0.1) }
browser?.activate(options: [])
wait(3)
print("title", title(), "front", NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-")

let keys = "ghbdtn rfr ltkf ", meant = "привет как дела "
var failed = false
/// What the fields hold, in the order of the page.
func fields() -> [String] {
    title().dropFirst("text:".count).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
}
func check(_ name: String, field index: Int, open: String, expected: String = meant) {
    type(open); wait(0.7)
    select("com.apple.keylayout.ABC"); wait(0.7)
    type(keys); wait(1.5)
    let all = fields(), text = all.count > index ? all[index] : "?"
    let passed = text.hasSuffix(expected)
    failed = failed || !passed
    print(passed ? "PASS" : "FAIL", name, "|", keys, "->", text, passed ? "" : "(expected \(expected)) \(all)")
}
check("plain field", field: 0, open: "")
check("search that highlights a suggestion", field: 1, open: "\t")
check("search that opens with a suggestion highlighted", field: 2, open: "\t\n")
check("message", field: 3, open: "\t")
check("message, next paragraph", field: 3, open: "\n", expected: meant + " " + meant)
browser?.terminate(); wait(1); browser?.forceTerminate()
exit(failed ? 1 : 0)
