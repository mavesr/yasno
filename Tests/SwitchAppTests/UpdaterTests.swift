import XCTest
@testable import SwitchApp

final class UpdaterTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Kyiv")!
        return calendar
    }()
    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute))!
    }

    func testVersionOrder() {
        XCTAssertTrue(Updater.isNewer("0.2.21", than: "0.2.20"))
        XCTAssertTrue(Updater.isNewer("0.3", than: "0.2.20"))
        XCTAssertTrue(Updater.isNewer("0.2.100", than: "0.2.99"))
        XCTAssertFalse(Updater.isNewer("0.2.20", than: "0.2.20"))
        XCTAssertFalse(Updater.isNewer("0.2.20.0", than: "0.2.20"))
        XCTAssertFalse(Updater.isNewer("0.2.19", than: "0.2.20"))
        XCTAssertFalse(Updater.isNewer("0.2.21-beta", than: "0.2.20"))
        XCTAssertFalse(Updater.isNewer("", than: "0.2.20"))
    }

    func testNextCheckIsTheNextNinePM() {
        XCTAssertEqual(Updater.nextCheck(after: date(28, 9, 56), calendar: calendar), date(28, 21))
        XCTAssertEqual(Updater.nextCheck(after: date(28, 21), calendar: calendar), date(29, 21))
        XCTAssertEqual(Updater.nextCheck(after: date(28, 22, 30), calendar: calendar), date(29, 21))
    }

    func testMissedCheckCatchesUpAfterSleep() {
        XCTAssertTrue(Updater.missedCheck(lastCheck: nil, now: date(28, 10), calendar: calendar))
        XCTAssertFalse(Updater.missedCheck(lastCheck: date(27, 21, 1), now: date(28, 10), calendar: calendar))
        XCTAssertTrue(Updater.missedCheck(lastCheck: date(27, 21, 1), now: date(28, 23), calendar: calendar))
        XCTAssertFalse(Updater.missedCheck(lastCheck: date(28, 21, 2), now: date(28, 23), calendar: calendar))
    }

    func testNextFireKeepsAnEarlierCatchUpAndHonoursANetworkRetry() {
        let now = date(28, 23)
        // A missed 21:00: caught up five minutes after launch or wake.
        XCTAssertEqual(Updater.nextFire(now: now, lastCheck: date(27, 21, 1), pending: nil, retry: nil, calendar: calendar),
                       now.addingTimeInterval(300))
        // A second wake two minutes later keeps the catch-up already due, it does not push it.
        let pending = now.addingTimeInterval(180)
        XCTAssertEqual(Updater.nextFire(now: now, lastCheck: date(27, 21, 1), pending: pending, retry: nil, calendar: calendar), pending)
        // After a network failure the retry decides, not another five-minute catch-up.
        let retry = now.addingTimeInterval(900)
        XCTAssertEqual(Updater.nextFire(now: now, lastCheck: date(27, 21, 1), pending: nil, retry: retry, calendar: calendar), retry)
        // Nothing missed: the next 21:00.
        XCTAssertEqual(Updater.nextFire(now: date(28, 10), lastCheck: date(27, 21, 1), pending: nil, retry: nil, calendar: calendar),
                       date(28, 21))
    }

    func testRepositoryComesOnlyFromTheWebsiteEdition() {
        XCTAssertEqual(Updater.repository(info: ["YasnoUpdateRepository": "mavesr/yasno"], sandboxed: false), "mavesr/yasno")
        XCTAssertNil(Updater.repository(info: ["YasnoUpdateRepository": "mavesr/yasno"], sandboxed: true))
        XCTAssertNil(Updater.repository(info: [:], sandboxed: false))
        XCTAssertNil(Updater.repository(info: ["YasnoUpdateRepository": "mavesr"], sandboxed: false))
    }

    private func release(_ tag: String, assets: [String], draft: Bool = false, prerelease: Bool = false) -> Data {
        let list = assets.map { ["name": $0, "browser_download_url": "https://github.com/mavesr/yasno/releases/download/\(tag)/\($0)"] }
        return try! JSONSerialization.data(withJSONObject: ["tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": list])
    }

    func testParsePicksTheApplicationArchive() throws {
        let parsed = try Updater.parse(release("v0.2.21", assets: ["Yasno-0.2.21-arm64-notarized.dmg", "Yasno-0.2.21-arm64.zip"]))
        XCTAssertEqual(parsed?.version, "0.2.21")
        XCTAssertEqual(parsed?.archive.lastPathComponent, "Yasno-0.2.21-arm64.zip")
    }

    func testParseSkipsDraftsAndPrereleases() throws {
        XCTAssertNil(try Updater.parse(release("v0.2.21", assets: ["Yasno-0.2.21-arm64.zip"], prerelease: true)))
        XCTAssertNil(try Updater.parse(release("v0.2.21", assets: ["Yasno-0.2.21-arm64.zip"], draft: true)))
    }

    func testParseRejectsAReleaseWithoutTheMatchingArchive() {
        XCTAssertThrowsError(try Updater.parse(release("v0.2.21", assets: ["Yasno-0.2.21-arm64-notarized.dmg"])))
        XCTAssertThrowsError(try Updater.parse(release("v0.2.21", assets: ["Yasno-0.2.20-arm64.zip"])))
        XCTAssertThrowsError(try Updater.parse(release("latest", assets: ["Yasno-latest-arm64.zip"])))
    }

    func testOnlyDeveloperIDRequirementsAreAccepted() {
        let developerID = #"identifier "local.yasno.switcher" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = NJXU5X745X"#
        let development = #"identifier "local.yasno.switcher" and anchor apple generic and certificate leaf[subject.CN] = "Apple Development: Mykhailo Honieiev (ABCDE12345)" and certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */"#
        XCTAssertTrue(Updater.isDeveloperID(developerID))
        XCTAssertFalse(Updater.isDeveloperID(development))
        XCTAssertFalse(Updater.isDeveloperID(#"cdhash H"0123""#))
    }

    func testTranslocatedOrForeignLocationsAreNotReplaced() {
        XCTAssertThrowsError(try Updater.checkLocation(URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/1/d/Ясно.app")))
        XCTAssertThrowsError(try Updater.checkLocation(URL(fileURLWithPath: "/usr/bin/true")))
    }

    /// 0.2.33: a self-update left the old copy hung. AppKit waits for shutdown in a nested event
    /// loop, shutdown answers on the main queue, and the update quits from a main-actor task.
    @MainActor func testQuittingAfterAnUpdateLetsShutdownAnswer() {
        /// What `NSApp.terminate` does with `.terminateLater`, with `AppModel.shutdown` answering.
        func quit(within limit: TimeInterval) -> Bool {
            var answered = false
            DispatchQueue.global().async { DispatchQueue.main.async { answered = true } }
            let end = Date().addingTimeInterval(limit)
            while !answered, Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
            return answered
        }
        let direct = expectation(description: "direct"), outside = expectation(description: "outside")
        Task { @MainActor in
            XCTAssertFalse(quit(within: 0.5), "a nested loop now drains the main queue: outsideMainQueue is no longer needed")
            direct.fulfill()
        }
        wait(for: [direct], timeout: 5)
        Task { @MainActor in
            Updater.outsideMainQueue {
                XCTAssertTrue(quit(within: 3))
                outside.fulfill()
            }
        }
        wait(for: [outside], timeout: 5)
    }

    func testRelaunchEndsACopyThatDoesNotQuit() throws {
        let stuck = Process()
        stuck.executableURL = URL(fileURLWithPath: "/bin/sh")
        stuck.arguments = ["-c", "trap '' TERM; while :; do /bin/sleep 0.1; done"]
        try stuck.run()
        defer { if stuck.isRunning { kill(stuck.processIdentifier, SIGKILL) } }
        // The path does not exist, so nothing opens at the end.
        let started = Date()
        XCTAssertFalse(Updater.run("/bin/sh", Updater.relaunchArguments(pid: stuck.processIdentifier, path: "/nonexistent/Ясно.app",
                                                                        quiet: true, limit: 1)))
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.7)
        stuck.waitUntilExit()
        XCTAssertEqual(stuck.terminationReason, .uncaughtSignal)
    }
}
