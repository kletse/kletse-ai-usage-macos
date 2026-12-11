import Foundation

/// Where a limit stands against an even rate of use over its window.
struct Pace: Equatable {
    /// The percent an even rate would have used by now, 0 to 100.
    var expected: Double
    /// Time left until the window resets; zero once the reset has passed.
    var untilReset: TimeInterval
    /// How long the current rate takes to reach 100%. Only set when that comes before the reset.
    var runsOutIn: TimeInterval?

    /// The hover text for a limit's percentage, explaining the mark and, when the limit runs out
    /// early, by how much.
    var helpText: String {
        var text = "The mark is where an even pace would be by now: \(Int(expected.rounded()))%."
        if let runsOutIn {
            text += "\nAt the current pace this runs out in about \(durationText(runsOutIn)), "
                + "\(durationText(untilReset - runsOutIn)) before it resets."
        }
        return text
    }

    /// The caption under a meter that runs out before it resets, or nil.
    var runsOutText: String? {
        runsOutIn.map { "Runs out in ~\(durationText($0)) at this pace" }
    }
}

extension UsageWindow {
    /// The pace of this limit at `now`, from its period and reset time. Nil when either is unknown,
    /// and at the very start of a window (an even pace of 1% or less), where a mark would only sit
    /// on the empty end. Estimated resets count too: a monthly spend cap is where the pace helps
    /// most, and a reset guessed a day or two off only moves the mark a few percent.
    func pace(at now: Date) -> Pace? {
        guard let period, period > 0, period.isFinite, let resetsAt else { return nil }
        let untilReset = resetsAt.timeIntervalSince(now)
        let elapsed = period - untilReset
        let expected = max(0, min(100, elapsed / period * 100))
        guard expected > 1 else { return nil }
        var pace = Pace(expected: expected, untilReset: max(0, untilReset))
        // Early in a window one burst projects wildly, so the projection waits for a tenth of it.
        let used = displayUsedPercent
        if elapsed * 10 >= period, untilReset > 0, used > 0, used < 100 {
            let untilFull = (100 - used) * elapsed / used
            if untilFull < untilReset { pace.runsOutIn = untilFull }
        }
        return pace
    }
}

/// "2d 3h", "4h 12m", or "12m" for a number of seconds, rounded down; negative counts as zero.
func durationText(_ seconds: TimeInterval) -> String {
    let seconds = seconds.isFinite ? Int(max(0, min(seconds, 1e12))) : 0
    let days = seconds / 86_400, hours = seconds % 86_400 / 3_600, minutes = seconds % 3_600 / 60
    if days > 0 { return "\(days)d \(hours)h" }
    if hours > 0 { return "\(hours)h \(minutes)m" }
    return "\(minutes)m"
}
