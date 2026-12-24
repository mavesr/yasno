import Cocoa
import Carbon
import SwitchCore

final class KeyboardMonitor {
    static let editTag: Int64 = 0x5941534E4F45
    struct Token {
        let text: String
        let suffix: String
        let sourceID: String
        let pid: pid_t
        let revision: UInt64
        var liveConverted = false
        var physicalKeys: [KeyboardLayout.KeyStroke]? = nil
        /// The application reported a focus change while this word was typed, so some of its
        /// keys may have gone to another field. An exact replacement verifies the text at the
        /// caret first; an edit that erases by count cannot and must not use this word.
        var focusMoved = false
        /// The words typed right before this one on the same layout, with the spaces after them.
        var run = ""
        /// A focus change was reported since the run began: its words may be in another field.
        var runMoved = false
    }
    var onToken: ((Token) -> Void)?
    var onProgress: ((Token) -> Void)?
    var onManual: ((Token?) -> Void)?
    var onFault: (() -> Void)?
    /// A capture was released by a watchdog or a disabled tap, and interception continues.
    var onRecovered: (() -> Void)?
    var onCancelAnalysis: (() -> Void)?
    private var hasFaulted = false // Access under lock, including tap-side reads.
    var faulted: Bool { lock.lock(); defer { lock.unlock() }; return hasFaulted }
    // Layout tables, token and application state belong to main. Only gate/replay
    // routing crosses the tap/worker boundary and every such field is under lock.
    private var activeLayouts: [KeyboardLayout] = [] { didSet { publishReplayLayout() } }
    var layouts: [KeyboardLayout] {
        get { dispatchPrecondition(condition: .onQueue(.main)); return activeLayouts }
        set { dispatchPrecondition(condition: .onQueue(.main)); activeLayouts = newValue }
    }
    private var acceptingInput = false
    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return acceptingInput }
        set {
            dispatchPrecondition(condition: .onQueue(.main))
            lock.lock(); let changed = acceptingInput != newValue; acceptingInput = newValue
            if !newValue { boundaryShiftGesture.reset() }
            lock.unlock()
            if changed && !newValue { reset() }
        }
    }
    private var tap: CFMachPort? { didSet { lock.lock(); activeTap = tap; lock.unlock() } }
    private var activeTap: CFMachPort? // Under lock; the tap thread re-enables a disabled tap.
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop? // Under lock; only for terminal shutdown.
    private var stopped = false
    private var token = ""
    private var physicalKeys: [KeyboardLayout.KeyStroke]? = []
    private var completedToken: Token?
    /// What was typed before the word since the caret was last moved or the layout changed.
    private var run = ""
    private var runMoved = false
    static let runLimit = 200
    private var liveConverted = false
    private var composing = false // A dead key was typed in this word: the field shows other text than the keys.
    private var sourceID = "" { didSet { publishReplayLayout() } }
    private var pid: pid_t = 0
    private var shiftGesture = ShiftTapGesture()
    private var scrolledSinceShift = false // Under lock: the user scrolled after the last physical Shift press.
    private var shiftChords: [UInt64] = [] // Under lock: Shift releases that ended a Shift+scroll, until main observes them.
    private var boundaryShiftGesture = ShiftTapGesture() // Tap-side reservation only; under lock.
    private let lock = NSLock()
    private var generation: UInt64 = 0
    /// Revisions connected by focus notifications alone: no key, click or reset between them.
    private var focusOnly: (from: UInt64, to: UInt64) = (0, 0)
    private var gated = false
    // The tap reserves a boundary before the main queue can process it. Otherwise a
    // blocked UI thread lets later keys reach a temporarily selected word.
    private var boundaryReserved = false
    private var boundaryCancelled = false
    private var boundaryID: UInt64 = 0 // The latest reservation; its main block clears its own cancellation.
    private var committing = false
    private var draining = false
    private var replayInFlight = false
    private var replaySequence: UInt64 = 0
    private var replayAcknowledgements = 0
    // Captured input must never depend on the main queue being alive. Every gate/replay
    // step records progress; the tap releases input itself once progress stalls.
    private var lastProgress: UInt64 = 0
    private var gateOwner: UInt64?
    private var replayLayout: KeyboardLayout? // Snapshot of the selected layout for tap-side release.
    /// The layout Ясно has just selected. The application in front hears of it a moment later and
    /// reads the keys that come first in the old one («привtт»), so they carry their text for a while.
    private var settling: (layout: KeyboardLayout, until: UInt64)? // Under lock.
    static let settleTime: UInt64 = 500_000_000
    private var recentFailures: [UInt64] = [] // Main only.
    // A tap-side release or a disabled tap reports to main once. Until failOpen runs, later
    // releases belong to the same stall and must not count as separate failures.
    private var failureQueued = false // Under lock.
    private var faultCount = 0 // Main only; consecutive faults lengthen the cool-down.
    private var lastFault: UInt64? // Main only.
    private let captureTimeout: UInt64
    private let failureWindow: UInt64 = 60_000_000_000
    private let failureBudget: Int
    private let clock: () -> UInt64
    // Key-up is safe to deliver while AX is editing; delaying it turns a short
    // physical press into a long press and can summon the system accent picker.
    // Not while a repeat of that key is queued or on its way back: it would never be released.
    private var deliveredKeys: Set<Int64> = []
    private var replayedDowns: [Int64: CGEvent] = [:] // Prepared down metadata, under lock.
    private var replaysInFlight: Set<Int64> = [] // Downs posted by drainNext, not yet back at the tap; under lock.
    private let replaySource = CGEventSource(stateID: .privateState)
    private var pending: [CGEvent] = []
    private let replayTag: Int64 = 0x5941534E4F
    private let releaseTag: Int64 = 0x5941534E4F52 // Observed physical release, not a replay acknowledgement.
    private let postEvent: (CGEvent) -> Void
    private let currentSourceID: () -> String
    private let currentPID: () -> pid_t
    private var focusMovedDuringWord = false // Main only; see Token.focusMoved.
    private let secureInputEnabled: () -> Bool

    init(postEvent: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) },
         currentSourceID: @escaping () -> String = KeyboardLayout.currentID,
         currentPID: @escaping () -> pid_t = { AccessibleEditor.typingApplication()?.processIdentifier ?? 0 },
         secureInputEnabled: @escaping () -> Bool = { IsSecureEventInputEnabled() },
         captureTimeout: TimeInterval = 1.0, failureBudget: Int = 3,
         clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.postEvent = postEvent
        self.captureTimeout = UInt64(max(captureTimeout, 0.05) * 1_000_000_000)
        self.failureBudget = max(failureBudget, 1)
        self.clock = clock
        self.currentSourceID = currentSourceID
        self.currentPID = currentPID
        self.secureInputEnabled = secureInputEnabled
        if let replaySource { EventReplay.allowLocalInput(replaySource) }
    }

    var revision: UInt64 { lock.lock(); defer { lock.unlock() }; return generation }
    var hasPendingInput: Bool {
        lock.lock(); defer { lock.unlock() }
        return gated || draining || boundaryReserved || replayInFlight || !pending.isEmpty
    }
    var running: Bool { tap != nil }

    /// Hold physical input briefly while an exact AX edit is committed. Replay in order so
    /// typing during the replacement cannot overwrite a temporarily selected word.
    func beginGate(revision: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // A queued failure report means captured input was already released behind this
        // revision's back; failOpen resets everything right after.
        guard !hasFaulted, !failureQueued, generation == revision, !gated, !boundaryCancelled else { return false }
        boundaryReserved = false
        gated = true
        committing = false
        gateOwner = revision
        lastProgress = clock()
        return true
    }

    /// Nothing was typed or clicked since `revision`; the focus may have been announced elsewhere.
    /// A web field that shows suggestions announces each one while the user types, and that must
    /// not stop an edit which reads the field and checks its focus at every step. An edit made
    /// blind needs the revision itself.
    func noInputSince(_ revision: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return isCurrent(revision, allowingFocus: true)
    }

    /// Caller holds lock.
    private func isCurrent(_ revision: UInt64, allowingFocus: Bool) -> Bool {
        generation == revision
            || allowingFocus && generation == focusOnly.to && (focusOnly.from...focusOnly.to).contains(revision)
    }

    func commitGate(revision: UInt64, focusVerified: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard gated, isCurrent(revision, allowingFocus: focusVerified) else { return false }
        committing = true
        lastProgress = clock()
        return true
    }

    func syncSource(_ id: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock(); if settling?.layout.id != id { settling = nil }; lock.unlock()
        guard sourceID != id else { return }
        reset()
        sourceID = id
    }

    /// Ясно itself selected this layout, a moment ago.
    func layoutSelected(_ id: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let layout = activeLayouts.first(where: { $0.id == id }) else { return }
        lock.lock(); settling = (layout, clock() &+ Self.settleTime); lock.unlock()
    }

    func syncApplication(_ newPID: pid_t) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard pid != newPID else { return }
        if !token.isEmpty {
            Trace.switching.info("application changed mid-word: \(self.token.count) keys dropped, pid \(self.pid) → \(newPID)")
            Diagnostics.note("word_dropped", ["reason": "application changed mid-word", "text": token, "pid": Int(pid), "new_pid": Int(newPID)])
        }
        reset()
        pid = newPID
    }

    /// Keys of the word being typed, for diagnostics. Main only.
    var pendingCount: Int {
        dispatchPrecondition(condition: .onQueue(.main))
        return token.count
    }

    /// The application announced its focused element or window. After coming to the front an
    /// application does so 60–300 ms after the activation notification, often once the user has
    /// started typing: those keys went to the field that has the focus now. The word is kept and
    /// marked (see Token.focusMoved); a word already finished is no longer at the caret, and
    /// work in flight for the old focus is invalidated unless it verifies the field (noInputSince).
    func focusChanged() {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock()
        if focusOnly.to != generation { focusOnly.from = generation }
        generation &+= 1
        focusOnly.to = generation
        lock.unlock()
        completedToken = nil
        if !token.isEmpty { focusMovedDuringWord = true }
        if !run.isEmpty { runMoved = true }
        onCancelAnalysis?()
    }

    /// Pass the revision given to beginGate. A gate already released by the watchdog
    /// must not end a newer gate when the stalled worker finally finishes.
    func endGate(revision: UInt64? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock()
        if let revision, gateOwner != revision { lock.unlock(); return }
        gated = false; committing = false; gateOwner = nil
        lastProgress = clock()
        draining = !hasFaulted
        let canDrain = !hasFaulted
        lock.unlock()
        if canDrain { drainNext() }
    }

    /// Keep physical input queued until each older replay has re-entered our tap. Posting
    /// a whole batch and immediately opening the gate lets new HID events overtake it.
    private func drainNext() {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock()
        guard !hasFaulted, !gated, !replayInFlight else { lock.unlock(); return }
        guard !pending.isEmpty else { draining = false; lock.unlock(); return }
        // A queued Tab leaves the field, as a physical one does: finish the word before it
        // while the Tab is still held. A gate opened for that word resumes the drain later.
        if pending[0].type == .keyDown, pending[0].getIntegerValueField(.keyboardEventKeycode) == 48, !token.isEmpty,
           let tab = pending[0].copy() {
            lock.unlock()
            receive(.keyDown, tab)
            drainNext()
            return
        }
        let event = pending.removeFirst()
        var batch = [event]
        // Post an already complete physical press together. Waiting for the UI
        // queue between down and up can extend the press by an arbitrary AX stall.
        if event.type == .keyDown {
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            // Overlapping typing can put another key's down between this down/up.
            // Releases may pass those queued presses, but never another press of
            // the same key. Character-producing downs retain their exact order.
            if let index = pending.firstIndex(where: {
                ($0.type == .keyDown || $0.type == .keyUp) && $0.getIntegerValueField(.keyboardEventKeycode) == key
            }), pending[index].type == .keyUp {
                batch.append(pending.remove(at: index))
            }
        }
        draining = true; replayInFlight = true; replaySequence &+= 1
        replayAcknowledgements = batch.count
        for item in batch where item.type == .keyDown { replaysInFlight.insert(item.getIntegerValueField(.keyboardEventKeycode)) }
        lastProgress = clock()
        let sequence = replaySequence
        let layout = replayLayout
        lock.unlock()
        for item in batch {
            prepare(item, tag: replayTag, layout: layout)
            postEvent(item)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let missing = self.replayInFlight && self.replaySequence == sequence && !self.failureQueued
            if missing { self.failureQueued = true }
            self.lock.unlock()
            guard missing else { return }
            self.failOpen()
        }
    }

    private func publishReplayLayout() {
        let layout = activeLayouts.first { $0.id == sourceID }
        lock.lock(); replayLayout = layout; lock.unlock()
    }

    /// Safe on any thread: the layout is an immutable snapshot taken under lock.
    private func prepare(_ event: CGEvent, tag: Int64, layout: KeyboardLayout?) {
        // A captured event belongs to another event source: mutating its userData field
        // alone can silently retain the original tag. Give the copy our own source.
        if let replaySource { EventReplay.rebind(event, source: replaySource, tag: tag) }
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        if let layout { Self.setText(event, layout: layout) }
    }

    /// The key types what it stands for in `layout`, whichever layout the application has.
    private static func setText(_ event: CGEvent, layout: KeyboardLayout) {
        if event.type == .keyDown || event.type == .keyUp,
               event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty {
                let key = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                if let text = layout.character(key: key, shift: event.flags.contains(.maskShift),
                                               capsLock: event.flags.contains(.maskAlphaShift)) {
                    let units = Array(text.utf16)
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                }
        }
    }

    /// Release all captured input. A single transient failure (a tap disabled by the
    /// system after sleep or load, one lost replay, a stalled UI queue) only resets the
    /// current word; interception stops for good only after repeated failures.
    private func failOpen() {
        dispatchPrecondition(condition: .onQueue(.main))
        let now = clock()
        recentFailures = recentFailures.filter { now &- $0 < failureWindow } + [now]
        let permanent = recentFailures.count >= failureBudget
        if permanent {
            // A fault long after the previous one starts again from the base cool-down.
            let recent = lastFault.map { now &- $0 < failureWindow << 6 } ?? false
            faultCount = recent ? faultCount + 1 : 1
            lastFault = now
        }
        lock.lock()
        let remaining = pending
        clearCapture()
        generation &+= 1
        failureQueued = false
        if permanent { hasFaulted = true }
        let layout = replayLayout, halted = stopped
        lock.unlock()
        Trace.switching.info("replay failed: \(remaining.count) captured events released, permanent=\(permanent)")
        Diagnostics.note("replay_failed", ["events": remaining.count, "permanent": permanent])
        if permanent { enabled = false } else { reset() }
        // A failed replay must never leave the keyboard or mouse captured indefinitely.
        for event in remaining { prepare(event, tag: Self.editTag, layout: layout); postEvent(event) }
        guard !halted else { return }
        if permanent { onFault?() } else { onRecovered?() }
    }

    /// Lift a fault once no failure has happened for the failure window, doubling the wait
    /// after each repeated fault: a bad moment must not require restarting the app.
    func resumeAfterQuietWindow() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        let cooldown = failureWindow << UInt64(min(max(faultCount - 1, 0), 5))
        guard faulted, let last = recentFailures.last, clock() &- last >= cooldown else { return false }
        lock.lock(); hasFaulted = false; lock.unlock()
        recentFailures = []
        return true
    }

    /// Caller holds lock. A boundary reserved here has not been observed on main yet, and the
    /// keys behind it are released now: its Space must not open a gate when main catches up.
    private func clearCapture() {
        boundaryCancelled = boundaryReserved || boundaryCancelled
        pending = []; gated = false; boundaryReserved = false
        draining = false; committing = false; replayInFlight = false; replayAcknowledgements = 0
        gateOwner = nil; replaysInFlight = []
    }

    /// Tap thread. Releases captured input without the main queue once no gate or replay
    /// step has progressed for captureTimeout, then reports the failure to main.
    private func releaseIfStalled(postAtTap: ((CGEvent) -> Void)?) -> Bool {
        lock.lock()
        let capturing = gated || draining || boundaryReserved || replayInFlight || !pending.isEmpty
        guard capturing, clock() &- lastProgress > captureTimeout else { lock.unlock(); return false }
        let remaining = pending
        clearCapture()
        generation &+= 1
        let report = !failureQueued
        failureQueued = true
        let layout = replayLayout
        lock.unlock()
        for event in remaining {
            prepare(event, tag: Self.editTag, layout: layout)
            if let postAtTap { postAtTap(event) } else { postEvent(event) }
        }
        if report { DispatchQueue.main.async { [weak self] in self?.failOpen() } }
        return true
    }

    private func replayDelivered() {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock()
        replayAcknowledgements -= 1
        let complete = replayAcknowledgements <= 0
        if complete { replayInFlight = false }
        lastProgress = clock()
        lock.unlock()
        guard complete else { return }
        // The current callback must return before forwarding the next queued event.
        DispatchQueue.main.async { [weak self] in self?.drainNext() }
    }

    private func captureIfGated(_ event: CGEvent) -> Bool {
        let tag = event.getIntegerValueField(.eventSourceUserData)
        // Replayed input can reach another word boundary and start a new edit. Remaining
        // replay events must then wait too, rather than invalidating that next correction.
        guard tag != Self.editTag, tag != replayTag else { return false }
        lock.lock(); defer { lock.unlock() }
        if event.type == .keyUp {
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            if deliveredKeys.contains(key), !replaysInFlight.contains(key), !pending.contains(where: {
                $0.type == .keyDown && $0.getIntegerValueField(.keyboardEventKeycode) == key
            }) { return false }
        }
        guard (gated || draining || boundaryReserved), let copy = event.copy() else { return false }
        if (gated || boundaryReserved), event.type != .keyDown && event.type != .keyUp && event.type != .flagsChanged && !committing {
            // Cancel a prepared edit, but replay earlier keys before the click in arrival order.
            // Once Unicode has been submitted, keep the click queued until acknowledgement.
            generation &+= 1
            if boundaryReserved { boundaryCancelled = true }
        }
        pending.append(copy)
        return true
    }

    private func reserveBoundary(_ event: CGEvent) -> UInt64? {
        let tag = event.getIntegerValueField(.eventSourceUserData)
        guard tag != Self.editTag, tag != replayTag else { return nil }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        lock.lock(); defer { lock.unlock() }
        guard acceptingInput, !hasFaulted else { return nil }
        let clean = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty
        var shiftTap = false
        if event.type == .flagsChanged {
            if key == 56 || key == 60 {
                let time = TimeInterval(event.timestamp) / 1_000_000_000
                if event.flags.contains(.maskShift) { boundaryShiftGesture.press(key: UInt16(key), at: time, clean: clean) }
                else { shiftTap = boundaryShiftGesture.release(key: UInt16(key), at: time, clean: clean) }
            } else { boundaryShiftGesture.cancel() }
        } else if event.type != .keyUp { boundaryShiftGesture.cancel() }
        let boundary = event.type == .keyDown && (key == 49 || key == 48) && clean
        guard boundary || shiftTap, !gated, !draining, !boundaryReserved else { return nil }
        boundaryReserved = true; boundaryCancelled = false; boundaryID &+= 1
        lastProgress = clock()
        return boundaryID
    }

    private func finishBoundaryObservation(_ id: UInt64) {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock()
        let unused = boundaryReserved && boundaryID == id
        if unused { boundaryReserved = false; draining = !hasFaulted }
        // A dropped reservation only refuses its own boundary, not the next word's live correction.
        if boundaryID == id { boundaryCancelled = false }
        lastProgress = clock()
        lock.unlock()
        if unused { drainNext() }
    }

    /// `reason` defaults to the caller's name, for the diagnostic log.
    func reset(reason: String = #function) {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock(); generation &+= 1; lock.unlock()
        if !token.isEmpty {
            Trace.switching.info("word of \(self.token.count) letters dropped by \(reason, privacy: .public)")
            Diagnostics.note("word_dropped", ["reason": reason, "text": token, "pid": Int(pid)])
        }
        token = ""; physicalKeys = []; completedToken = nil; liveConverted = false; composing = false; shiftGesture.reset()
        focusMovedDuringWord = false
        clearRun()
        onCancelAnalysis?()
    }

    private func clearRun() { run = ""; runMoved = false }

    private func extendRun(_ text: String) {
        run += text
        if run.count > Self.runLimit { run = String(run.suffix(Self.runLimit)) }
    }

    /// The finished word was replaced in the same layout: it is another word now, and still
    /// the end of what was typed here.
    func reset(replacing original: String, with replacement: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        let gap = String(run.reversed().prefix(while: { $0 == " " }))
        let kept = run.hasSuffix(original + gap) ? run.dropLast(original.count + gap.count) + replacement + gap : "", moved = runMoved
        reset(reason: "correction")
        extendRun(String(kept)); runMoved = moved
    }

    /// Called on main after a confirmed mid-word replacement and source switch,
    /// before releasing queued keys. Keep the whole word for Shift and Space.
    func resumeAfterLiveCorrection(text: String, sourceID: String, pid: pid_t) {
        dispatchPrecondition(condition: .onQueue(.main))
        self.sourceID = sourceID; self.pid = pid
        token = text; completedToken = nil; liveConverted = true
        physicalKeys = nil
        focusMovedDuringWord = false // The replacement verified the field the word is in.
        Trace.switching.debug("word of \(text.count) letters resumed after a live correction")
    }

    private func snapshot(suffix: String = "", revision: UInt64) -> Token {
        Token(text: token, suffix: suffix, sourceID: sourceID, pid: pid,
              revision: revision, liveConverted: liveConverted, physicalKeys: physicalKeys, focusMoved: focusMovedDuringWord,
              run: run, runMoved: runMoved)
    }

    /// Invoked on the dedicated tap thread; observation and app state stay on main.
    func handleTapEvent(_ type: CGEventType, _ event: CGEvent,
                        postAtTap: ((CGEvent) -> Void)? = nil) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // The system disables taps after sleep, user switching or load. Re-enable here;
            // waiting for main would leave the tap off while the UI queue is busy.
            // Only a disable that interrupted captured input is a failure. Otherwise the keys
            // typed meanwhile bypassed the tap and the current word is merely stale.
            lock.lock()
            let port = activeTap, halted = stopped
            let capturing = gated || draining || boundaryReserved || replayInFlight || !pending.isEmpty
            let report = capturing && !failureQueued
            if report { failureQueued = true }
            lock.unlock()
            if let port, !halted { CGEvent.tapEnable(tap: port, enable: true) }
            DispatchQueue.main.async { [weak self] in
                if report { self?.failOpen() } else { self?.reset() }
            }
        } else {
            let tag = event.getIntegerValueField(.eventSourceUserData)
            if tag == Self.editTag { return Unmanaged.passUnretained(event) }
            if type == .scrollWheel {
                // Observed only so that Shift+scroll is a chord, not a manual Shift tap.
                // Scrolling is never held, queued or typed; momentum is not the user's action.
                if event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0 {
                    lock.lock(); boundaryShiftGesture.cancel(); scrolledSinceShift = true; lock.unlock()
                }
                return Unmanaged.passUnretained(event)
            }
            if type == .flagsChanged, tag != replayTag, [56, 60].contains(event.getIntegerValueField(.keyboardEventKeycode)) {
                // Marked here, in arrival order: a scroll that continues after the release, or
                // a press and release held behind an edit, reach main only later.
                lock.lock()
                if event.flags.contains(.maskShift) { scrolledSinceShift = false }
                else if scrolledSinceShift { shiftChords = shiftChords.suffix(255) + [event.timestamp] }
                lock.unlock()
            }
            if tag != replayTag, releaseIfStalled(postAtTap: postAtTap), let postAtTap {
                // Earlier captured input was just posted at this tap; keep this event after it.
                postAtTap(event); return nil
            }
            if captureIfGated(event) { return nil }
            if tag != Self.editTag {
                let key = event.getIntegerValueField(.keyboardEventKeycode)
                lock.lock()
                var down: CGEvent?
                if type == .keyDown {
                    deliveredKeys.insert(key)
                    if tag == replayTag { replayedDowns[key] = event.copy(); replaysInFlight.remove(key) }
                    else { replayedDowns.removeValue(forKey: key) }
                }
                if type == .keyUp { deliveredKeys.remove(key); down = replayedDowns.removeValue(forKey: key) }
                // Mouse releases and drags only matter to a pending Shift tap. Do not copy and
                // publish each of them (60–120 per second while dragging) to main otherwise.
                let mouseTail = [CGEventType.leftMouseUp, .rightMouseUp, .otherMouseUp,
                                 .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(type)
                let quiet = !acceptingInput || (mouseTail && !boundaryShiftGesture.isPressed)
                let idle = quiet && !gated && !draining && !boundaryReserved && tag != replayTag
                // Invalidate delayed analysis as soon as navigation reaches the tap,
                // even while the UI queue has not observed Enter yet.
                if type == .keyDown && [36, 76, 48, 53, 123, 124, 125, 126].contains(key) { generation &+= 1 }
                // Caps Lock, Globe or a shortcut may change the layout again.
                if type == .flagsChanged, key != 56, key != 60 { settling = nil }
                // An accent is put together with its letter by the application, from the keys alone.
                if type == .keyDown, settling?.layout.isDeadKey(key: UInt16(key), shift: event.flags.contains(.maskShift),
                                                                capsLock: event.flags.contains(.maskAlphaShift)) == true { settling = nil }
                let late = tag != replayTag && settling.map { clock() < $0.until } == true ? settling?.layout : nil
                lock.unlock()
                if let late { Self.setText(event, layout: late) }
                if let down { EventReplay.matchRelease(event, to: down, tag: tag == replayTag ? replayTag : releaseTag) }
                if idle { return Unmanaged.passUnretained(event) }
            }
            guard let copy = event.copy() else {
                DispatchQueue.main.async { [weak self] in self?.reset() }
                return Unmanaged.passUnretained(event)
            }
            let reservation = reserveBoundary(event)
            // Tab leaves the field. Hold it until the word before it is finished, or the
            // edit would land in the next field.
            if reservation != nil, type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == 48,
               let held = event.copy() {
                lock.lock(); deliveredKeys.remove(48); pending.append(held); lock.unlock()
                DispatchQueue.main.async { [weak self] in
                    guard let self, let reservation else { return }
                    self.receive(type, copy)
                    self.finishBoundaryObservation(reservation)
                }
                return nil
            }
            // No AX, TIS, application lookup or main-queue wait is allowed here.
            // Browser/UI IPC can otherwise stall the tap and lose hardware input.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.receive(type, copy)
                if copy.getIntegerValueField(.eventSourceUserData) == self.replayTag { self.replayDelivered() }
                if let reservation { self.finishBoundaryObservation(reservation) }
            }
            // A physical release can arrive after drainNext posted a down but
            // before that down re-enters the tap. It is then already queued here.
            // Forward down/up at the proxy, in that order, without waiting for AX
            // or the main queue. Proxy posts go after this tap and do not recurse.
            if type == .keyDown, copy.getIntegerValueField(.eventSourceUserData) == replayTag,
               let postAtTap {
                let key = copy.getIntegerValueField(.keyboardEventKeycode)
                lock.lock()
                let index = pending.firstIndex {
                    ($0.type == .keyDown || $0.type == .keyUp) && $0.getIntegerValueField(.keyboardEventKeycode) == key
                }
                let release: CGEvent?
                if let index, pending[index].type == .keyUp {
                    release = pending.remove(at: index)
                    deliveredKeys.remove(key)
                    replayedDowns.removeValue(forKey: key)
                } else { release = nil }
                lock.unlock()
                if let release {
                    EventReplay.matchRelease(release, to: event, tag: replayTag)
                    postAtTap(event); postAtTap(release); return nil
                }
            }
        }
        return Unmanaged.passUnretained(event)
    }

    static let tapEvents: CGEventMask = {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp,
                                    .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                                    .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel]
        return types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    }()

    func start() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard replaySource != nil, !faulted, !stopped else { return false }
        if tap != nil { return true }
        let callback: CGEventTapCallBack = { proxy, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            return Unmanaged<KeyboardMonitor>.fromOpaque(context).takeUnretainedValue()
                .handleTapEvent(type, event, postAtTap: { $0.tapPostEvent(proxy) })
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
                options: .defaultTap, eventsOfInterest: Self.tapEvents, callback: callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap); self.tap = nil; return false
        }
        runLoopSource = source
        let thread = Thread { [weak self] in
            guard let self else { return }
            let loop = CFRunLoopGetCurrent()!
            self.lock.lock()
            guard !self.stopped else { self.lock.unlock(); return }
            self.tapRunLoop = loop
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.lock.unlock()
            CFRunLoopRun()
            self.lock.lock(); self.tapRunLoop = nil; self.lock.unlock()
        }
        thread.name = "local.yasno.event-tap"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()
        return true
    }

    /// Terminal cleanup at application exit. Pausing uses the cheap pass-through
    /// path so an outstanding physical release/replay can still be delivered.
    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        enabled = false
        lock.lock()
        stopped = true
        let remaining = pending, loop = tapRunLoop, layout = replayLayout
        clearCapture()
        lock.unlock()
        for event in remaining { prepare(event, tag: Self.editTag, layout: layout); postEvent(event) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source = runLoopSource { CFRunLoopSourceInvalidate(source) }
        if let loop {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(loop) }
            CFRunLoopWakeUp(loop)
        }
        tap = nil; runLoopSource = nil; tapThread = nil
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        dispatchPrecondition(condition: .onQueue(.main))
        if event.getIntegerValueField(.eventSourceUserData) == Self.editTag { return }
        // Releasing a key pressed before Shift does not make this a Shift chord.
        // In particular Space-up often overlaps the following standalone Shift tap.
        if type == .keyUp { return }
        guard enabled, !secureInputEnabled() else { reset(); return }
        if type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp ||
           type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged {
            shiftGesture.cancel()
            return
        }
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown { reset(reason: "mouse click"); return }
        let flags = event.flags
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .flagsChanged {
            guard key == 56 || key == 60 else { shiftGesture.cancel(); return }
            // Preserve physical hold duration even when events were briefly queued for an edit.
            let now = TimeInterval(event.timestamp) / 1_000_000_000
            let clean = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty
            // Scrolls never reach main: the tap marks each release that ended a Shift+scroll.
            // Each mark is removed once observed, so a backlog of chords cannot push out an unseen one.
            lock.lock()
            let chordIndex = shiftChords.firstIndex(of: event.timestamp)
            if let chordIndex { shiftChords.remove(at: chordIndex) }
            lock.unlock()
            let chord = chordIndex != nil
            if flags.contains(.maskShift) {
                shiftGesture.press(key: UInt16(key), at: now, clean: clean)
            } else if shiftGesture.release(key: UInt16(key), at: now, clean: clean), !chord {
                // A deliberate manual action supersedes any pending word analysis.
                lock.lock(); generation &+= 1; let revision = generation; lock.unlock()
                let expected = token.isEmpty ? completedToken : snapshot(revision: revision)
                token = ""; physicalKeys = []; completedToken = nil; liveConverted = false; clearRun(); onManual?(expected)
            }
            return
        }
        shiftGesture.cancel()
        // Notifications may arrive after the first key. Reconcile once per word, not on
        // every keystroke, so an external/menu switch cannot leave a stale cached layout.
        if token.isEmpty {
            liveConverted = false
            physicalKeys = []
            focusMovedDuringWord = false
            syncSource(currentSourceID())
            syncApplication(currentPID())
        }
        lock.lock(); generation &+= 1; let revision = generation; lock.unlock()
        let clean = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty
        let previous = completedToken
        if key != 49 && !(key == 51 && clean) { completedToken = nil }
        guard clean, pid > 0 else {
            if clean {
                Trace.switching.info("key without an application: \(self.token.count) keys dropped")
                Diagnostics.note("word_dropped", ["reason": "key without an application", "text": token])
            }
            token = ""; physicalKeys = []; clearRun(); onCancelAnalysis?(); return
        }
        let currentID = sourceID
        if key == 51 {
            if !token.isEmpty {
                token.removeLast()
                if physicalKeys?.isEmpty == false { physicalKeys?.removeLast() }
                Trace.switching.debug("backspace: word now \(self.token.count) letters")
                onProgress?(snapshot(revision: revision))
            } else if let previous {
                Trace.switching.info("backspace after a finished word of \(previous.text.count) letters, suffix \(previous.suffix.count)")
                // Erasing the Space after a word continues that word. A correction resets
                // the monitor, so completedToken still matches the field here.
                if previous.suffix.count > 1 {
                    if !run.isEmpty { run.removeLast() }
                    completedToken = Token(text: previous.text, suffix: String(previous.suffix.dropLast()),
                        sourceID: previous.sourceID, pid: previous.pid, revision: revision,
                        liveConverted: previous.liveConverted, physicalKeys: previous.physicalKeys,
                        focusMoved: previous.focusMoved, run: previous.run, runMoved: previous.runMoved)
                } else {
                    completedToken = nil
                    token = previous.text; physicalKeys = previous.physicalKeys; liveConverted = previous.liveConverted
                    // The word continues as it was: keys of it may still have gone to another field.
                    focusMovedDuringWord = previous.focusMoved
                    run = previous.run
                    onProgress?(snapshot(revision: revision))
                }
            } else if !run.isEmpty { run.removeLast() }
            return
        }
        if key == 49 || key == 36 || key == 76 || key == 48 || key == 53 || (123...126).contains(key) { composing = false }
        // A word followed by Tab is finished, like one followed by Space; Tab itself is held.
        if key == 48, !token.isEmpty {
            let completed = snapshot(revision: revision)
            token = ""; physicalKeys = []; liveConverted = false; clearRun()
            onToken?(completed); return
        }
        // Enter may send a message immediately. Never attempt a delayed edit after sending.
        if key == 36 || key == 76 || key == 48 || key == 53 || (123...126).contains(key) {
            token = ""; physicalKeys = []; clearRun(); onCancelAnalysis?(); return
        }
        if key == 49 {
            if !token.isEmpty {
                let completed = snapshot(suffix: " ", revision: revision)
                completedToken = completed
                extendRun(token + " ")
                onToken?(completed)
            } else if let previous = completedToken, previous.suffix.count < 8 {
                completedToken = Token(text: previous.text, suffix: previous.suffix + " ",
                    sourceID: previous.sourceID, pid: previous.pid, revision: revision, liveConverted: previous.liveConverted,
                    physicalKeys: previous.physicalKeys, focusMoved: previous.focusMoved, run: previous.run, runMoved: previous.runMoved)
                extendRun(" ")
            } else { completedToken = nil; extendRun(" ") }
            token = ""; physicalKeys = []; liveConverted = false; return
        }
        // At a session tap Unicode may still reflect the event's source layout, while the
        // application renders it using the selected layout. Decode the physical key ourselves.
        guard let layout = layouts.first(where: { $0.id == currentID }),
              let string = layout.character(key: UInt16(key), shift: flags.contains(.maskShift),
                                            capsLock: flags.contains(.maskAlphaShift))
        else {
            Trace.switching.info("key without a character in the current layout: word of \(self.token.count) letters dropped")
            Diagnostics.note("word_dropped", ["reason": "key without a character in the layout", "text": token,
                                              "key": Int(key), "layout": currentID, "pid": Int(pid)])
            token = ""; clearRun(); return
        }
        // The application composes a dead key with the next one (c a f ' e is café on US
        // International). Counting keys would then erase a character before the word: leave it.
        if composing || layout.isDeadKey(key: UInt16(key), shift: flags.contains(.maskShift),
                                         capsLock: flags.contains(.maskAlphaShift)) {
            Trace.switching.info("dead key: word of \(self.token.count) letters dropped")
            Diagnostics.note("word_dropped", ["reason": "dead key", "text": token, "key": Int(key), "layout": currentID, "pid": Int(pid)])
            composing = true; token = ""; physicalKeys = []; clearRun(); onCancelAnalysis?(); return
        }
        guard !string.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              token.count + string.count <= 512 else {
            Trace.switching.info("control character or overlong word: word of \(self.token.count) letters dropped")
            Diagnostics.note("word_dropped", ["reason": "control character or overlong word", "text": String(token.prefix(80)), "pid": Int(pid)])
            token = ""; clearRun(); return
        }
        token += string
        physicalKeys?.append(.init(key: UInt16(key), shift: flags.contains(.maskShift), capsLock: flags.contains(.maskAlphaShift)))
        Trace.switching.debug("key: word \(self.token.count) letters")
        onProgress?(snapshot(revision: revision))
    }

    static func insertUnicode(_ text: String, pid: pid_t) -> Bool {
        post(unicode: text) { $0.postToPid(pid) }
    }

    /// Erase and retype at the caret of a field whose text cannot be read. Posted into the
    /// session stream behind the keys already delivered: a direct post to the application
    /// could overtake a Space still on its way, and nothing can confirm the result.
    static func typeKeystrokes(_ edit: KeystrokeEdit) -> Bool {
        // Every event is made before the first Backspace is posted: a failure to make one
        // must leave the word as typed, never erased with nothing typed in its place.
        guard CGPreflightPostEventAccess(), let source = editSource(), let insertSource = editSource(),
              let insertion = unicodeEvents(edit.insertion, source: insertSource) else { return false }
        var events: [CGEvent] = []
        for _ in 0..<edit.deletions {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: false) else { return false }
            for event in [down, up] {
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: editTag)
                events.append(event)
            }
        }
        for event in events + insertion { event.post(tap: .cgSessionEventTap) }
        return true
    }

    /// Press these keys as if typed: for a window that sends on keys, not the text of an event.
    static func typeStrokes(_ strokes: [KeyboardLayout.KeyStroke]) -> Bool {
        guard CGPreflightPostEventAccess(), let source = editSource() else { return false }
        for stroke in strokes {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: stroke.key, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: stroke.key, keyDown: false) else { return false }
            for event in [down, up] {
                event.flags = stroke.shift ? .maskShift : []
                event.setIntegerValueField(.eventSourceUserData, value: editTag)
                event.post(tap: .cgSessionEventTap)
            }
        }
        return true
    }

    private static func editSource() -> CGEventSource? {
        guard let source = CGEventSource(stateID: .privateState) else { return nil }
        source.userData = editTag
        EventReplay.allowLocalInput(source)
        return source
    }

    /// At most 16 UTF-16 units per event, cut between characters: a surrogate pair or a
    /// combining sequence is never split across two events.
    static func unicodeChunks(_ text: String, limit: Int = 16) -> [[UniChar]] {
        var chunks: [[UniChar]] = []
        var current: [UniChar] = []
        for character in text {
            let units = Array(character.utf16)
            if !current.isEmpty, current.count + units.count > limit { chunks.append(current); current = [] }
            current += units
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func post(unicode text: String, with deliver: (CGEvent) -> Void) -> Bool {
        guard CGPreflightPostEventAccess(), let source = editSource(),
              let events = unicodeEvents(text, source: source) else { return false }
        events.forEach(deliver)
        return true
    }

    /// Key down and up for each chunk of `text`, in posting order; nil if any cannot be made.
    private static func unicodeEvents(_ text: String, source: CGEventSource) -> [CGEvent]? {
        var events: [CGEvent] = []
        for chunk in unicodeChunks(text) {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return nil }
            for event in [down, up] {
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: editTag)
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            }
            events += [down, up]
        }
        return events
    }
}
