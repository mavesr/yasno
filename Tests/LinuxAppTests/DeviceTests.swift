import Foundation
import XCTest
import CYasnoLinux
@testable import YasnoLinux

/// The input thread against the kernel: a keyboard made through uinput stands for the user's,
/// and what comes out of Ясно's virtual keyboard is read back. Needs /dev/uinput and
/// /dev/input (the Linux workflow opens both); skipped elsewhere.
final class DeviceTests: XCTestCase {
    var keyboard: UinputSink!
    var output: UinputSink!
    var hub: InputHub!
    var devices: InputDevices!
    var reader: Int32 = -1

    static func path(_ sink: UinputSink) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        for _ in 0..<50 where yl_uinput_event_path(sink.fd, &buffer, 128) != 0 { usleep(20_000) }
        return String(cString: buffer)
    }

    /// udev opens a new node to the user a moment after it appears.
    static func open(_ sink: UinputSink) -> Int32 {
        let path = path(sink)
        for _ in 0..<100 { let fd = yl_open_input(path); if fd >= 0 { return fd }; usleep(20_000) }
        return -1
    }

    override func setUpWithError() throws {
        guard let keyboard = UinputSink(name: "Test keyboard"), let output = UinputSink(name: "Yasno virtual keyboard test") else {
            throw XCTSkip("no /dev/uinput here")
        }
        self.keyboard = keyboard; self.output = output
        reader = Self.open(output)
        try XCTSkipIf(reader < 0, "no access to /dev/input here")
        hub = InputHub(sink: output)
        devices = InputDevices(hub: hub, sink: output)
        devices.start()
        devices.setGrab(true)
        XCTAssertTrue(wait { self.devices.report.grabbed.contains("Test keyboard") }, "\(devices.report)")
    }

    override func tearDown() {
        devices?.stop(); usleep(200_000)
        if reader >= 0 { _ = yl_close(reader) }
        devices = nil; hub = nil; keyboard = nil; output = nil
    }

    func wait(_ seconds: Double = 4, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if condition() { return true }; usleep(10_000) }
        return condition()
    }

    /// Key events the desktop would get, as "30+" and "30-".
    func received() -> [String] {
        var events = [yl_event](repeating: yl_event(), count: 64)
        var result: [String] = []
        while true {
            let count = Int(yl_read_events(reader, &events, 64))
            guard count > 0 else { return result }
            result += events.prefix(count).filter { $0.type == 1 && $0.value != 2 }.map { "\($0.code)\($0.value == 0 ? "-" : "+")" }
        }
    }

    func receives(_ expected: [String]) -> Bool {
        var got: [String] = []
        return wait { got += self.received(); return got == expected } || { print("got \(got)"); return false }()
    }

    func press(_ sink: UinputSink, _ code: UInt16, _ value: Int32) { sink.key(code, value); sink.sync() }

    func testKeysPassThroughAtOnce() {
        for _ in 0..<20 {
            press(keyboard, 30, 1); press(keyboard, 30, 0)
        }
        XCTAssertTrue(receives((0..<20).flatMap { _ in ["30+", "30-"] }))
        // The thread sleeps between keys and still answers in milliseconds.
        usleep(700_000)
        let start = ProcessInfo.processInfo.systemUptime
        press(keyboard, 31, 1)
        while received().isEmpty, ProcessInfo.processInfo.systemUptime - start < 2 { usleep(200) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.05)
        press(keyboard, 31, 0)
    }

    func testAKeyboardPluggedInLaterIsTaken() {
        let second = UinputSink(name: "Second keyboard")!
        XCTAssertTrue(wait { self.devices.report.grabbed.contains("Second keyboard") }, "\(devices.report)")
        press(second, 32, 1); press(second, 32, 0)
        XCTAssertTrue(receives(["32+", "32-"]))
    }

    /// Unplugged with a key down: the desktop gets the release, and the list forgets the keyboard.
    func testAnUnpluggedKeyboardLeavesNoKeyDown() {
        var second: UinputSink? = UinputSink(name: "Second keyboard")!
        XCTAssertTrue(wait { self.devices.report.grabbed.contains("Second keyboard") }, "\(devices.report)")
        press(second!, 33, 1)
        XCTAssertTrue(receives(["33+"]))
        second = nil
        XCTAssertTrue(receives(["33-"]))
        XCTAssertTrue(wait { !self.devices.report.grabbed.contains("Second keyboard") })
    }

    func testPausingLetsTheKeyboardGo() {
        devices.setGrab(false)
        XCTAssertTrue(wait { self.devices.report.grabbed.isEmpty })
        press(keyboard, 34, 1); press(keyboard, 34, 0)
        usleep(200_000)
        XCTAssertEqual(received(), [])
        devices.setGrab(true)
        XCTAssertTrue(wait { !self.devices.report.grabbed.isEmpty })
    }

    /// Held keys go out after a second even when nothing else happens on the keyboard.
    func testTheWatchdogRunsWithoutKeys() {
        XCTAssertTrue(hub.beginGate(revision: hub.revision))
        press(keyboard, 35, 1); press(keyboard, 35, 0)
        usleep(300_000)
        XCTAssertEqual(received(), [])
        XCTAssertTrue(receives(["35+", "35-"]))
    }

    func testMotionIsMaskedAndTheWheelIsNot() {
        let mouse = UinputSink(name: "Test pointer")!
        let fd = Self.open(mouse)
        defer { _ = yl_close(fd) }
        XCTAssertEqual(yl_mask_motion(fd), 0)
        var events = [yl_event](repeating: yl_event(), count: 64)
        for _ in 0..<10 { mouse.raw(2, 0, 5); mouse.sync() }
        usleep(100_000)
        XCTAssertEqual(yl_read_events(fd, &events, 64), 0, "motion")
        mouse.raw(2, 8, 1); mouse.sync()
        mouse.raw(1, 0x110, 1); mouse.sync()
        usleep(100_000)
        let count = Int(yl_read_events(fd, &events, 64))
        XCTAssertEqual(events.prefix(max(count, 0)).filter { $0.type != 0 }.map(\.code), [8, 0x110])
        mouse.raw(1, 0x110, 0); mouse.sync()
    }
}
