import Foundation
import SwitchCore

/// Types an edit on the virtual keyboard: Backspaces, then the replacement pressed with the
/// keys of its layout. Linux has no way to post text, so this is how every edit is made —
/// the same way the Mac edition types into Screen Sharing (AppModel.typeOnRemoteScreen).
public protocol Typist: AnyObject {
    /// Waits until the keys already forwarded have reached the desktop.
    func settle()
    func erase(_ count: Int)
    func press(_ strokes: [KeyboardLayout.KeyStroke])
    func pause()
}

/// The Linux counterpart of AppModel in its keystroke ("blind") mode: the same decisions
/// through Detector, the same receipts for a Shift undo and the same layout cycle.
/// YASNO_TRACE=1: decisions (not the text of other words) to standard error, for testing.
let tracing = ProcessInfo.processInfo.environment["YASNO_TRACE"] == "1"
func trace(_ message: @autoclosure () -> String) {
    guard tracing else { return }
    FileHandle.standardError.write(Data(("[yasno] " + message() + "\n").utf8))
}

public final class Engine {
    struct Lead { var typed = "", read = "" }

    public struct Receipt {
        let original: String
        let replacement: String
        let sourceID: String
        let layoutID: String
        let cycle: LayoutCycle?
        var live = false
        /// The words before the last one that the same edit read in the other layout.
        var lead = Lead()
        var physicalKeys: [KeyboardLayout.KeyStroke]? = nil
        var keystrokes: (suffix: String, revision: UInt64)? = nil
        let app: String
    }

    public let queue: DispatchQueue
    let worker = DispatchQueue(label: "yasno.analysis", qos: .userInitiated)
    public let hub: InputHub
    public let monitor: WordMonitor
    let settings: Settings
    let typist: Typist
    public var backend: LayoutBackend?
    private(set) lazy var detector = Detector()
    private let loadedLock = NSLock()
    private var loaded = false
    var detectorLoaded: Bool { loadedLock.lock(); defer { loadedLock.unlock() }; return loaded }

    public private(set) var layouts: [KeyboardLayout] = []
    private(set) var specs: [LayoutSpec] = []
    private var ignored: Set<String> = []
    private var automaticSource: String?
    private var lastSource = ""
    private(set) var receipt: Receipt?
    private var typingTask: DispatchWorkItem?
    private var pendingTypingToken: WordMonitor.Token?
    private var pauseTask: DispatchWorkItem?
    public private(set) var corrections = 0
    public private(set) var detail = ""
    public var onChange: (() -> Void)?
    /// The application that has the keys, cached by refresh() and at each word start.
    private(set) var activeApp: (id: String, name: String)?
    public var monitoringAllowed: () -> Bool = { true }
    public private(set) var secureInput = false
    private var allowed = false
    /// The layout as the desktop reported it when the word being typed began.
    private var wordStartSource = ""

    public init(hub: InputHub, typist: Typist, settings: Settings, backend: LayoutBackend?,
                queue: DispatchQueue = DispatchQueue(label: "yasno.engine", qos: .userInteractive)) {
        self.hub = hub; self.typist = typist; self.settings = settings; self.backend = backend; self.queue = queue
        monitor = WordMonitor(hub: hub)
        monitor.onToken = { [weak self] in self?.process($0) }
        monitor.onProgress = { [weak self] in self?.progress($0) }
        monitor.onManual = { [weak self] in self?.manual(after: $0) }
        monitor.onCancelAnalysis = { [weak self] in self?.cancelTypingTask() }
        monitor.currentSourceID = { [weak self] in self?.wordStartSource ?? "" }
        monitor.currentApp = { [weak self] in self?.activeApp?.id ?? "" }
        monitor.onWordStart = { [weak self] in
            guard let self, let state = self.backend?.state() else { return }
            self.wordStartSource = self.id(at: state.index)
            self.noteApp(state.app)
            // A password entry opened since the last refresh is known before its first key.
            self.setSecure(state.secure)
            self.apply(allowed: self.allowed)
        }
        monitor.secureInput = { [weak self] in self?.secureInput ?? false }
        hub.observe = { [weak self] event, sequence, boundary in
            guard let self else { return }
            self.queue.async {
                if sequence > 0 { self.hub.markObserved(sequence) }
                self.monitor.receive(event)
                if let boundary { self.hub.finishBoundary(boundary) }
            }
        }
        hub.onStall = { [weak self] in
            self?.queue.async {
                self?.receipt = nil
                self?.monitor.reset(reason: "input held too long and released")
                Diagnostics.note("stall")
                self?.setDetail("Ввод был задержан и отпущен без исправления.")
            }
        }
        updateIgnored()
        KeyboardLayout.selector = { [weak self] layout in self?.selectLayout(layout) ?? false }
        KeyboardLayout.currentProvider = { [weak self] in self?.currentID() ?? "" }
        KeyboardLayout.installedProvider = { [weak self] in self?.layouts ?? [] }
    }

    /// Parses the dictionaries on the worker, as the Mac app does at launch.
    public func loadDetector(completion: (() -> Void)? = nil) {
        worker.async { [self] in
            _ = detector
            loadedLock.lock(); loaded = true; loadedLock.unlock()
            completion?()
        }
    }

    func updateIgnored() {
        ignored = Set(settings.values.ignoredWords.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map { $0.lowercased() })
    }

    private func setDetail(_ text: String) { detail = text; onChange?() }

    // MARK: Layouts

    /// Engine queue. Reads the desktop's layout list; true when it changed.
    @discardableResult public func reloadLayouts() -> Bool {
        let next = backend?.layouts() ?? []
        guard next != specs || layouts.isEmpty && !next.isEmpty else { return false }
        specs = next
        var built: [KeyboardLayout] = []
        for spec in next {
            guard let layout = XkbTables.layout(spec), !built.contains(where: { $0.id == layout.id }) else { continue }
            built.append(layout)
        }
        layouts = built
        monitor.layouts = built
        monitor.reset(reason: "layout list changed")
        Diagnostics.note("layouts", ["layouts": next.map { ["id": $0.id] }, "built": built.map(\.id)])
        return true
    }

    /// At launch, as on the Mac: a Cyrillic layout selected now is the preferred one until the
    /// user picks another, so an ambiguous Russian/Ukrainian word follows it.
    public func adoptCurrentCyrillic() {
        let id = currentID()
        lastSource = id
        monitor.syncSource(id)
        if settings.values.lastManualCyrillic == nil, let layout = layouts.first(where: { $0.id == id }),
           layout.languages.contains(where: { $0 == .russian || $0 == .ukrainian }) {
            settings.update { $0.lastManualCyrillic = id }
        }
    }

    public var layoutNames: String { layouts.map(\.name).joined(separator: " · ") }

    /// Any thread: the layout as the desktop reports it, for traces.
    func currentIDSafe() -> String {
        guard let index = backend?.currentIndex(), index >= 0, index < specs.count else { return "?" }
        return specs[index].id
    }

    func currentID() -> String { id(at: backend?.currentIndex()) }

    private func id(at index: Int?) -> String {
        guard let index, index >= 0, index < specs.count else { return "" }
        return specs[index].id
    }

    @discardableResult func selectLayout(_ target: KeyboardLayout) -> Bool {
        guard let index = specs.firstIndex(where: { $0.id == target.id }), let backend else { return false }
        automaticSource = target.id
        guard backend.select(index: index), backend.currentIndex() == index else {
            automaticSource = nil; return false
        }
        lastSource = target.id
        monitor.syncSource(target.id)
        return true
    }

    private func noteApp(_ app: (id: String, name: String)?) {
        guard let app else { return }
        if app.id != activeApp?.id {
            Diagnostics.note("app", ["app": app.id, "name": app.name, "previous": activeApp?.id ?? "",
                                     "excluded": settings.isExcluded(app.id), "monitoring": monitor.enabled])
        }
        activeApp = app
    }

    /// Nil (the desktop did not answer) leaves it as it was: a locked screen stays one.
    private func setSecure(_ secure: Bool?) {
        guard let secure, secureInput != secure else { return }
        secureInput = secure
        Diagnostics.setSecure(secure)
    }

    /// Engine queue. Follows the desktop between words: the layout, the application that has the
    /// keys and a password entry come in one answer. The list of layouts, which changes when the
    /// user edits the system settings, is another question and is asked less often.
    public func refresh(layoutList: Bool = true) {
        var state = backend?.state()
        if layoutList || layouts.count < 2 || (state?.index).map({ $0 >= specs.count }) == true, reloadLayouts() {
            state = backend?.state()
        }
        sourceChanged(to: id(at: state?.index))
        noteApp(state?.app)
        setSecure(state?.secure)
    }

    /// Engine queue. A layout the user picked (not one Yasno selected) becomes the preferred
    /// Cyrillic layout for this application and in general, as on the Mac.
    public func sourceChanged() { sourceChanged(to: currentID()) }

    private func sourceChanged(to id: String) {
        guard id != lastSource else { if id == automaticSource { automaticSource = nil }; return }
        let programmatic = id == automaticSource
        lastSource = id; automaticSource = nil
        monitor.syncSource(id)
        guard !programmatic, let layout = layouts.first(where: { $0.id == id }),
              layout.languages.contains(where: { $0 == .russian || $0 == .ukrainian }) else { return }
        let app = activeApp?.id ?? ""
        settings.update { values in
            if !app.isEmpty { values.preferredLayouts[app] = id }
            values.lastManualCyrillic = id
        }
    }

    // MARK: Typing

    private func cancelTypingTask() {
        typingTask?.cancel(); typingTask = nil; pendingTypingToken = nil
        pauseTask?.cancel(); pauseTask = nil
    }

    private func progress(_ token: WordMonitor.Token) {
        if token.liveConverted { cancelTypingTask(); updateLiveReceipt(token); return }
        receipt = nil
        pendingTypingToken = token
        pauseTask?.cancel(); pauseTask = nil
        // A short word, or one close to a native word, switches only at its end. A search field
        // gives it no Space: once typing stops on it, it is checked as complete.
        if token.text.count >= 2 {
            let task = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pauseTask = nil
                self.process(token, whileTyping: true, paused: true)
            }
            pauseTask = task
            queue.asyncAfter(deadline: .now() + 0.6, execute: task)
        }
        guard typingTask == nil, token.text.count >= 4 else { return }
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.typingTask = nil
            guard let latest = self.pendingTypingToken else { return }
            self.pendingTypingToken = nil
            self.process(latest, whileTyping: true)
        }
        typingTask = task
        queue.asyncAfter(deadline: .now() + 0.035, execute: task)
    }

    private func updateLiveReceipt(_ token: WordMonitor.Token) {
        guard !token.text.isEmpty else { receipt = nil; return }
        guard let previous = receipt, previous.live, previous.cycle == nil, previous.app == token.app,
              previous.layoutID == token.sourceID,
              let origin = layouts.first(where: { $0.id == previous.sourceID }),
              let current = layouts.first(where: { $0.id == token.sourceID }) else { return }
        let original: String, text = previous.lead.read + token.text
        if text.hasPrefix(previous.replacement),
           let tail = current.convert(String(text.dropFirst(previous.replacement.count)), to: origin) {
            original = previous.original + tail
        } else if previous.replacement.hasPrefix(text), previous.original.count == previous.replacement.count {
            original = String(previous.original.prefix(text.count))
        } else { receipt = nil; return }
        receipt = Receipt(original: original, replacement: text, sourceID: previous.sourceID,
                          layoutID: previous.layoutID, cycle: nil, live: true, lead: previous.lead, app: previous.app)
    }

    private func request(for token: WordMonitor.Token, source: KeyboardLayout, whileTyping: Bool, paused: Bool = false) -> CorrectionRequest {
        let values = settings.values
        return CorrectionRequest(text: token.text, source: source, layouts: layouts, ignored: ignored,
                                 preferredTargetID: values.preferredLayouts[token.app] ?? values.lastManualCyrillic,
                                 correctSpelling: values.correctSpelling, whileTyping: whileTyping,
                                 liveConverted: token.liveConverted, paused: paused, run: token.run)
    }

    private func process(_ token: WordMonitor.Token, whileTyping: Bool = false, paused: Bool = false) {
        if !whileTyping {
            cancelTypingTask()
            Diagnostics.note("word", Diagnostics.word(token, live: false, ["name": activeApp?.name ?? "", "current_layout": currentID()]))
        }
        if token.liveConverted {
            updateLiveReceipt(token)
            if whileTyping || !settings.values.correctSpelling {
                if !whileTyping { Diagnostics.note("skipped", Diagnostics.word(token, live: false, ["reason": "already converted while typed"])) }
                return
            }
        } else { receipt = nil }
        guard monitor.enabled, monitor.revision == token.revision,
              let source = layouts.first(where: { $0.id == token.sourceID }) else {
            if !whileTyping {
                let reason = !monitor.enabled ? "monitoring off" : monitor.revision != token.revision ? "newer input" : "layout not known"
                Diagnostics.note("skipped", Diagnostics.word(token, live: false, ["reason": reason, "layouts": layouts.map(\.id)]))
            }
            return
        }
        guard whileTyping else { correct(token, whileTyping: false); return }
        let request = self.request(for: token, source: source, whileTyping: true, paused: paused)
        worker.async { [self] in
            guard monitor.revision == token.revision, detector.mayCorrect(request) else { return }
            queue.async { self.correct(token, whileTyping: true, paused: paused) }
        }
    }

    private func correct(_ token: WordMonitor.Token, whileTyping: Bool, paused: Bool = false) {
        guard monitor.enabled, monitor.revision == token.revision,
              let source = layouts.first(where: { $0.id == token.sourceID }) else { return }
        let request = self.request(for: token, source: source, whileTyping: whileTyping, paused: paused)
        guard detectorLoaded, hub.beginGate(revision: token.revision) else {
            if !whileTyping {
                Diagnostics.note("skipped", Diagnostics.word(token, live: false, [
                    "reason": detectorLoaded ? "another edit in progress" : "dictionaries still loading"]))
            }
            return
        }
        worker.async { [self] in
            defer { queue.async { self.hub.endGate(revision: token.revision) } }
            guard hub.revision == token.revision else { return }
            guard whileTyping || detector.mayCorrect(request) else {
                Diagnostics.note("no_suggestion", Diagnostics.word(token, live: false, [
                    "reason": "dictionaries see no other layout", "spelling": request.correctSpelling]))
                return
            }
            guard var suggestion = detector.correction(request, context: token.context) else {
                Diagnostics.note("no_suggestion", Diagnostics.word(token, live: whileTyping, ["reason": "no correction"]))
                return
            }
            guard suggestion.changesText else { followSentence(to: suggestion.target, after: token); return }
            // Everything typed again needs a key in the other layout.
            if suggestion.leadReplacement.contains(where: { Self.stroke(for: $0, in: suggestion.target, capsLock: false) == nil }) {
                suggestion.dropLead()
            }
            let original = suggestion.lead + token.text, replacement = suggestion.leadReplacement + suggestion.replacement
            guard let edit = Self.keystrokeEdit(for: token, suggestion: suggestion, source: source),
                  hub.revision == token.revision, !secureInput,
                  hub.commitGate(revision: token.revision) else {
                let reason = suggestion.target.id == source.id ? "spelling fix in the same layout (not typed on Linux)"
                    : token.text.count < 2 ? "one letter: converted only by Shift"
                    : secureInput ? "password entry" : "newer input"
                Diagnostics.note("skipped", Diagnostics.word(token, live: whileTyping, [
                    "reason": reason, "replacement": suggestion.replacement, "target": suggestion.target.id]))
                return
            }
            let typed = type(edit, typed: original, suffix: token.suffix, from: source, in: suggestion.target, gate: token.revision)
            Diagnostics.note("edit", Diagnostics.word(token, live: whileTyping, [
                "result": typed ? "success" : "failed", "replacement": replacement, "lead": suggestion.lead, "target": suggestion.target.id,
                "deletions": edit.deletions, "layout_after": currentIDSafe()]))
            queue.sync {
                self.handle(typed, original: original, erased: original, replacement: replacement, sourceID: source.id,
                            target: suggestion.target, live: whileTyping, lead: Lead(typed: suggestion.lead, read: suggestion.leadReplacement),
                            keystrokeSuffix: token.suffix, app: token.app)
            }
        }
    }

    /// Worker, inside the gate: the words typed are right in the other Cyrillic layout too, and
    /// only there make sense together. The text stays, the layout follows.
    private func followSentence(to target: KeyboardLayout, after token: WordMonitor.Token) {
        guard hub.revision == token.revision, !secureInput, hub.commitGate(revision: token.revision) else { return }
        typist.settle()
        let selected = queue.sync { self.selectLayout(target) }
        hub.progress()
        Diagnostics.note("layout_only", Diagnostics.word(token, live: false, ["target": target.id, "selected": selected]))
        if selected { queue.async { self.setDetail("Раскладка: \(target.name), по языку фразы.") } }
    }

    /// As AppModel.keystrokeEdit in its blind mode: only layout changes are typed, and a lone
    /// letter (a shortcut on a canvas, a shell command) is converted only by Shift.
    static func keystrokeEdit(for token: WordMonitor.Token, suggestion: Suggestion, source: KeyboardLayout) -> KeystrokeEdit? {
        guard suggestion.target.id != source.id, token.text.count > 1 else { return nil }
        return KeystrokeEdit(typed: suggestion.lead + token.text, replacement: suggestion.leadReplacement + suggestion.replacement,
                             suffix: token.suffix)
    }

    /// Worker, inside a committed gate. Selects the target layout, erases and presses the
    /// replacement with its keys. The layout comes first: if it cannot be selected nothing has
    /// been erased. Before erasing and before typing the gate must still be this edit's: a slow
    /// gnome-shell can let the watchdog release held keys, and typing on would mix the user's
    /// keys into the middle of the edit.
    func type(_ edit: KeystrokeEdit, typed: String, suffix: String, from origin: KeyboardLayout, in target: KeyboardLayout,
              gate: UInt64) -> Bool {
        let caps = hub.capsLock
        let strokes = edit.insertion.compactMap { Self.stroke(for: $0, in: target, capsLock: caps) }
        trace("type: erase \(edit.deletions) of \(typed.debugDescription)+\(suffix.debugDescription), insert \(edit.insertion.debugDescription) in \(target.id), current \(currentIDSafe())")
        guard strokes.count == edit.insertion.count else { return false }
        typist.settle()
        var selected = false
        var switched = false
        queue.sync {
            if self.currentID() == target.id { selected = true } else { selected = self.selectLayout(target); switched = selected }
        }
        hub.progress()
        trace("type: selected \(selected), now \(currentIDSafe())")
        guard selected else {
            Diagnostics.note("layout_not_selected", ["target": target.id, "current": currentIDSafe(),
                                                     "backend": backend?.name ?? "none", "erased": false])
            return false
        }
        guard hub.ownsGate(revision: gate) else {
            Diagnostics.note("skipped", ["reason": "input released while the layout was selected: nothing erased",
                                         "target": target.id])
            if switched { queue.sync { _ = self.selectLayout(origin) } }
            return false
        }
        typist.erase(edit.deletions)
        hub.progress()
        // Erased already: the replacement is typed even if the gate went meanwhile, since
        // leaving the word erased would be worse. Erasing is a few ms per key, far below the watchdog.
        typist.pause()
        typist.press(strokes)
        hub.progress()
        return true
    }

    /// The key and Shift state that type this character with Caps Lock as it is now.
    static func stroke(for character: Character, in layout: KeyboardLayout, capsLock: Bool) -> KeyboardLayout.KeyStroke? {
        guard let stroke = layout.stroke(for: character) else { return nil }
        guard capsLock else { return stroke }
        for shift in [stroke.shift, !stroke.shift] where layout.character(key: stroke.key, shift: shift, capsLock: true) == String(character) {
            return KeyboardLayout.KeyStroke(key: stroke.key, shift: shift, capsLock: true)
        }
        return stroke
    }

    /// `erased` is what was on screen before `replacement` was typed in its place.
    private func handle(_ success: Bool, original: String, erased: String, replacement: String, sourceID: String,
                        target: KeyboardLayout, cycle: LayoutCycle? = nil, live: Bool = false, lead: Lead = Lead(),
                        physicalKeys: [KeyboardLayout.KeyStroke]? = nil, keystrokeSuffix: String, app: String) {
        guard success else { setDetail("Не удалось переключить раскладку для замены."); return }
        if !live {
            monitor.reset(keepingContext: true)
            monitor.noteEdit(erased: erased, replacement: replacement, suffix: keystrokeSuffix)
        } else if !lead.typed.isEmpty {
            // The word itself is still being typed.
            monitor.noteEdit(erased: lead.typed, replacement: lead.read, suffix: "")
        }
        corrections += 1
        receipt = Receipt(original: original, replacement: replacement, sourceID: sourceID, layoutID: target.id, cycle: cycle,
                          live: live, lead: lead, physicalKeys: physicalKeys, keystrokes: (keystrokeSuffix, monitor.revision), app: app)
        if cycle != nil {
            guard selectManually(target, app: app) else { return }
        } else if currentID() != target.id, !selectLayout(target) {
            Diagnostics.note("layout_not_selected", ["target": target.id, "current": currentID(), "after_edit": true])
            setDetail("Текст исправлен, но раскладку переключить не удалось."); return
        }
        if live { monitor.resumeAfterLiveCorrection(text: String(replacement.dropFirst(lead.read.count)), sourceID: target.id, app: app) }
        receipt?.keystrokes?.revision = monitor.revision
        setDetail(cycle == nil ? "Исправлено. Короткий Shift — отменить." : "Раскладка: \(target.name). Ещё короткий Shift — следующий язык.")
    }

    @discardableResult private func selectManually(_ target: KeyboardLayout, app: String) -> Bool {
        guard currentID() == target.id || selectLayout(target) else {
            setDetail("Не удалось включить раскладку \(target.name)."); return false
        }
        if target.languages.contains(.russian) || target.languages.contains(.ukrainian) {
            settings.update { values in
                if !app.isEmpty { values.preferredLayouts[app] = target.id }
                values.lastManualCyrillic = target.id
            }
        }
        return true
    }

    private func switchLayoutOnly(sourceID: String, app: String) {
        let ordered = KeyboardLayout.cycleOrder(layouts)
        let cycle = LayoutCycle(layoutIDs: ordered.map(\.id))
        guard let nextID = cycle.next(after: sourceID), let target = ordered.first(where: { $0.id == nextID }) else { return }
        receipt = nil
        if selectManually(target, app: app) { setDetail("Раскладка: \(target.name).") }
    }

    // MARK: Shift

    private func manual(after expectedToken: WordMonitor.Token?) {
        trace("shift: token \(expectedToken?.text.debugDescription ?? "nil") suffix \(expectedToken?.suffix.debugDescription ?? "nil"), receipt \(receipt.map { "\($0.original)->\($0.replacement)" } ?? "nil"), enabled \(monitor.enabled)")
        cancelTypingTask()
        guard monitor.enabled else { return }
        sourceChanged()
        let revision = monitor.revision, layouts = self.layouts, receipt = self.receipt
        let sourceID = currentID()
        let app = activeApp?.id ?? ""
        let preferredID = settings.values.preferredLayouts[app] ?? settings.values.lastManualCyrillic
        guard hub.beginGate(revision: revision) else { trace("shift: gate refused"); return }
        worker.async { [self] in
            defer { queue.async { self.hub.endGate(revision: revision) } }
            if !manualByKeystrokes(expectedToken: expectedToken, receipt: receipt, revision: revision, sourceID: sourceID,
                                   layouts: layouts, preferredID: preferredID, app: app), expectedToken == nil {
                queue.sync {
                    guard self.monitor.revision == revision, self.monitor.enabled, !self.secureInput else { return }
                    self.switchLayoutOnly(sourceID: sourceID, app: app)
                }
            }
        }
    }

    /// Worker, inside the gate: AppModel.manualByKeystrokes. Undo or cycle the last edit while
    /// nothing was typed since, else convert the word just typed. False: nothing to convert.
    private func manualByKeystrokes(expectedToken: WordMonitor.Token?, receipt: Receipt?, revision: UInt64, sourceID: String,
                                    layouts: [KeyboardLayout], preferredID: String?, app: String) -> Bool {
        func type(_ edit: KeystrokeEdit?, typed: String, suffix: String, from origin: KeyboardLayout, in layout: KeyboardLayout) -> Bool {
            guard let edit, hub.revision == revision, !secureInput, hub.commitGate(revision: revision) else {
                trace("shift: no edit \(edit == nil) revision \(hub.revision) vs \(revision)"); return false
            }
            return self.type(edit, typed: typed, suffix: suffix, from: origin, in: layout, gate: revision)
        }
        let current = layouts.first(where: { $0.id == sourceID })
        if let receipt, let keystrokes = receipt.keystrokes, receipt.app == app,
           expectedToken.map({ $0.text == receipt.original.dropFirst(receipt.lead.typed.count)
                                   || $0.text == receipt.replacement.dropFirst(receipt.lead.read.count) }) ?? (revision == keystrokes.revision &+ 1) {
            let suffix = expectedToken?.suffix ?? keystrokes.suffix
            guard let origin = layouts.first(where: { $0.id == receipt.sourceID }), let current else { return true }
            if let cycle = receipt.cycle {
                guard sourceID == receipt.layoutID, let nextID = cycle.next(after: sourceID),
                      let target = layouts.first(where: { $0.id == nextID }),
                      let converted = target.id == origin.id ? receipt.original
                          : detector.convertTextManually(receipt.original, source: origin, target: target, physicalKeys: receipt.physicalKeys),
                      type(KeystrokeEdit(typed: receipt.replacement, replacement: converted, suffix: suffix),
                           typed: receipt.replacement, suffix: suffix, from: current, in: target) else { return true }
                queue.sync {
                    self.handle(true, original: receipt.original, erased: receipt.replacement, replacement: converted,
                                sourceID: receipt.sourceID, target: target,
                                cycle: cycle, physicalKeys: receipt.physicalKeys, keystrokeSuffix: suffix, app: app)
                }
                return true
            }
            guard type(KeystrokeEdit(typed: receipt.replacement, replacement: receipt.original, suffix: suffix),
                       typed: receipt.replacement, suffix: suffix, from: current, in: origin) else { return true }
            queue.sync {
                let compatible = KeyboardLayout.cycleOrder(layouts).filter { origin.convert(receipt.original, to: $0) != nil }
                self.receipt = Receipt(original: receipt.original, replacement: receipt.original, sourceID: receipt.sourceID,
                                       layoutID: receipt.sourceID, cycle: LayoutCycle(layoutIDs: compatible.map(\.id)),
                                       keystrokes: (suffix, self.monitor.revision), app: app)
                _ = self.selectManually(origin, app: app)
                if receipt.live, suffix.isEmpty {
                    if !receipt.lead.typed.isEmpty {
                        self.monitor.noteEdit(erased: receipt.lead.read, replacement: receipt.lead.typed, suffix: "")
                    }
                    self.monitor.resumeAfterLiveCorrection(text: String(receipt.original.dropFirst(receipt.lead.typed.count)),
                                                           sourceID: origin.id, app: app)
                } else {
                    self.monitor.noteEdit(erased: receipt.replacement, replacement: receipt.original, suffix: suffix)
                }
                self.receipt?.keystrokes?.revision = self.monitor.revision
                self.setDetail("Замена отменена.")
            }
            return true
        }
        guard let token = expectedToken, token.app == app, token.sourceID == sourceID, !token.text.isEmpty,
              let source = current else { return expectedToken != nil }
        guard let candidate = detector.convertManually(token.text, source: source, layouts: layouts,
                                                       preferredTargetID: preferredID, physicalKeys: token.physicalKeys),
              type(KeystrokeEdit(typed: token.text, replacement: candidate.replacement, suffix: token.suffix),
                   typed: token.text, suffix: token.suffix, from: source, in: candidate.target) else { return true }
        let compatible = KeyboardLayout.cycleOrder(layouts).filter { source.convert(token.text, to: $0) != nil }
        let cycle = LayoutCycle(layoutIDs: compatible.map(\.id), startingID: sourceID, firstTargetID: candidate.target.id)
        queue.sync {
            self.handle(true, original: token.text, erased: token.text, replacement: candidate.replacement, sourceID: sourceID,
                        target: candidate.target,
                        cycle: cycle, physicalKeys: token.physicalKeys, keystrokeSuffix: token.suffix, app: app)
        }
        return true
    }

    // MARK: State

    /// Engine queue. Applies settings and the desktop state to the monitor.
    public func apply(allowed: Bool) {
        self.allowed = allowed
        let app = activeApp?.id ?? ""
        let excluded = settings.isExcluded(app)
        let enabled = allowed && settings.values.enabled && !secureInput && !excluded && layouts.count >= 2 && !hub.isFaulted
        if monitor.enabled != enabled {
            Diagnostics.note("monitor", ["enabled": enabled, "allowed": allowed, "switched_on": settings.values.enabled,
                                         "secure": secureInput, "app": app, "excluded": excluded,
                                         "layouts": layouts.count, "faulted": hub.isFaulted])
            trace("monitoring \(enabled): allowed \(allowed) enabled \(settings.values.enabled) secure \(secureInput) app \(app.debugDescription) excluded \(excluded) layouts \(layouts.count) faulted \(hub.isFaulted)")
        }
        monitor.enabled = enabled
        hub.lock.lock(); hub.accepting = enabled; hub.lock.unlock()
    }

    public func refreshApp() { noteApp(backend?.focusedApplication()) }
    public var currentAppID: String { activeApp?.id ?? "" }
    public var currentAppName: String { activeApp?.name ?? "" }
}
