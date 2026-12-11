import Foundation
import Testing
@testable import AIUsage

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let hour: TimeInterval = 3_600

/// A limit `elapsedHours` into a window of `periodHours`, with `used` percent used.
private func window(_ used: Double, elapsed elapsedHours: Double, period periodHours: Double = 100) -> UsageWindow {
    UsageWindow(label: "Week", usedPercent: used, resetsAt: now.addingTimeInterval((periodHours - elapsedHours) * hour),
                period: periodHours * hour)
}

@Test func paceNeedsPeriodAndReset() {
    #expect(UsageWindow(label: "Week", usedPercent: 50, resetsAt: now.addingTimeInterval(hour)).pace(at: now) == nil)
    #expect(UsageWindow(label: "Week", usedPercent: 50, period: hour).pace(at: now) == nil)
    #expect(UsageWindow(label: "Week", usedPercent: 50, resetsAt: now, period: 0).pace(at: now) == nil)
}

@Test func paceMarkClampsAndHidesAtTheStart() throws {
    #expect(window(0, elapsed: 25).pace(at: now) == Pace(expected: 25, untilReset: 75 * hour))
    // A window not begun yet, or barely begun, has no mark; one that should have reset is full.
    #expect(window(0, elapsed: -5).pace(at: now) == nil)
    #expect(window(0, elapsed: 1).pace(at: now) == nil)
    #expect(try #require(window(0, elapsed: 1.5).pace(at: now)).expected == 1.5)
    #expect(window(50, elapsed: 150).pace(at: now) == Pace(expected: 100, untilReset: 0))
}

@Test func paceRunsOutOnlyBeforeTheReset() throws {
    // Behind or on pace never runs out; ahead of it runs out before the reset.
    #expect(window(20, elapsed: 50).pace(at: now)?.runsOutIn == nil)
    #expect(window(50, elapsed: 50).pace(at: now)?.runsOutIn == nil)
    let ahead = try #require(window(80, elapsed: 40).pace(at: now))
    #expect(ahead == Pace(expected: 40, untilReset: 60 * hour, runsOutIn: 10 * hour))
    #expect(ahead.runsOutText == "Runs out in ~10h 0m at this pace")
    #expect(ahead.helpText == """
        The mark is where an even pace would be by now: 40%.
        At the current pace this runs out in about 10h 0m, 2d 2h before it resets.
        """)
    // Too early in the window to project, nothing used, or already full.
    #expect(window(90, elapsed: 9).pace(at: now)?.runsOutIn == nil)
    #expect(window(90, elapsed: 10).pace(at: now)?.runsOutIn == 10 * hour / 9)
    #expect(window(0, elapsed: 50).pace(at: now)?.runsOutIn == nil)
    #expect(window(100, elapsed: 50).pace(at: now)?.runsOutIn == nil)
    #expect(window(130, elapsed: 50).pace(at: now)?.runsOutIn == nil)
    let behind = try #require(window(20, elapsed: 37).pace(at: now))
    #expect(behind.runsOutText == nil)
    #expect(behind.helpText == "The mark is where an even pace would be by now: 37%.")
}

@Test func estimatedResetsHavePace() {
    var monthly = window(82, elapsed: 10 * 24, period: 30 * 24)
    monthly.resetIsEstimate = true
    #expect(monthly.pace(at: now)?.runsOutIn != nil)
}

@Test func durationFormatting() {
    #expect(durationText(26 * hour + 60) == "1d 2h")
    #expect(durationText(4 * hour + 12 * 60 + 59) == "4h 12m")
    #expect(durationText(90) == "1m")
    #expect(durationText(0) == "0m")
    #expect(durationText(-30) == "0m")
    #expect(durationText(.infinity) == "0m")
}
