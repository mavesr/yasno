import Cocoa
import ApplicationServices
import Carbon
import os
import SwitchCore

/// Only edits an exact, re-validated range. Never replaces the entire field or uses the clipboard.
struct AccessibleEditor {
    static let acknowledgementTimeout: TimeInterval = 0.25
    static let operationTimeout: TimeInterval = 0.5
    let element: AXUIElement
    let pid: pid_t
    /// The focus is on a suggestion shown for this field (see `focused`): only the typed text,
    /// read back, shows that the keys go here. Never edited blind.
    var showsSuggestions = false
    /// The suggestion the application reports instead of the field, then.
    var suggestion: AXUIElement?

    /// The App Store build runs in the App Sandbox, which refuses AX requests to other
    /// applications (kAXErrorCannotComplete) while posting keys still works. There every
    /// field is treated like a canvas target: the word is erased and retyped with keystrokes.
    static let blind = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    /// Chromium and Electron build their web AX tree only on request. Arc has a native
    /// shell, so asking only that shell for its focused element can miss the web field.
    /// AXManualAccessibility is preferred: AXEnhancedUserInterface is meant for VoiceOver
    /// and slows window animations and window managers. Never call this on main.
    private static let preparedLock = NSLock()
    private static var prepared: [pid_t: CFString] = [:]

    /// False while the application is too busy to answer, as it is when it has just been started:
    /// ask again later.
    @discardableResult static func prepareApplication(pid: pid_t) -> Bool {
        guard !blind else { return true }
        preparedLock.lock(); let known = prepared[pid]; preparedLock.unlock()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        // Another copy of Ясно (a test build) turns the mode off when it quits, and the field
        // disappears again: an application prepared earlier is checked each time it comes forward.
        if let known {
            return needsReassertion(known, of: app) ? enable(known, in: app, pid: pid) : true
        }
        let running = NSRunningApplication(processIdentifier: pid)
        var settable = DarwinBoolean(false)
        let supported = AXUIElementIsAttributeSettable(app, "AXManualAccessibility" as CFString, &settable) == .success
            && settable.boolValue
        guard let attribute = attribute(bundleID: running?.bundleIdentifier, bundleURL: running?.bundleURL,
                                        manualSettable: supported) else { return true }
        return enable(attribute, in: app, pid: pid)
    }

    private static func enable(_ attribute: CFString, in app: AXUIElement, pid: pid_t) -> Bool {
        var result = AXUIElementSetAttributeValue(app, attribute, kCFBooleanTrue)
        let mode = Self.attribute(attribute, after: result)
        if mode != attribute { result = AXUIElementSetAttributeValue(app, mode, kCFBooleanTrue) }
        Trace.correction.info("web fields pid=\(pid) \(mode as String, privacy: .public) result=\(result.rawValue)")
        // The shell may report an error even though it switched modes; only no answer at all
        // leaves it unknown. Chrome asked right after its start kept its fields
        // hidden for good, because it was never told the attribute it knows.
        guard result != .cannotComplete else { return false }
        preparedLock.lock(); prepared[pid] = mode; preparedLock.unlock()
        return true
    }

    /// Dia (and other shells) accept AXManualAccessibility but never report it back: reading it
    /// fails with kAXErrorAttributeUnsupported. A mode that cannot be read is set again, else a
    /// shell that dropped it (another copy of Ясно quit) keeps its web fields hidden for good.
    private static func needsReassertion(_ attribute: CFString, of app: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, attribute, &value)
        return needsReassertion(result: result, value: value as? Bool)
    }

    static func needsReassertion(result: AXError, value: Bool?) -> Bool {
        switch result {
        case .success: return value != true
        case .cannotComplete: return false // Busy: try again next activation, never block on it.
        default: return true
        }
    }

    /// Chrome 156 no longer knows AXManualAccessibility: it answers kAXErrorAttributeUnsupported,
    /// builds no web AX tree, and no field in a page can be read. AXEnhancedUserInterface still
    /// builds it, though setting it reports an error too.
    static func attribute(_ attribute: CFString, after result: AXError) -> CFString {
        guard result == .attributeUnsupported, attribute == "AXManualAccessibility" as CFString else { return attribute }
        return "AXEnhancedUserInterface" as CFString
    }

    /// The attribute that makes this application build its web AX tree, or nil for a native one.
    /// The ChatGPT app refuses AXManualAccessibility and builds the tree only for
    /// AXEnhancedUserInterface; only the shells listed here get it. A busy Electron app may not
    /// answer the settable query in time, and AXManualAccessibility is right for every Electron.
    static func attribute(bundleID: String?, bundleURL: URL?, manualSettable: Bool) -> CFString? {
        // Chromium accepts the attribute without always reporting it as settable.
        let chromium = ["company.thebrowser.Browser", "company.thebrowser.dia", "com.google.Chrome", "com.microsoft.edgemac",
                        "com.brave.Browser", "org.chromium.Chromium"].contains(bundleID ?? "")
        if chromium || manualSettable { return "AXManualAccessibility" as CFString }
        guard let bundleURL, embedsChromiumCached(bundleURL) else { return nil }
        let enhancedOnly = ["com.openai.codex"].contains(bundleID ?? "")
        return (enhancedOnly ? "AXEnhancedUserInterface" : "AXManualAccessibility") as CFString
    }

    /// A native application is never recorded as prepared, so it is looked at on every activation:
    /// the walk over its Frameworks/*/Helpers is remembered per bundle for the life of the process.
    private static var chromiumBundles: [String: Bool] = [:]
    static func embedsChromiumCached(_ bundle: URL) -> Bool {
        let key = bundle.standardizedFileURL.path
        preparedLock.lock(); let known = chromiumBundles[key]; preparedLock.unlock()
        if let known { return known }
        let found = embedsChromium(bundle)
        preparedLock.lock(); chromiumBundles[key] = found; preparedLock.unlock()
        return found
    }

    /// Chromium keeps its renderer helpers inside the bundle: next to the frameworks in
    /// Electron, inside the Chromium framework in Chrome-style shells.
    static func embedsChromium(_ bundle: URL) -> Bool {
        let files = FileManager.default
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        guard let entries = try? files.contentsOfDirectory(atPath: frameworks.path) else { return false }
        func hasRenderer(_ names: [String]) -> Bool { names.contains { $0.hasSuffix("(Renderer).app") } }
        if hasRenderer(entries) { return true }
        return entries.filter { $0.hasSuffix(".framework") }.contains { framework in
            let helpers = frameworks.appendingPathComponent(framework).appendingPathComponent("Helpers")
            return hasRenderer((try? files.contentsOfDirectory(atPath: helpers.path)) ?? [])
        }
    }

    /// A terminated process must not count as prepared: the system reuses its pid.
    static func forgetPreparedApplication(pid: pid_t) {
        preparedLock.lock(); prepared.removeValue(forKey: pid); preparedLock.unlock()
    }

    /// Return applications to their default accessibility mode at exit.
    static func releasePreparedApplications() {
        preparedLock.lock(); let apps = prepared; prepared = [:]; preparedLock.unlock()
        for (pid, attribute) in apps where NSRunningApplication(processIdentifier: pid) != nil {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.12)
            _ = AXUIElementSetAttributeValue(app, attribute, kCFBooleanFalse)
        }
    }

    /// Spotlight (Siri on newer macOS) takes the keyboard without becoming the frontmost
    /// application: the menu bar still names the application below, but keys reach its field.
    static let overlayBundleIDs: Set<String> = ["com.apple.Spotlight", "com.apple.campo"]

    /// The application that receives typed keys: an open overlay, else the frontmost one.
    static func typingApplication() -> NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        guard !blind else { return front }
        // The timeout of the system-wide element is process-wide: it is set once at launch
        // (AppModel), never here. Setting 0.05 here from main while focused() set 0.12 from the
        // worker made every AX request get whichever value won the race.
        let system = AXUIElementCreateSystemWide()
        var raw: CFTypeRef?
        var pid: pid_t = 0
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID(),
              AXUIElementGetPid(unsafeBitCast(raw, to: AXUIElement.self), &pid) == .success,
              pid != front?.processIdentifier,
              let overlay = NSRunningApplication(processIdentifier: pid),
              overlayBundleIDs.contains(overlay.bundleIdentifier ?? "") else { return front }
        return overlay
    }

    /// The last field of the application in front that takes text. Set when the focus is announced
    /// (off main: it asks the field) and when a word was found in it.
    private static let lastField = OSAllocatedUnfairLock<AccessibleEditor?>(uncheckedState: nil)

    static func forgetField() { lastField.withLockUnchecked { $0 = nil } }

    /// Never on main.
    static func rememberField(_ element: AXUIElement, pid: pid_t) {
        AXUIElementSetMessagingTimeout(element, 0.12)
        let editor = AccessibleEditor(element: element, pid: pid)
        if editor.canSelect, !editor.isPassword { editor.remember() }
    }

    /// The field that has the focus already when its application comes to the front. Never on main.
    static func rememberFocusedField(pid: pid_t) {
        if let editor = reportedFocus(pid: pid), !editor.standsForField, editor.canSelect { editor.remember() }
    }

    func remember() {
        let field = AccessibleEditor(element: element, pid: pid)
        Self.lastField.withLockUnchecked { $0 = field }
    }

    /// The field that has the keys. In a web field with a list of suggestions (an address form,
    /// a search box) the page moves the reported focus to the highlighted suggestion while the
    /// keys still go to the field. With `typed` true the caller goes on only if it finds the word
    /// it knows right before the caret, so the field the focus came from may answer instead.
    static func focused(pid: pid_t, typed: Bool) -> AccessibleEditor? {
        guard let editor = reportedFocus(pid: pid) else { return nil }
        guard typed, !editor.standsForField, let field = lastField.withLockUnchecked({ $0 }), field.pid == pid,
              !CFEqual(field.element, editor.element), !editor.canSelect else { return editor }
        return AccessibleEditor(element: field.element, pid: pid, showsSuggestions: true, suggestion: editor.element)
    }

    /// The page reports a suggestion and the field behind it was never announced (a search may open
    /// with its first line already highlighted), or the one known holds another text. The text
    /// fields of the page are asked for the word just typed: it is the field only if no other one
    /// holds that word at its caret. Never on main: the browser walks the page once for the list.
    /// The Space that ends a word is asked about at once, and a page needs a moment more: it shows
    /// the key late, and draws its suggestions anew after every key, so that the one reported may
    /// be gone. Both are asked again until one field holds the word.
    func fieldBehind(_ token: KeyboardMonitor.Token, deadline: TimeInterval, stillValid: () -> Bool) -> AccessibleEditor? {
        guard !standsForField, !(showsSuggestions ? holds(token) : canSelect) else { return nil }
        var reported = suggestion ?? element, fields: [AXUIElement] = [], hopeless = false
        let end = min(deadline, ProcessInfo.processInfo.systemUptime + Self.acknowledgementTimeout)
        let found: AccessibleEditor? = Self.eventually(until: end, stillValid: { !hopeless && stillValid() }) {
            if fields.isEmpty {
                switch Self.page(of: reported) {
                case .absent: hopeless = true; return nil
                case .gone:
                    guard let next = Self.reportedFocus(pid: pid) else { return nil }
                    if next.canSelect { return next }
                    reported = next.element
                    return nil
                case .area(let page):
                    fields = Self.textFields(of: page)
                    // The field known already may be the right one that is only late.
                    if showsSuggestions, !fields.contains(where: { CFEqual($0, element) }) { fields.append(element) }
                    guard !fields.isEmpty else { hopeless = true; return nil }
                }
            }
            let field = Self.only(fields) { field in
                guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                return AccessibleEditor(element: field, pid: pid).holds(token)
            }
            return field.map { AccessibleEditor(element: $0, pid: pid, showsSuggestions: true, suggestion: reported) }
        }
        guard let found, !found.isPassword else { return nil }
        found.remember()
        return found
    }

    private static func textFields(of page: AXUIElement) -> [AXUIElement] {
        let query: [String: Any] = ["AXSearchKey": "AXTextFieldSearchKey", "AXDirection": "AXDirectionNext",
                                    "AXResultsLimit": 32, "AXImmediateDescendantsOnly": false]
        var raw: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(page, "AXUIElementsForSearchPredicate" as CFString,
                                                         query as CFDictionary, &raw) == .success,
              let fields = raw as? [AXUIElement] else { return [] }
        for field in fields { AXUIElementSetMessagingTimeout(field, 0.12) }
        return fields
    }

    /// Asks until there is an answer, less and less often.
    static func eventually<Item>(until deadline: TimeInterval, stillValid: () -> Bool, _ find: () -> Item?) -> Item? {
        var delay: TimeInterval = 0.002
        while stillValid() {
            if let item = find() { return item }
            guard ProcessInfo.processInfo.systemUptime + delay < deadline else { return nil }
            Thread.sleep(forTimeInterval: delay)
            delay = min(delay * 2, 0.016)
        }
        return nil
    }

    /// The one item that matches. None when another matches too, or when one could not be asked.
    static func only<Item>(_ items: [Item], where matches: (Item) -> Bool?) -> Item? {
        var found: Item?
        for item in items {
            guard let match = matches(item) else { return nil }
            guard match else { continue }
            guard found == nil else { return nil }
            found = item
        }
        return found
    }

    private enum Page {
        case area(AXUIElement)
        case absent // Not a web page.
        case gone // The page has removed the element.
    }

    /// The page the element is in: its web area. An element that is there always has a role.
    private static func page(of element: AXUIElement) -> Page {
        var current = element
        for _ in 0..<80 {
            var role: CFTypeRef?, parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &role) == .success,
                  let role = role as? String else { return .gone }
            if role == "AXWebArea" { return .area(current) }
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return .absent }
            current = unsafeBitCast(parent, to: AXUIElement.self)
        }
        return .absent
    }

    private static func reportedFocus(pid: pid_t) -> AccessibleEditor? {
        guard typingApplication()?.processIdentifier == pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        // No field can be inspected: the application stands in for its focused field.
        if blind || pressesKeys(pid: pid) { return AccessibleEditor(element: app, pid: pid) }
        AXUIElementSetMessagingTimeout(app, 0.12)
        func focusedElement(of root: AXUIElement) -> AXUIElement? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            return unsafeBitCast(raw, to: AXUIElement.self)
        }
        // The system focus follows remote Cocoa views used by browser shells. Never
        // accept an element owned by an unrelated application during a focus race.
        let system = AXUIElementCreateSystemWide() // process-wide timeout, see typingApplication()
        let global = focusedElement(of: system)
        let element: AXUIElement
        if let global, belongsToApplication(global, pid: pid) { element = global }
        else if let local = focusedElement(of: app) { element = local }
        else { return isUnreadable(pid: pid) ? AccessibleEditor(element: app, pid: pid) : nil }
        guard typingApplication()?.processIdentifier == pid else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.12)
        let editor = AccessibleEditor(element: element, pid: pid)
        return editor.isPassword ? nil : editor
    }

    private var isPassword: Bool {
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        return subrole as? String == kAXSecureTextFieldSubrole
    }

    private static func belongsToApplication(_ element: AXUIElement, pid: pid_t) -> Bool {
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success else { return false }
        if owner == pid { return true }
        guard let appURL = NSRunningApplication(processIdentifier: pid)?.bundleURL?.standardizedFileURL,
              let ownerURL = NSRunningApplication(processIdentifier: owner)?.bundleURL?.standardizedFileURL else { return false }
        return ownerURL.path.hasPrefix(appURL.path + "/")
    }

    /// Screen Sharing shows another Mac. Nothing in it can be read here, and the keys reach the
    /// other Mac as the characters this Mac's layout gives them: the word is corrected here with
    /// keystrokes, and the layout selected here decides what is typed there.
    static let remoteScreenBundleIDs: Set<String> = ["com.apple.ScreenSharing"]

    static func showsRemoteScreen(pid: pid_t) -> Bool {
        remoteScreenBundleIDs.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
    }

    var showsRemoteScreen: Bool { Self.showsRemoteScreen(pid: pid) }

    /// Terminals draw their text themselves. Herdr shows Accessibility only its window, with no
    /// text and no caret, so a word typed there was never corrected; in the others a shell or
    /// a full-screen program owns the line, and an AX edit of it cannot work. Like Screen
    /// Sharing, the word is erased and pressed again with the keys of the layout it belongs to:
    /// a terminal that reads keys, not the text of an event, still gets the right letters.
    static let terminalBundleIDs: Set<String> = [
        "dev.herdr.app", "com.mitchellh.ghostty", "org.alacritty", "net.kovidgoyal.kitty",
        "com.github.wez.wezterm", "dev.warp.Warp-Stable", "com.apple.Terminal", "com.googlecode.iterm2"
    ]

    static func isTerminal(bundleID: String?) -> Bool { terminalBundleIDs.contains(bundleID ?? "") }

    static func isTerminal(pid: pid_t) -> Bool {
        isTerminal(bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    }

    /// Nothing can be read here: the word is erased by count and pressed again with the keys of
    /// the target layout, selected first.
    static func pressesKeys(pid: pid_t) -> Bool { showsRemoteScreen(pid: pid) || isTerminal(pid: pid) }

    var pressesKeys: Bool { Self.pressesKeys(pid: pid) }

    /// Steam draws its windows in a web view that shows Accessibility no fields at all: every word
    /// typed there was given up. Only the applications listed here are edited without a field to
    /// read: elsewhere (a game) the Backspaces would do something else.
    static let unreadableBundleIDs: Set<String> = ["com.valvesoftware.steam", "com.valvesoftware.steam.helper"]

    static func isUnreadable(bundleID: String?) -> Bool { unreadableBundleIDs.contains(bundleID ?? "") }

    static func isUnreadable(pid: pid_t) -> Bool {
        isUnreadable(bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    }

    /// The application stands in for a field that cannot be read, so the word is erased by count.
    var standsForField: Bool {
        Self.blind || pressesKeys || Self.isUnreadable(pid: pid) && CFEqual(element, AXUIElementCreateApplication(pid))
    }

    /// The application may be asking for a password without saying so (sudo and ssh in a
    /// terminal): a word is corrected there only once Space ends it, never while it is typed.
    static func hidesPasswords(pid: pid_t) -> Bool { isTerminal(pid: pid) || isUnreadable(pid: pid) }

    /// Open and Save panels run in an AppKit service. Their fields appear in the host
    /// application's AX tree, but keys posted to the host never reach them.
    static let panelServiceBundleIDs: Set<String> = ["com.apple.appkit.xpc.openAndSavePanelService"]

    /// The panel keeps the input source it had when it opened: a layout selected for the
    /// session never reaches its field, so only the words themselves can be corrected there.
    static func takesKeysInPanel(receiver: pid_t, pid: pid_t) -> Bool { receiver != pid }

    /// The process that takes keys for this field: the panel service drawing the window the
    /// field is in, else the application itself. Two AX requests and the whole window list
    /// (several milliseconds): ask once per edit, on the worker, never on main.
    var keyReceiver: pid_t {
        // No panel service process, no panel: the common case costs no AX and no window list.
        guard Self.panelServiceBundleIDs.contains(where: {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
        }) else { return pid }
        var raw: CFTypeRef?
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &raw) == .success,
              let position = raw, CFGetTypeID(position) == AXValueGetTypeID(),
              AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &origin),
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &raw) == .success,
              let extent = raw, CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(unsafeBitCast(extent, to: AXValue.self), .cgSize, &size),
              let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return pid }
        return Self.inputPID(at: CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2), pid: pid,
                             windows: windows) { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    }

    /// The host shows the panel in a window of its own; the service keeps an offscreen window
    /// of the same frame, listed in front of the host's or behind it. Windows come front to
    /// back: the host's topmost visible one under the point holds the field.
    static func inputPID(at point: CGPoint, pid: pid_t, windows: [[String: Any]],
                         bundleID: (pid_t) -> String?) -> pid_t {
        let ordinary = windows.compactMap { window -> (owner: pid_t, frame: CGRect, visible: Bool)? in
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  let owner = window[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return (owner, frame, window[kCGWindowIsOnscreen as String] as? Bool == true)
        }
        guard let host = ordinary.first(where: { $0.owner == pid && $0.visible && $0.frame.contains(point) }),
              let panel = ordinary.first(where: { $0.owner != pid && $0.frame == host.frame
                  && panelServiceBundleIDs.contains(bundleID($0.owner) ?? "") }) else { return pid }
        return panel.owner
    }

    /// Google Docs and Slides draw the document themselves. Keys go to a hidden field that
    /// holds only zero-width placeholders, never the text, so it can be edited only with
    /// keystrokes. Its frame carries a known class, recognised without waiting for a caret.
    var isCanvasTypingTarget: Bool {
        if standsForField { return true }
        guard !showsSuggestions, exposesNoText else { return false }
        var current = element
        for _ in 0..<3 {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
            current = unsafeBitCast(raw, to: AXUIElement.self)
            var classes: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, "AXDOMClassList" as CFString, &classes) == .success,
               (classes as? [String])?.contains("docs-texteventtarget-iframe") == true { return true }
        }
        return false
    }

    /// A text field or area whose value is empty or only invisible placeholders.
    var exposesNoText: Bool {
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        return Self.showsNoText(role: role as? String, characterCount: {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &raw) == .success
            else { return nil }
            return (raw as? NSNumber)?.intValue
        }, value: {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &raw) == .success else { return nil }
            return raw as? String
        })
    }

    /// The count is asked first: a long document is not copied over AX just to be discarded.
    static func showsNoText(role: String?, characterCount: () -> Int?, value: () -> String?) -> Bool {
        guard [kAXTextAreaRole, kAXTextFieldRole].contains(role ?? "") else { return false }
        if let count = characterCount(), count > 16 { return false }
        guard let value = value(), value.utf16.count <= 16 else { return false }
        let invisible: Set<Unicode.Scalar> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}"]
        return value.unicodeScalars.allSatisfy { invisible.contains($0) || $0.properties.isWhitespace }
    }

    var selection: CFRange? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(unsafeBitCast(raw, to: AXValue.self), .cfRange, &range) else { return nil }
        return range
    }

    /// AX selection/value can lag behind already delivered hardware events in a busy
    /// renderer. Confirm the known typed suffix before choosing a word or switching only.
    func waitForCaret(after token: KeyboardMonitor.Token, deadline operationDeadline: TimeInterval? = nil,
                      stillValid: () -> Bool) -> CFRange? {
        // An unsupported field must not consume the entire caret timeout first.
        guard canSelect else { return nil }
        let deadline = min(operationDeadline ?? .infinity, ProcessInfo.processInfo.systemUptime + Self.acknowledgementTimeout)
        var delay: TimeInterval = 0.002 // Back off: each probe is two AX requests to a busy renderer.
        repeat {
            guard ProcessInfo.processInfo.systemUptime < deadline, stillValid(), !IsSecureEventInputEnabled() else { return nil }
            if let caret = caret(after: token) { return caret }
            Thread.sleep(forTimeInterval: delay)
            delay = min(delay * 2, 0.016)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return nil
    }

    /// The caret, if the typed word and what follows it end right there.
    private func caret(after token: KeyboardMonitor.Token) -> CFRange? {
        let count = token.text.utf16.count + token.suffix.utf16.count
        guard let caret = selection, caret.length == 0, caret.location >= count,
              let actual = text(in: CFRange(location: caret.location - count, length: count)),
              WordBoundary.matches(actual, word: token.text, suffix: token.suffix) else { return nil }
        return caret
    }

    private func holds(_ token: KeyboardMonitor.Token) -> Bool { canSelect && caret(after: token) != nil }

    func text(in range: CFRange) -> String? {
        guard range.location >= 0, range.length >= 0, range.length <= 4096 else { return nil }
        var range = range
        guard let value = AXValueCreate(.cfRange, &range) else { return nil }
        var result: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                       value, &result) == .success {
            return result as? String
        }
        // Refuse an unbounded full-document IPC fallback. Exact coordinates stay unchanged.
        var count: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) == .success,
              let number = count as? NSNumber, number.intValue <= 16_384 else { return nil }
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &raw) == .success,
              let string = raw as? String else { return nil }
        return TextSafety.substring(string, location: range.location, length: range.length)
    }

    func isFocused() -> Bool {
        guard let current = Self.focused(pid: pid, typed: true) else { return false }
        return CFEqual(current.element, element)
    }

    private func setSelection(_ range: CFRange) -> Bool {
        var range = range
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    private var canSelect: Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success && settable.boolValue
    }

    typealias EditResult = ReplacementTransaction.Result

    /// 2 → 4 → 8 → 16 ms between AX probes instead of a fixed 4 ms.
    private static func backoff() -> () -> Void {
        var delay: TimeInterval = 0.002
        return {
            Thread.sleep(forTimeInterval: delay)
            delay = min(delay * 2, 0.016)
        }
    }

    /// `receiver` is this field's keyReceiver, read once by the caller.
    func replace(range: CFRange, expected: String, replacement: String,
                 caret: CFRange, stillValid: () -> Bool, commit: () -> Bool,
                 deadline: TimeInterval? = nil, receiver: pid_t) -> EditResult {
        let inputPID = receiver
        return ReplacementTransaction.run(range: range, expected: expected, replacement: replacement, caret: caret,
            stillValid: stillValid, commit: commit, environment: .init(
                selection: { selection }, text: { text(in: $0) }, focused: { isFocused() },
                canSelect: { canSelect }, select: { setSelection($0) },
                insert: { KeyboardMonitor.insertUnicode($0, pid: inputPID) }, pause: Self.backoff(), deadline: deadline))
    }
}
