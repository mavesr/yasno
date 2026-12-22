import Cocoa
import SwiftUI
import SwitchCore
import Carbon

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel!
    private var updater: Updater!
    private var window: NSWindow!
    private var statusItem: NSStatusItem!
    private var statusLabel: NSMenuItem!
    private var pauseItem: NSMenuItem!
    private var diagnostics: DiagnosticService!
    private var diagnosticItem: NSMenuItem?
    private var diagnosticWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The website and App Store editions have different IDs; two taps would correct every word twice.
        let others = Set(["local.yasno.switcher", "com.mavesr.yasno", Bundle.main.bundleIdentifier].compactMap { $0 })
            .flatMap(NSRunningApplication.runningApplications(withBundleIdentifier:))
        if let existing = others.first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            existing.activate(options: [])
            NSApp.terminate(nil)
            return
        }
        NSApp.setActivationPolicy(.accessory)
        model = AppModel()
        updater = Updater()
        diagnostics = DiagnosticService()
        diagnostics.context = { [weak self] in
            guard let model = self?.model else { return [:] }
            return ["status": model.status, "enabled": model.enabled, "monitoring": model.monitor.enabled,
                    "layouts": model.layoutNames, "excluded_apps": Array(model.excludedApps.keys).sorted(),
                    "correct_spelling": model.correctSpelling, "accessibility": model.accessibility,
                    "input_monitoring": model.inputMonitoring, "secure_input": model.secureInput,
                    "edition": AccessibleEditor.blind ? "App Store" : "website"]
        }
        diagnostics.onChange = { [weak self] in
            guard let self else { return }
            self.diagnosticItem?.title = self.diagnostics.enabled ? "Выключить диагностику ✓" : "Включить диагностику ввода"
        }
        diagnostics.onMessage = { text in
            let alert = NSAlert()
            alert.messageText = "Диагностика ввода"
            alert.informativeText = text
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        updater.onInstalled = { NSApp.terminate(nil) }
        window = NSWindow(contentViewController: NSHostingController(rootView: MainView(model: model, updater: updater)))
        window.title = "Ясно"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "character.cursor.ibeam", accessibilityDescription: "Ясно")
        let menu = NSMenu()
        statusLabel = NSMenuItem(title: model.status, action: nil, keyEquivalent: "")
        menu.addItem(statusLabel)
        menu.addItem(.separator())
        add("Открыть Ясно…", action: #selector(showWindow), to: menu)
        pauseItem = add("Приостановить", action: #selector(toggleEnabled), to: menu)
        add("Не работать в этом приложении", action: #selector(excludeApp), to: menu)
        if updater.available { add("Проверить обновления", action: #selector(checkForUpdates), to: menu) }
        menu.addItem(.separator())
        // The App Store edition cannot see fields, so a journal there would hold only typed words.
        if !AccessibleEditor.blind {
            diagnosticItem = add("Включить диагностику ввода", action: #selector(toggleDiagnostics), to: menu)
            add("Настройки диагностики…", action: #selector(showDiagnostics), to: menu)
            menu.addItem(.separator())
        }
        add("Завершить Ясно", action: #selector(quit), to: menu)
        statusItem.menu = menu
        model.onStateChange = { [weak self] in
            guard let self else { return }
            self.statusLabel.title = self.model.status
            self.pauseItem.title = self.model.enabled ? "Приостановить" : "Включить"
            self.statusItem.button?.appearsDisabled = !self.model.monitor.enabled
            self.statusItem.button?.toolTip = "Ясно — \(self.model.status)"
        }
        // The model refreshed before the menu existed; show its state now, not the defaults.
        model.onStateChange?()
        let event = NSAppleEventManager.shared().currentAppleEvent
        let launchKind = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
        // "--background": reopened by the updater after a daily update.
        let backgroundLaunch = CommandLine.arguments.contains("--background") || event?.eventID == kAEOpenApplication &&
            (launchKind == keyAELaunchedAsLogInItem || launchKind == keyAELaunchedAsServiceItem)
        if !backgroundLaunch || !model.accessibility || !model.inputMonitoring { showWindow() }
    }

    @discardableResult private func add(_ title: String, action: Selector, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }
    @objc private func showWindow() { window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc private func toggleEnabled() { model.enabled.toggle() }
    @objc private func excludeApp() { model.excludeFrontmost() }
    @MainActor @objc private func checkForUpdates() { updater.check(); showWindow() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func toggleDiagnostics() { diagnostics.toggle() }
    @objc private func showDiagnostics() {
        if diagnosticWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: DiagnosticSettingsView(diagnostics: diagnostics)))
            window.title = "Диагностика ввода"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            diagnosticWindow = window
        }
        diagnosticWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A session left on is closed and kept on this Mac; it is sent from the settings later.
        diagnostics?.shutdown()
        guard let model else { return .terminateNow }
        model.shutdown { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }
}

if CommandLine.arguments.contains("--diagnose") {
    let detector = Detector()
    print("Dictionaries:", detector.counts)
    print("Accessibility:", AXIsProcessTrusted(), "Input monitoring:", CGPreflightListenEventAccess())
    for layout in KeyboardLayout.installed() { print(layout.id, layout.name, layout.languages) }
} else if CommandLine.arguments.contains("--trace-keys") {
    KeyTrace.run()
} else {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
}
