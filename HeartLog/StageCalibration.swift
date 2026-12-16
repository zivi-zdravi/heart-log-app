import Foundation

/// Per-person tuning of heart-rate-only sleep stages.
///
/// Each phone keeps its own calibration, worked out from that person's own
/// band-measured nights: for each one, the same span is staged again from the
/// live heart rate alone, and a range of settings is scored against the
/// band's stages. The best settings are saved in stagecalibration.json and
/// used for that person's live-estimated nights. A phone with fewer than five
/// usable band nights keeps the standard settings.
struct StageCalibration: Codable, Equatable {
    var tuning: CardioStager.Tuning
    /// Band nights used, and the band night count when it ran (to know when to run again).
    var nights: Int
    var bandNights: Int
    var score: Double
    var standardScore: Double
    var at: Date

    static let fileName = "stagecalibration.json"
    static let minNights = 5
    static let minCoverage = 0.8

    private static var url: URL { Store.shared.dir.appendingPathComponent(fileName) }
    private static let lock = NSLock()
    private static var cached: StageCalibration??

    /// This person's saved calibration, if any.
    static var current: StageCalibration? {
        lock.lock(); defer { lock.unlock() }
        if let c = cached { return c }
        let c = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(StageCalibration.self, from: $0) }
        cached = .some(c)
        return c
    }

    /// The settings for heart-rate-only nights.
    static var tuning: CardioStager.Tuning { current?.tuning ?? .standard }

    private static func save(_ c: StageCalibration) {
        lock.lock(); defer { lock.unlock() }
        JSONFile.write(c, to: url)
        cached = .some(c)
    }

    // MARK: Nights to learn from

    /// One band night, prepared for scoring: the heart-rate-only decision
    /// inputs and the band's stage for each 30-second epoch.
    struct Night {
        var day: String
        var prepared: CardioStager.Prepared
        var bandKinds: [BandStage.Kind?]
        var coverage: Double
    }

    static func bandNights() -> [BandDay] {
        BandHistoryStore.shared.own.values
            .filter { $0.source == "zdravlje" && !($0.stages ?? []).isEmpty }
            .sorted { $0.day < $1.day }
    }

    /// Prepares a band night from the live readings over the band's span.
    static func night(_ d: BandDay) -> Night? {
        guard let band = d.stages, let start = band.first?.start, let end = band.last?.end else { return nil }
        let samples = Store.shared.readSamples(from: start, to: end).filter { $0.t >= start && $0.t < end }
        let secs = LiveStages.seconds(samples)
        guard secs.count >= 1800 else { return nil }
        let input = BandNight.input(secs, from: start / 1000, to: end / 1000)
        guard let f = CardioStager.features(input),
              let p = CardioStager.prepare(motion: f.motion, hr: f.hr, hrSd: f.hrSd, rmssd: f.rmssd, lfhf: f.lfhf,
                                           rk: f.rk, sdnn: f.sdnn, segmentStarts: f.segmentStarts) else { return nil }
        let kinds: [BandStage.Kind?] = (0..<p.nEpoch).map { e -> BandStage.Kind? in
            let i = e * CardioStager.epochSec
            guard i < input.tsMs.count else { return nil }
            return kind(band, Int64(input.tsMs[i]) + 15_000)
        }
        let epochsInSpan = max(1, Int((end - start) / 30_000))
        return Night(day: d.day, prepared: p, bandKinds: kinds, coverage: min(1, Double(p.nEpoch) / Double(epochsInSpan)))
    }

    static func kind(_ list: [BandStage], _ t: Int64) -> BandStage.Kind? {
        var lo = 0, hi = list.count
        while lo < hi {
            let m = (lo + hi) / 2
            if list[m].end <= t { lo = m + 1 } else { hi = m }
        }
        return lo < list.count && list[lo].start <= t ? list[lo].kind : nil
    }

    // MARK: Scoring

    struct Tally {
        var both = 0, same = 0, sleepWakeSame = 0
        var bandWake = 0, bandWakeHit = 0, bandSleep = 0, bandSleepHit = 0
        var bandMin: [BandStage.Kind: Double] = [:], liveMin: [BandStage.Kind: Double] = [:]

        mutating func add(_ o: Tally) {
            both += o.both; same += o.same; sleepWakeSame += o.sleepWakeSame
            bandWake += o.bandWake; bandWakeHit += o.bandWakeHit; bandSleep += o.bandSleep; bandSleepHit += o.bandSleepHit
            for (k, v) in o.bandMin { bandMin[k, default: 0] += v }
            for (k, v) in o.liveMin { liveMin[k, default: 0] += v }
        }

        var sameRate: Double { both == 0 ? 0 : Double(same) / Double(both) }
        var sleepWakeRate: Double { both == 0 ? 0 : Double(sleepWakeSame) / Double(both) }
        /// Stage agreement and asleep-vs-awake agreement weighted so wake,
        /// the rarer class, counts as much as sleep.
        var score: Double {
            let wakeRecall = bandWake == 0 ? 1 : Double(bandWakeHit) / Double(bandWake)
            let sleepRecall = bandSleep == 0 ? 1 : Double(bandSleepHit) / Double(bandSleep)
            return 0.5 * sameRate + 0.5 * (wakeRecall + sleepRecall) / 2
        }
    }

    static func tally(_ n: Night, _ t: CardioStager.Tuning) -> Tally {
        let r = CardioStager.decide(n.prepared, tuning: t)
        var out = Tally()
        let epochMin = Double(CardioStager.epochSec) / 60
        for e in 0..<min(r.stages.count, n.bandKinds.count) {
            let live: BandStage.Kind
            switch r.stages[e] {
            case .wake: live = .wake
            case .rem: live = .rem
            case .nrem: live = r.deep[e] ? .deep : .light
            }
            out.liveMin[live, default: 0] += epochMin
            guard let b = n.bandKinds[e] else { continue }
            out.bandMin[b, default: 0] += epochMin
            out.both += 1
            if b == live { out.same += 1 }
            if (b == .wake) == (live == .wake) { out.sleepWakeSame += 1 }
            if b == .wake { out.bandWake += 1; if live == .wake { out.bandWakeHit += 1 } }
            else { out.bandSleep += 1; if live != .wake { out.bandSleepHit += 1 } }
        }
        return out
    }

    static func tally(_ nights: [Night], _ t: CardioStager.Tuning) -> Tally {
        var out = Tally()
        for n in nights { out.add(tally(n, t)) }
        return out
    }

    /// The settings tried, standard first so it wins ties.
    static var grid: [CardioStager.Tuning] {
        var out: [CardioStager.Tuning] = [.standard]
        for a in [2.0, 3, 4, 5, 6] {
            for k in [0.5, 0.75, 1.0] {
                for r in [0.5, 0.6, 0.7, 0.8, 1.0] {
                    for b in [true, false] {
                        let t = CardioStager.Tuning(arousalMin: a, arousalSdScale: k, remCut: r, bridgeWake: b)
                        if t != .standard { out.append(t) }
                    }
                }
            }
        }
        return out
    }

    static func best(_ nights: [Night]) -> (tuning: CardioStager.Tuning, score: Double) {
        var bestT = CardioStager.Tuning.standard, bestS = -1.0
        for t in grid {
            let s = tally(nights, t).score
            if s > bestS + 1e-9 { bestT = t; bestS = s }
        }
        return (bestT, bestS)
    }

    // MARK: Running

    /// Usable band nights: enough live heart rate over the band's span.
    static func usableNights() -> [Night] {
        bandNights().compactMap(night).filter { $0.coverage >= minCoverage }
    }

    /// Calibrates when the band has staged nights it hasn't learned from yet.
    /// Returns true when the saved settings changed. Call off the main thread.
    @discardableResult
    static func runIfNeeded() -> Bool {
        let count = bandNights().count
        if let c = current, c.bandNights == count { return false }
        guard count >= minNights else { return false }
        let nights = usableNights()
        guard nights.count >= minNights else {
            // Too few usable nights: remember the count so this isn't retried every launch.
            let c = StageCalibration(tuning: .standard, nights: nights.count, bandNights: count, score: 0, standardScore: 0, at: Date())
            let changed = current?.tuning != .standard
            save(c)
            return changed
        }
        let b = best(nights)
        let c = StageCalibration(tuning: b.tuning, nights: nights.count, bandNights: count, score: b.score,
                                 standardScore: tally(nights, .standard).score, at: Date())
        let changed = current?.tuning != c.tuning
        save(c)
        return changed
    }

    /// At launch: calibrate if needed, and if the settings changed, work the
    /// live-estimated nights out again.
    static func runInBackground() {
        DispatchQueue.global(qos: .utility).async {
            guard runIfNeeded() else { return }
            LiveStages.forgetTriedWindows()
            if let earliest = BandHistoryStore.shared.own.values.filter({ $0.source == LiveStages.source }).map(\.day).min() {
                DayEngine.shared.invalidate(from: earliest)
            }
        }
    }
}
