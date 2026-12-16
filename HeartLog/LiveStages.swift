import Foundation

/// Rough sleep stages from the live heart rate broadcast alone, for nights the
/// band's own record doesn't cover (since Dec 2026 the band stopped handing
/// over its stored history: WHOOP firmware 50.43 withholds it once the
/// membership token on the band expires).
///
/// Uses the same stager as band nights. Live readings carry no movement, so
/// the stager runs in its heart-rate-only mode (it skips the movement checks
/// when motion is flat). The night's span comes from Zdravlje's heart rate
/// sleep detection, or the times you set yourself. Saved as source "live" so
/// a band-measured night always wins over it.
enum LiveStages {
    static let source = "live"

    /// One record a second from live readings (the last reading in a second
    /// wins for heart rate; all its beats are kept). No movement, no band state.
    static func seconds(_ samples: [Sample]) -> [BandSecond] {
        var bySec: [Int64: (hr: Int, rr: [Int])] = [:]
        for s in samples {
            let t = s.t / 1000
            var cur = bySec[t] ?? (0, [])
            if s.hr > 0 { cur.hr = s.hr }
            cur.rr += s.rr
            bySec[t] = cur
        }
        return bySec.keys.sorted().map { t in
            let v = bySec[t]!
            return BandSecond(t: t, hr: v.hr, rr: v.rr, gravity: nil, steps: 0, activity: 0, sleepState: 0)
        }
    }

    /// Stages for a span (Unix ms), or nil when there isn't enough heart rate.
    static func stage(_ samples: [Sample], onset: Int64, wake: Int64) -> [BandStage]? {
        guard wake - onset >= 3_600_000 else { return nil }
        let secs = seconds(samples.filter { $0.t >= onset && $0.t < wake })
        guard secs.count >= 1800 else { return nil }
        return BandNight.stages(secs, fallback: (onset / 1000, wake / 1000))
    }

    /// The night's live stages for a wake day, saved once the night is over
    /// (20 minutes after waking) and reused while its span stays the same.
    /// Returns nil when the band or an import already staged the night.
    static func night(_ key: String, night: [Sample], window: (onset: Int64, wake: Int64)?, now: Int64) -> [BandStage]? {
        let store = BandHistoryStore.shared
        if let own = store.own[key], own.source != source, !(own.stages ?? []).isEmpty { return nil }
        if !(store.imported[key]?.stages ?? []).isEmpty { return nil }
        guard let w = window ?? SleepMath.detect(night).map({ (onset: $0.onset, wake: $0.wake) }), now - w.wake >= 20 * 60_000 else { return nil }
        // Staging takes a few seconds, and today's numbers are worked out
        // every minute: only stage again when the night's span has moved.
        let saved = store.own[key].flatMap { $0.source == source ? $0.stages : nil }
        if let tried = triedWindow(key), abs(tried.onset - w.onset) <= 5 * 60_000, abs(tried.wake - w.wake) <= 5 * 60_000 {
            return saved
        }
        let st = stage(night, onset: w.onset, wake: w.wake)
        setTriedWindow(key, w)
        if let st { store.setOwn(BandDay(day: key, source: source, stages: st)) }
        return st ?? saved
    }

    /// The span last staged for each wake day (or tried without enough heart rate).
    private static let windowsKey = "liveStageWindows"
    private static let windowsLock = NSLock()

    private static func triedWindow(_ key: String) -> (onset: Int64, wake: Int64)? {
        windowsLock.lock(); defer { windowsLock.unlock() }
        guard let all = UserDefaults.standard.dictionary(forKey: windowsKey) as? [String: String],
              let v = all[key]?.split(separator: ",").compactMap({ Int64($0) }), v.count == 2 else { return nil }
        return (v[0], v[1])
    }

    private static func setTriedWindow(_ key: String, _ w: (onset: Int64, wake: Int64)) {
        windowsLock.lock(); defer { windowsLock.unlock() }
        var all = (UserDefaults.standard.dictionary(forKey: windowsKey) as? [String: String]) ?? [:]
        all[key] = "\(w.onset),\(w.wake)"
        UserDefaults.standard.set(all, forKey: windowsKey)
    }

    // MARK: Checking against band nights

    /// For each night the band staged, stages the same span from the live
    /// readings alone and compares the two, 30 seconds at a time.
    static func comparisonReport() -> String {
        let nights = BandHistoryStore.shared.own.values
            .filter { $0.source == "zdravlje" && !($0.stages ?? []).isEmpty }
            .sorted { $0.day < $1.day }
        guard !nights.isEmpty else { return "No band-measured nights to compare with." }
        var lines = ["HEART RATE ONLY vs BAND STAGES",
                     "Same span each night. Band stages used heart rate, beat timing and movement; the estimate uses only the live heart rate and beat timing.",
                     ""]
        var totals = (both: 0, same: 0, sleepWakeSame: 0, nights: 0, skipped: 0)
        var minutesBand: [BandStage.Kind: Double] = [:], minutesLive: [BandStage.Kind: Double] = [:]
        for d in nights {
            guard let band = d.stages, let start = band.first?.start, let end = band.last?.end else { continue }
            let samples = Store.shared.readSamples(from: start, to: end)
            guard let live = stage(samples, onset: start, wake: end) else {
                lines.append("\(d.day): not enough live heart rate to estimate")
                totals.skipped += 1
                continue
            }
            let c = compare(band: band, live: live, from: start, to: end)
            guard c.both > 0 else {
                lines.append("\(d.day): no overlap")
                totals.skipped += 1
                continue
            }
            totals.both += c.both; totals.same += c.same; totals.sleepWakeSame += c.sleepWakeSame; totals.nights += 1
            let bm = BandDay(day: "", source: "", stages: band).stageMinutes
            let lm = BandDay(day: "", source: "", stages: live).stageMinutes
            for (k, v) in bm { minutesBand[k, default: 0] += v }
            for (k, v) in lm { minutesLive[k, default: 0] += v }
            lines.append("\(d.day): same stage \(pct(c.same, c.both)), asleep vs awake \(pct(c.sleepWakeSame, c.both)), live coverage \(pct(c.both, c.epochs))")
            lines.append("  band:     \(mins(bm))")
            lines.append("  estimate: \(mins(lm))")
        }
        lines.append("")
        if totals.nights > 0 {
            let n = Double(totals.nights)
            lines.append("ALL \(totals.nights) NIGHTS" + (totals.skipped > 0 ? " (\(totals.skipped) skipped)" : ""))
            lines.append("Same stage: \(pct(totals.same, totals.both))")
            lines.append("Asleep vs awake agree: \(pct(totals.sleepWakeSame, totals.both))")
            lines.append("Average night, band:     \(mins(minutesBand.mapValues { $0 / n }))")
            lines.append("Average night, estimate: \(mins(minutesLive.mapValues { $0 / n }))")
            lines.append("For reference, picking stages at random would agree about 25 to 35 percent of the time.")
        } else {
            lines.append("None of the band nights had enough live heart rate to compare.")
        }
        return lines.joined(separator: "\n")
    }

    static func compare(band: [BandStage], live: [BandStage], from: Int64, to: Int64)
        -> (epochs: Int, both: Int, same: Int, sleepWakeSame: Int) {
        func kind(_ list: [BandStage], _ t: Int64) -> BandStage.Kind? {
            var lo = 0, hi = list.count
            while lo < hi {
                let m = (lo + hi) / 2
                if list[m].end <= t { lo = m + 1 } else { hi = m }
            }
            return lo < list.count && list[lo].start <= t ? list[lo].kind : nil
        }
        var epochs = 0, both = 0, same = 0, sw = 0
        var t = from + 15_000
        while t < to {
            epochs += 1
            if let b = kind(band, t), let l = kind(live, t) {
                both += 1
                if b == l { same += 1 }
                if (b == .wake) == (l == .wake) { sw += 1 }
            }
            t += 30_000
        }
        return (epochs, both, same, sw)
    }

    private static func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "--" : "\(Int((Double(a) / Double(b) * 100).rounded()))%" }

    private static func hm(_ m: Double) -> String {
        let t = Int(m.rounded())
        return "\(t / 60):" + String(format: "%02d", t % 60)
    }

    private static func mins(_ m: [BandStage.Kind: Double]) -> String {
        "deep \(hm(m[.deep] ?? 0)), REM \(hm(m[.rem] ?? 0)), light \(hm(m[.light] ?? 0)), awake \(hm(m[.wake] ?? 0))"
    }
}
