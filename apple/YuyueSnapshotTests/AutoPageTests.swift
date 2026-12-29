import XCTest
@testable import Yuyue

/// 自动翻页: pacing arithmetic and the session state machine (mirrors Android's AutoPageTest and
/// AutoReadingTest).
@MainActor
final class AutoPageTests: XCTestCase {
    func testSmartPacingReadsTheScreen() {
        let o = AutoPageOptions()
        XCTAssertEqual(o.rate, 600)
        XCTAssertEqual(o.duration(units: 0, images: 0), 3, accuracy: 0.001)
        XCTAssertEqual(o.duration(units: 50, images: 0), 5, accuracy: 0.001)
        XCTAssertEqual(o.duration(units: 200, images: 0), 20, accuracy: 0.001)
        XCTAssertEqual(o.duration(units: 400, images: 0), 40, accuracy: 0.001)
        XCTAssertEqual(o.duration(units: 3000, images: 0), 180, accuracy: 0.001)
        // Two pictures add three seconds each.
        XCTAssertEqual(o.duration(units: 200, images: 2), 26, accuracy: 0.001)
        XCTAssertEqual(o.with(rate: 1500).duration(units: 200, images: 0), 8, accuracy: 0.001)
        XCTAssertEqual(o.with(rate: 100).duration(units: 200, images: 0), 120, accuracy: 0.001)
    }

    func testFixedPacingUsesTenths() {
        let fixed = AutoPageOptions(smart: false, rate: 600, speed: 10)
        XCTAssertEqual(fixed.duration(units: 999, images: 9), 30, accuracy: 0.001)
        XCTAssertEqual(fixed.with(speed: 5).duration(units: 0, images: 0), 60, accuracy: 0.001)
        XCTAssertEqual(fixed.with(speed: 20).duration(units: 0, images: 0), 15, accuracy: 0.001)
        XCTAssertEqual(fixed.with(speed: 30).duration(units: 0, images: 0), 10, accuracy: 0.001)
        XCTAssertEqual(fixed.with(speed: 99).duration(units: 0, images: 0), 10, accuracy: 0.001)
        // Fixed pacing ignores what the screen holds.
        XCTAssertEqual(fixed.duration(units: 5000, images: 8), 30, accuracy: 0.001)
    }

    func testTouchPauseStopAndRestartInvalidateTheCycle() {
        let auto = AutoPage()
        var restored = 0
        auto.onStop = { restored += 1 }
        let options = AutoPageOptions(scroll: true, minutes: 15)
        auto.begin(options)
        XCTAssertEqual(auto.mode, .running)
        XCTAssertEqual(auto.remaining, 900, accuracy: 0.001)
        let token = auto.generation

        auto.touch(true)
        XCTAssertTrue(auto.touching)
        XCTAssertNotEqual(auto.generation, token, "holding a finger restarts the countdown")
        auto.touch(false)
        XCTAssertFalse(auto.touching)
        XCTAssertTrue(auto.released, "scrolling resumes after a short grace")
        auto.reset()
        XCTAssertNil(auto.startedAt)

        auto.show()
        XCTAssertEqual(auto.mode, .paused)
        XCTAssertTrue(auto.panel)
        auto.start()
        XCTAssertEqual(auto.mode, .running)
        XCTAssertFalse(auto.panel)

        // Starting again with the same timer keeps what is left; another time restarts it.
        auto.remaining = 42
        auto.begin(options)
        XCTAssertEqual(auto.remaining, 42, accuracy: 0.001)
        auto.begin(options.with(minutes: 30))
        XCTAssertEqual(auto.remaining, 1800, accuracy: 0.001)

        auto.stop()
        XCTAssertEqual(auto.mode, .off)
        XCTAssertNil(auto.options)
        XCTAssertEqual(restored, 1, "the reader's own layout is restored once")
        auto.stop()
        XCTAssertEqual(restored, 1, "a session that was already off restores nothing")
    }

    func testResetOnlyRestartsARunningSession() {
        let auto = AutoPage()
        auto.begin(AutoPageOptions())
        let runningToken = auto.generation
        auto.reset()
        XCTAssertEqual(auto.mode, .running)
        XCTAssertNotEqual(auto.generation, runningToken)
        auto.pause()
        let pausedToken = auto.generation
        auto.reset()
        XCTAssertEqual(auto.mode, .paused)
        XCTAssertEqual(auto.generation, pausedToken)
    }

    func testGuideColoursAreDistinctAndNoneIsClear() {
        let inks = AutoPageGuide.allCases.map(\.ink)
        XCTAssertEqual(inks[0], .clear)
        XCTAssertEqual(Set(AutoPageGuide.allCases).count, 6)
        for g in AutoPageGuide.allCases.dropFirst() {
            XCTAssertFalse(g.title.isEmpty)
        }
    }
}

private extension AutoPageOptions {
    func with(smart: Bool? = nil, rate: Int? = nil, speed: Int? = nil, minutes: Int? = nil) -> AutoPageOptions {
        var o = self
        if let smart { o.smart = smart }
        if let rate { o.rate = rate }
        if let speed { o.speed = speed }
        if let minutes { o.minutes = minutes }
        return o
    }
}
