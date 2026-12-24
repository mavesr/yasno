import XCTest
import ApplicationServices
@testable import SwitchApp

final class AccessibleEditorTests: XCTestCase {
    private func bundle(_ paths: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Test.app")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Contents/Frameworks"),
                                                withIntermediateDirectories: true)
        for path in paths {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Contents/Frameworks/" + path),
                                                    withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        return root
    }

    func testRecognisesElectronHelpers() throws {
        XCTAssertTrue(AccessibleEditor.embedsChromium(try bundle(["Electron Framework.framework", "Canva Helper (Renderer).app"])))
    }

    func testRecognisesHelpersInsideTheChromiumFramework() throws {
        // The ChatGPT app: Codex Framework.framework/Helpers/Codex (Renderer).app.
        XCTAssertTrue(AccessibleEditor.embedsChromium(try bundle(["Codex Framework.framework/Helpers/Codex (Renderer).app"])))
    }

    func testOnlyListedShellsGetEnhancedUserInterface() throws {
        func attribute(_ id: String?, _ url: URL?, settable: Bool = false) -> String? {
            AccessibleEditor.attribute(bundleID: id, bundleURL: url, manualSettable: settable) as String?
        }
        let codex = try bundle(["Codex Framework.framework/Helpers/Codex (Renderer).app"])
        XCTAssertEqual(attribute("com.openai.codex", codex), "AXEnhancedUserInterface")
        XCTAssertEqual(attribute("com.google.Chrome", nil), "AXManualAccessibility")
        XCTAssertEqual(attribute("com.example.native", nil, settable: true), "AXManualAccessibility")
        // A Chromium fork outside the list, or an Electron app too busy to answer in time.
        XCTAssertEqual(attribute("ru.yandex.desktop.yandex-browser",
                                 try bundle(["Yandex Framework.framework/Helpers/Yandex Helper (Renderer).app"])), "AXManualAccessibility")
        XCTAssertEqual(attribute("com.tinyspeck.slackmacgap",
                                 try bundle(["Electron Framework.framework", "Slack Helper (Renderer).app"])), "AXManualAccessibility")
        XCTAssertNil(attribute("com.apple.TextEdit", try bundle(["Sparkle.framework/Helpers/Updater.app"])))
        XCTAssertNil(attribute(nil, nil))
    }

    func testChromeThatRefusesManualAccessibilityGetsEnhancedUserInterface() {
        func mode(_ attribute: String, _ result: AXError) -> String {
            AccessibleEditor.attribute(attribute as CFString, after: result) as String
        }
        // Chrome 156 answers kAXErrorAttributeUnsupported and builds no web tree.
        XCTAssertEqual(mode("AXManualAccessibility", .attributeUnsupported), "AXEnhancedUserInterface")
        XCTAssertEqual(mode("AXManualAccessibility", .success), "AXManualAccessibility")
        // Other errors do not say the attribute is gone: the shell may have switched anyway.
        XCTAssertEqual(mode("AXManualAccessibility", .cannotComplete), "AXManualAccessibility")
        XCTAssertEqual(mode("AXEnhancedUserInterface", .notImplemented), "AXEnhancedUserInterface")
    }

    func testModeThatCannotBeReadBackIsSetAgain() {
        // Dia accepts AXManualAccessibility but answers kAXErrorAttributeUnsupported when asked.
        XCTAssertTrue(AccessibleEditor.needsReassertion(result: .attributeUnsupported, value: nil))
        XCTAssertTrue(AccessibleEditor.needsReassertion(result: .noValue, value: nil))
        XCTAssertTrue(AccessibleEditor.needsReassertion(result: .success, value: false))
        XCTAssertFalse(AccessibleEditor.needsReassertion(result: .success, value: true))
        XCTAssertFalse(AccessibleEditor.needsReassertion(result: .cannotComplete, value: nil))
        XCTAssertEqual(AccessibleEditor.attribute(bundleID: "company.thebrowser.dia", bundleURL: nil,
                                                  manualSettable: false) as String?, "AXManualAccessibility")
    }

    func testLongFieldIsNotCopiedToLearnItShowsText() {
        XCTAssertFalse(AccessibleEditor.showsNoText(role: "AXTextArea", characterCount: { 50_000 },
                                                    value: { XCTFail("the whole document was read"); return nil }))
        XCTAssertTrue(AccessibleEditor.showsNoText(role: "AXTextArea", characterCount: { 1 }, value: { "\u{200B}" }))
        XCTAssertTrue(AccessibleEditor.showsNoText(role: "AXTextField", characterCount: { nil }, value: { "" }))
        XCTAssertFalse(AccessibleEditor.showsNoText(role: "AXTextField", characterCount: { nil }, value: { "abc" }))
        XCTAssertFalse(AccessibleEditor.showsNoText(role: "AXButton", characterCount: { 0 }, value: { "" }))
    }

    func testIgnoresNativeApplications() throws {
        XCTAssertFalse(AccessibleEditor.embedsChromium(try bundle(["Sparkle.framework/Helpers/Updater.app"])))
        XCTAssertFalse(AccessibleEditor.embedsChromium(URL(fileURLWithPath: "/nonexistent/Native.app")))
    }
    func testOpenAndSavePanelFieldTakesKeysInItsService() {
        func window(_ pid: pid_t, _ frame: CGRect, layer: Int = 0, visible: Bool? = nil) -> [String: Any] {
            // Only the host's windows are on screen; the service's are drawn by the host.
            [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowIsOnscreen as String: visible ?? (pid == 51856),
             kCGWindowBounds as String: frame.dictionaryRepresentation]
        }
        let ids: [pid_t: String] = [52180: "com.apple.appkit.xpc.openAndSavePanelService", 900: "com.example.other"]
        let sheet = CGRect(x: 704, y: 317, width: 320, height: 158), field = CGPoint(x: 860, y: 400)
        func target(_ windows: [[String: Any]]) -> pid_t {
            AccessibleEditor.inputPID(at: field, pid: 51856, windows: windows) { ids[$0] }
        }
        // Either the service's window or the host's placeholder of the same frame can be in front.
        XCTAssertEqual(target([window(52180, sheet), window(51856, sheet)]), 52180)
        XCTAssertEqual(target([window(51856, sheet), window(52180, sheet)]), 52180)
        // A service window elsewhere, another application's window, or a menu decides nothing.
        let elsewhere = CGRect(x: 700, y: 300, width: 400, height: 200)
        XCTAssertEqual(target([window(51856, sheet), window(52180, elsewhere)]), 51856)
        XCTAssertEqual(target([window(51856, sheet), window(900, sheet)]), 51856)
        XCTAssertEqual(target([window(51856, sheet, layer: 25), window(52180, sheet)]), 51856)
        XCTAssertEqual(target([window(52180, sheet)]), 51856)
        // A host window hidden on another Space holds no field.
        XCTAssertEqual(target([window(51856, sheet, visible: false), window(52180, sheet)]), 51856)
    }

    /// The field behind a list of suggestions is looked for by the word just typed. Two fields that
    /// hold it, or one that does not answer in time, leave the word as it is.
    func testOnlyTheOneFieldThatHoldsTheWordIsTaken() {
        XCTAssertEqual(AccessibleEditor.only([1, 2, 3]) { $0 == 2 }, 2)
        XCTAssertNil(AccessibleEditor.only([1, 2, 3]) { $0 > 1 })
        XCTAssertNil(AccessibleEditor.only([1, 2, 3]) { _ in false })
        XCTAssertNil(AccessibleEditor.only([1, 2, 3]) { $0 == 3 ? nil : $0 == 1 })
        XCTAssertNil(AccessibleEditor.only([Int]()) { _ in true })
    }

    /// The Space that ends a word is asked about before the page shows it.
    func testALateFieldIsAskedAgainUntilTheTimeIsUpOrMoreIsTyped() {
        var asked = 0
        let now = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(AccessibleEditor.eventually(until: now + 5, stillValid: { true }) { asked += 1; return asked == 4 ? asked : nil }, 4)
        asked = 0
        XCTAssertNil(AccessibleEditor.eventually(until: now + 5, stillValid: { asked < 3 }) { () -> Int? in asked += 1; return nil })
        XCTAssertEqual(asked, 3)
        asked = 0
        XCTAssertNil(AccessibleEditor.eventually(until: ProcessInfo.processInfo.systemUptime, stillValid: { true }) { () -> Int? in asked += 1; return nil })
        XCTAssertEqual(asked, 1)
    }
}
