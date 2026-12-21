import XCTest
import ApplicationServices
import SwitchCore
@testable import SwitchApp

/// 0.2.30: Herdr showed Accessibility only its window, so nothing typed there was corrected.
final class TerminalTests: XCTestCase {
    func testKnownTerminalsAreRecognised() {
        for id in ["dev.herdr.app", "com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2"] {
            XCTAssertTrue(AccessibleEditor.isTerminal(bundleID: id), id)
        }
        for id in ["com.apple.TextEdit", "com.google.Chrome", "com.apple.ScreenSharing", ""] {
            XCTAssertFalse(AccessibleEditor.isTerminal(bundleID: id), id)
        }
        XCTAssertFalse(AccessibleEditor.isTerminal(bundleID: nil))
    }

    func testOurOwnProcessIsNoTerminal() {
        XCTAssertFalse(AccessibleEditor.pressesKeys(pid: ProcessInfo.processInfo.processIdentifier))
    }

    /// 0.2.33: Steam shows Accessibility no focused field, and every word typed there was given up.
    func testSteamIsEditedWithoutAFieldAndGamesAreNot() {
        XCTAssertTrue(AccessibleEditor.isUnreadable(bundleID: "com.valvesoftware.steam.helper"))
        XCTAssertTrue(AccessibleEditor.isUnreadable(bundleID: "com.valvesoftware.steam"))
        for id in ["com.valvesoftware.dota2", "com.apple.TextEdit", "", nil] {
            XCTAssertFalse(AccessibleEditor.isUnreadable(bundleID: id), id ?? "nil")
        }
        // An ordinary application is never the field itself.
        let own = ProcessInfo.processInfo.processIdentifier
        XCTAssertFalse(AccessibleEditor(element: AXUIElementCreateApplication(own), pid: own).standsForField)
        XCTAssertFalse(AccessibleEditor.hidesPasswords(pid: own))
    }
}
