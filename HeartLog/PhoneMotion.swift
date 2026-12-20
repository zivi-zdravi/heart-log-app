import CoreMotion
import Foundation

/// The iPhone's own motion chip: its step count (the same steps Apple Health
/// shows for the phone) and its walking and running detection. Needs only
/// Motion & Fitness permission, not Health, so it works in a sideloaded app.
/// The phone keeps about 7 days of this, so daily totals are also saved in
/// phonesteps.json to outlast that.
///
/// Added Dec 20, 2026: the band stopped handing over its stored history
/// (steps and its own walk label) on Dec 13, and the steps Shortcut only
/// updated a few times a day, so Today showed 243 steps after a walk.
enum PhoneMotion {
    /// How far back the phone keeps motion data.
    static let keepDays = 7

    static var stepsAvailable: Bool { CMPedometer.isStepCountingAvailable() }
    static var activityAvailable: Bool { CMMotionActivityManager.isActivityAvailable() }
    static var denied: Bool {
        let s = CMPedometer.authorizationStatus()
        return s == .denied || s == .restricted
    }

    private static let pedometer = CMPedometer()
    private static let activity = CMMotionActivityManager()
    private static let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        return q
    }()

    private static func floorDate() -> Date { Date().addingTimeInterval(-Double(keepDays) * 86_400 + 600) }

    /// Steps the phone counted between two times, or nil when the phone
    /// can't say (no permission, or older than it keeps).
    static func steps(from: Date, to: Date) async -> Int? {
        guard stepsAvailable, !denied else { return nil }
        let start = max(from, floorDate())
        let end = min(to, Date())
        guard end > start else { return nil }
        return await withCheckedContinuation { cont in
            pedometer.queryPedometerData(from: start, to: end) { data, _ in
                cont.resume(returning: data.map { $0.numberOfSteps.intValue })
            }
        }
    }

    /// Stretches of walking or running the phone noticed, as candidate activities.
    static func moves(from: Date, to: Date) async -> [Metrics.Span] {
        guard activityAvailable, CMMotionActivityManager.authorizationStatus() != .denied,
              CMMotionActivityManager.authorizationStatus() != .restricted else { return [] }
        let start = max(from, floorDate())
        let end = min(to, Date())
        guard end > start else { return [] }
        let acts: [CMMotionActivity] = await withCheckedContinuation { cont in
            activity.queryActivityStarting(from: start, to: end, to: queue) { a, _ in cont.resume(returning: a ?? []) }
        }
        let endMs = Int64(end.timeIntervalSince1970 * 1000)
        var segments: [Segment] = []
        for (i, a) in acts.enumerated() {
            let s = Int64(a.startDate.timeIntervalSince1970 * 1000)
            let e = i + 1 < acts.count ? Int64(acts[i + 1].startDate.timeIntervalSince1970 * 1000) : endMs
            segments.append(Segment(start: s, end: e, moving: (a.walking || a.running) && a.confidence != .low))
        }
        var out: [Metrics.Span] = []
        for span in join(segments) {
            // The phone sometimes calls a slow shuffle around the house walking;
            // a real walk shows a steady step rate.
            let steps = await self.steps(from: Date(timeIntervalSince1970: Double(span.start) / 1000),
                                         to: Date(timeIntervalSince1970: Double(span.end) / 1000))
            if keep(span, steps: steps) { out.append(span) }
        }
        return out
    }

    struct Segment: Equatable {
        var start: Int64
        var end: Int64
        var moving: Bool
    }

    /// Joins walking and running segments, bridging stops of up to `maxGapMs`
    /// (a road crossing, a chat at the gate), and keeps stretches at least
    /// `minMinutes` long. Times in milliseconds.
    static func join(_ segments: [Segment], maxGapMs: Int64 = 3 * 60_000, minMinutes: Double = 10) -> [Metrics.Span] {
        var spans: [(start: Int64, end: Int64)] = []
        for s in segments.sorted(by: { $0.start < $1.start }) where s.moving && s.end > s.start {
            if let l = spans.last, s.start - l.end <= maxGapMs {
                spans[spans.count - 1].end = max(l.end, s.end)
            } else {
                spans.append((s.start, s.end))
            }
        }
        return spans.filter { Double($0.end - $0.start) / 60_000 >= minMinutes }.map { Metrics.Span(start: $0.start, end: $0.end) }
    }

    /// A stretch counts as an activity at 40 or more steps a minute on average.
    /// An easy walk is about 90 to 110; pottering around the house is 20 to 45
    /// with stops. Unknown steps keep it (the phone did say walking).
    static func keep(_ span: Metrics.Span, steps: Int?, minPerMinute: Double = 40) -> Bool {
        guard let steps else { return true }
        let mins = Double(span.end - span.start) / 60_000
        return mins > 0 && Double(steps) / mins >= minPerMinute
    }
}
