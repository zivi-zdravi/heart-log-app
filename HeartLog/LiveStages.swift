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
        return BandNight.stages(secs, fallback: (onset / 1000, wake / 1000), tuning: StageCalibration.tuning)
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

    /// After new settings, every live night is staged again.
    static func forgetTriedWindows() {
        windowsLock.lock(); defer { windowsLock.unlock() }
        UserDefaults.standard.removeObject(forKey: windowsKey)
    }

    private static func setTriedWindow(_ key: String, _ w: (onset: Int64, wake: Int64)) {
        windowsLock.lock(); defer { windowsLock.unlock() }
        var all = (UserDefaults.standard.dictionary(forKey: windowsKey) as? [String: String]) ?? [:]
        all[key] = "\(w.onset),\(w.wake)"
        UserDefaults.standard.set(all, forKey: windowsKey)
    }

    // MARK: Checking against band nights

    /// For each night the band staged, stages the same span from the live
    /// readings alone and compares the two, 30 seconds at a time, with the
    /// standard settings and with this person's calibrated ones.
    static func comparisonReport() -> String {
        let all = StageCalibration.bandNights()
        guard !all.isEmpty else { return "No band-measured nights to compare with." }
        let cal = StageCalibration.current
        let mine = StageCalibration.tuning
        var lines = ["HEART RATE ONLY vs BAND STAGES",
                     "Same span each night. Band stages used heart rate, beat timing and movement; the estimate uses only the live heart rate and beat timing.",
                     ""]
        if let c = cal, c.tuning != .standard {
            lines.append("Your settings, learned from \(c.nights) of your band nights on \(c.at.formatted(date: .abbreviated, time: .omitted)):")
            lines.append("  " + describe(mine))
        } else if let c = cal {
            lines.append("Standard settings: \(c.nights) usable band nights, and the standard settings matched best or there were fewer than \(StageCalibration.minNights).")
        } else {
            lines.append("Standard settings: not calibrated yet.")
        }
        lines.append("")
        var usable: [StageCalibration.Night] = []
        for d in all {
            guard let n = StageCalibration.night(d) else {
                lines.append("\(d.day): not enough live heart rate to estimate")
                continue
            }
            let t = StageCalibration.tally(n, mine)
            let low = n.coverage < StageCalibration.minCoverage
            if !low { usable.append(n) }
            lines.append("\(d.day): same stage \(pct(t.same, t.both)), asleep vs awake \(pct(t.sleepWakeSame, t.both)), live coverage \(pct(Int(n.coverage * 100), 100))" + (low ? " (too little to learn from)" : ""))
            lines.append("  band:     \(mins(t.bandMin))")
            lines.append("  estimate: \(mins(t.liveMin))")
        }
        lines.append("")
        guard !usable.isEmpty else {
            lines.append("None of the band nights had enough live heart rate to compare.")
            return lines.joined(separator: "\n")
        }
        let n = Double(usable.count)
        let std = StageCalibration.tally(usable, .standard)
        let you = StageCalibration.tally(usable, mine)
        lines.append("\(usable.count) NIGHTS WITH GOOD LIVE COVERAGE")
        lines.append("Band average:      \(mins(std.bandMin.mapValues { $0 / n }))")
        lines.append("Standard settings: same stage \(pct(std.same, std.both)), asleep vs awake \(pct(std.sleepWakeSame, std.both))")
        lines.append("  \(mins(std.liveMin.mapValues { $0 / n }))")
        if mine != .standard {
            lines.append("Your settings:     same stage \(pct(you.same, you.both)), asleep vs awake \(pct(you.sleepWakeSame, you.both))")
            lines.append("  \(mins(you.liveMin.mapValues { $0 / n }))")
        }
        // Settings learned on half the nights and tested on the other half,
        // so the check isn't marking its own homework.
        let a = usable.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
        let b = usable.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        if a.count >= 3 && b.count >= 3 {
            var cross = StageCalibration.tally(a, StageCalibration.best(b).tuning)
            cross.add(StageCalibration.tally(b, StageCalibration.best(a).tuning))
            lines.append("Fair test (learned on half the nights, checked on the other half): same stage \(pct(cross.same, cross.both)), asleep vs awake \(pct(cross.sleepWakeSame, cross.both))")
            lines.append("  \(mins(cross.liveMin.mapValues { $0 / n }))")
        }
        lines.append("For reference, picking stages at random would agree about 25 to 35 percent of the time.")
        return lines.joined(separator: "\n")
    }

    static func describe(_ t: CardioStager.Tuning) -> String {
        let a = t.arousalMin == t.arousalMin.rounded() ? "\(Int(t.arousalMin))" : String(format: "%.1f", t.arousalMin)
        return "awake when heart rate rises \(a)+ bpm (or \(String(format: "%.2f", t.arousalSdScale)) of the usual spread) above your sleeping level; REM cut \(String(format: "%.1f", t.remCut)); short wake-ups " + (t.bridgeWake ? "folded into sleep" : "kept")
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
