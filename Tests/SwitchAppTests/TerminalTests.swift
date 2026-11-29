import XCTest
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
}
