import Foundation
import HealthKit

/// Reads the iPhone's step count from Apple Health. Read-only; nothing is written to Health.
@MainActor
final class StepsProvider: ObservableObject {
    @Published var steps: Int?
    @Published var note = ""
    /// True when the count came from the band rather than the phone.
    @Published var fromBand = false
    private let store = HKHealthStore()

    /// A day needs at least this many minutes of band records to use the band's count.
    nonisolated static let bandMinutes = 60

    /// The band's own count for a day, when it recorded enough of it. Off the main thread.
    nonisolated static func bandSteps(_ day: Date) async -> Int? {
        let start = Calendar.current.startOfDay(for: day)
        let b = await Task.detached(priority: .userInitiated) { BandCapture.shared.steps(day: start) }.value
        return b.minutes >= bandMinutes ? b.steps : nil
    }

    /// The phone's own count for a day (live for the last 7 days, saved after that).
    nonisolated static func phoneSteps(_ day: Date) async -> Int? {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start
        let saved = PhoneStepsLog.count(start)
        guard let live = await PhoneMotion.steps(from: start, to: end) else { return saved }
        PhoneStepsLog.raise(live, for: start)
        return max(live, saved ?? 0)
    }

    /// Steps for a day: the highest of the band's count, the phone's own
    /// count and the Shortcut's last number, since each one can only fall
    /// short (the band needs wearing, the phone needs carrying, and the
    /// Shortcut is a snapshot from when it last ran). Apple Health is the
    /// fallback when none of them has the day. `band: false` leaves the band out.
    func load(day: Date, band: Bool = true) async {
        let start = Calendar.current.startOfDay(for: day)
        var best: (count: Int, note: String, band: Bool)?
        func offer(_ c: Int?, _ n: String, fromBand: Bool = false) {
            if let c, c > (best?.count ?? -1) { best = (c, n, fromBand) }
        }
        if band { offer(await Self.bandSteps(start), "From your band", fromBand: true) }
        offer(await Self.phoneSteps(start), "From your iPhone")
        if let logged = StepsLog.entry(for: start) {
            offer(logged.count, "From Shortcut, \(Date(timeIntervalSince1970: Double(logged.at) / 1000).formatted(date: .omitted, time: .shortened))")
        }
        if let b = best {
            steps = b.count
            note = b.note
            fromBand = b.band
            return
        }
        fromBand = false
        guard HKHealthStore.isHealthDataAvailable(), let type = HKObjectType.quantityType(forIdentifier: .stepCount) else {
            steps = nil
            note = "Health not available"
            return
        }
        do {
            try await store.requestAuthorization(toShare: Set<HKSampleType>(), read: Set([type as HKObjectType]))
        } catch {
            steps = nil
            if StepsLog.all().isEmpty {
                note = "Set up the steps Shortcut in Settings"
            } else {
                note = Calendar.current.isDateInToday(day) ? "Updates when your Shortcut runs" : "No steps logged this day"
            }
            return
        }
        let end = min(Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day, Date())
        let predicate = HKQuery.predicateForSamples(withStart: day, end: end, options: .strictStartDate)
        let healthStore = store
        let total: Int? = await withCheckedContinuation { cont in
            let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: predicate, options: .cumulativeSum) { _, stats, _ in
                cont.resume(returning: stats?.sumQuantity().map { Int($0.doubleValue(for: .count())) })
            }
            healthStore.execute(query)
        }
        steps = total ?? 0
        note = total == nil ? "No steps found. Check Health access in Settings." : ""
    }
}

extension StepsProvider {
    /// Steps for each day from `from` through `to` (start-of-day dates): the
    /// highest of Apple Health, the Shortcut, the phone's own count and the
    /// band. Days with nothing are left out.
    static func daily(from: Date, to: Date) async -> [Date: Int] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: from)
        let end = min(cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: to)) ?? to, Date())
        var out: [Date: Int] = [:]
        let store = HKHealthStore()
        if HKHealthStore.isHealthDataAvailable(), let type = HKObjectType.quantityType(forIdentifier: .stepCount),
           (try? await store.requestAuthorization(toShare: Set<HKSampleType>(), read: Set([type as HKObjectType]))) != nil {
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
            let health: [Date: Int] = await withCheckedContinuation { cont in
                let q = HKStatisticsCollectionQuery(quantityType: type, quantitySamplePredicate: predicate, options: .cumulativeSum,
                                                    anchorDate: start, intervalComponents: DateComponents(day: 1))
                q.initialResultsHandler = { _, results, _ in
                    var days: [Date: Int] = [:]
                    results?.enumerateStatistics(from: start, to: end) { stats, _ in
                        if let v = stats.sumQuantity()?.doubleValue(for: .count()), v > 0 { days[cal.startOfDay(for: stats.startDate)] = Int(v) }
                    }
                    cont.resume(returning: days)
                }
                store.execute(q)
            }
            out = health
        }
        // Each source can only fall short, so a day keeps its highest count.
        let logged = StepsLog.all()
        var d = start
        while d < end {
            for c in [logged[StepsLog.key(d)]?.count, await phoneSteps(d), await bandSteps(d)] {
                if let c, c > (out[d] ?? 0) { out[d] = c }
            }
            guard let next = cal.date(byAdding: .day, value: 1, to: d) else { break }
            d = next
        }
        return out
    }
}
