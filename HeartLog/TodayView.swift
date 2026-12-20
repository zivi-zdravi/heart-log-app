import Combine
import SwiftUI

struct DaySummary {
    var hasData = false
    var strain = 0.0
    var hrv: Double?
    var resting: Int?
    var calories: Double?
    var coverage = 0.0
    var suggestions: [Metrics.Span] = []

    /// `phoneMoves` are walks and runs the iPhone itself noticed (PhoneMotion).
    /// Since Dec 13, 2026 the band no longer hands over its own walk label, so
    /// without them only heart rate above zone 1 could start a suggestion, and
    /// an easy walk often stays below it.
    static func compute(day: Date, settings: AppSettings, activities: [ActivityRecord], phoneMoves: [Metrics.Span] = []) -> DaySummary {
        let start = Int64(day.timeIntervalSince1970 * 1000)
        let dayEnd = Int64((Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day).timeIntervalSince1970 * 1000)
        let now = Store.nowMs()
        let end = min(dayEnd, now)
        guard end > start else { return DaySummary() }
        let live = Store.shared.readSamples(from: start, to: end)
        let band = BandCapture.shared.seconds(from: start / 1000, to: (end + 999) / 1000)
        // Strain, calories and suggestions use the band's record where the live stream was silent.
        let samples = HRFill.merge(live: live, band: band).filter { $0.t >= start && $0.t < end }
        var s = DaySummary()
        s.hasData = !samples.isEmpty
        guard s.hasData else { return s }
        let bounds = settings.zoneBounds
        let zones = Metrics.zoneSeconds(samples, bounds)
        s.strain = Metrics.strain(zoneSeconds: zones)
        let hour: Int64 = 3_600_000
        s.hrv = Metrics.hrv(samples.filter { $0.t >= start + 2 * hour && $0.t < start + 6 * hour })
        s.resting = Metrics.restingHR(samples.filter { $0.t < start + 8 * hour })
        s.coverage = zones.reduce(0, +) * 1000 / Double(end - start)
        if let body = settings.body {
            s.calories = Metrics.calories(samples, body: body, bounds: bounds, elapsedMinutes: Double(end - start) / 60_000)
        }
        let taken = activities.map { (start: $0.start, end: $0.end ?? now) }
        let found = Metrics.detectActivities(samples, threshold: bounds[0]) + HRFill.moves(band.filter { $0.t * 1000 >= start })
            + phoneMoves.filter { $0.end > start && $0.start < end }
        s.suggestions = HRFill.union(found).filter { span in
            span.end < now - 3 * 60_000 && !taken.contains { span.start < $0.end && $0.start < span.end }
        }
        return s
    }
}

struct TodayView: View {
    let openActivity: () -> Void
    let openMeals: () -> Void
    let openSleep: (Date) -> Void

    @ObservedObject private var rec = Recorder.shared
    @ObservedObject private var acts = ActivityStore.shared
    @ObservedObject private var settings = SettingsStore.shared
    @StateObject private var steps = StepsProvider()
    @ObservedObject private var ai = AIStore.shared
    @State private var asking = false
    @ObservedObject private var nav = AppNav.shared
    private var day: Date { nav.day }
    @State private var summary = TodayMemo.summary[Calendar.current.startOfDay(for: Date())] ?? DaySummary()
    @State private var record: DayRecord? = TodayMemo.record[Calendar.current.startOfDay(for: Date())]
    private let refresh = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private var isToday: Bool { Calendar.current.isDateInToday(day) }

    var body: some View {
        NavigationStack(path: $nav.todayPath) {
            ScrollView {
                morningSky
                VStack(alignment: .leading, spacing: 12) {
                    header
                    if isToday {
                        alerts
                        liveCard
                    }
                    scores
                    ForEach(summary.suggestions, id: \.self) { suggestion($0) }
                    tiles
                    if settings.value.alarmOn { AlarmTile(accent: Theme.green) }
                    BodyLogCard()
                    dayActivities
                    if record?.isWhoop == true && !summary.hasData {
                        Text("From your WHOOP history.").font(.system(size: 13)).foregroundColor(Theme.dim)
                    } else if summary.hasData {
                        Text("Band recorded \(Int(summary.coverage * 100))% of \(isToday ? "today so far" : "this day").")
                            .font(.system(size: 13)).foregroundColor(Theme.dim)
                    } else {
                        Text("No band recordings for this day.").font(.system(size: 13)).foregroundColor(Theme.dim)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .background(GeometryReader { g in
                    Color.clear.preference(key: ScrollTopKey.self, value: g.frame(in: .named("todayScroll")).minY)
                })
            }
            .tabRoot(.today)
            .appPages()
            .coordinateSpace(name: "todayScroll")
            .onPreferenceChange(ScrollTopKey.self) { y in
                // y is where the cards start. Remember it on the first reading,
                // then hide the sky once they've moved up.
                if skyTop == nil { skyTop = y }
                if let top = skyTop, top - y > 24 { hideSky() }
            }
            .background(Theme.bg.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .simultaneousGesture(DragGesture(minimumDistance: 20).onChanged { v in
                if v.translation.height < -20 && abs(v.translation.height) > abs(v.translation.width) { hideSky() }
            })
            .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { v in
                guard abs(v.translation.width) > 60, abs(v.translation.width) > abs(v.translation.height) * 2 else { return }
                move(v.translation.width > 0 ? -1 : 1)
            })
        }
        .task(id: day) { await reload() }
        .onAppear(perform: checkMorning)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in checkMorning() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in skyVisible = false }
        .onDisappear { skyVisible = false }
        .sheet(isPresented: $asking) { AskView(range: .week, topic: .today) }
        .onAppear { Task { await reload() } }
        .onReceive(refresh) { _ in
            // SwiftUI timers keep firing while the band keeps the app awake in
            // the background; recalculating a screen nobody sees every minute,
            // all night, was most of Zdravlje's background battery use.
            guard isToday, UIApplication.shared.applicationState == .active else { return }
            Task { await reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if isToday { Task { await reload() } }
        }
        .onReceive(acts.$all.dropFirst()) { _ in Task { await reload() } }
    }

    private func reload() async {
        Recorder.shared.flushActive()
        let d = day
        let st = settings.value
        let list = acts.all
        let moves = await PhoneMotion.moves(from: d, to: Calendar.current.date(byAdding: .day, value: 1, to: d) ?? d)
        let result = await Task.detached(priority: .userInitiated) {
            DaySummary.compute(day: d, settings: st, activities: list, phoneMoves: moves)
        }.value
        let r = await DayLoader.load(d)
        // A recalculation in progress can come back empty; keep what was showing.
        let key = Calendar.current.startOfDay(for: d)
        let keep = !result.hasData && TodayMemo.summary[key]?.hasData == true
        if !keep { TodayMemo.summary[key] = result }
        if let r { TodayMemo.record[key] = r }
        if d == day {
            summary = TodayMemo.summary[key] ?? result
            record = r ?? TodayMemo.record[key]
        }
        await steps.load(day: d)
    }

    private func move(_ by: Int) { nav.move(by) }

    private var showAsk: Bool { ai.isSetUp && ai.settings.ask }

    @AppStorage("morningSkyDay") private var morningSkyDay = ""
    @State private var skyVisible = false
    @State private var skyTop: CGFloat?

    private func hideSky() {
        guard skyVisible else { return }
        withAnimation(.easeOut(duration: 0.3)) { skyVisible = false }
    }

    private var greetingText: String {
        DetailMath.greeting(hour: Calendar.current.component(.hour, from: Date()), name: settings.value.profileName, serbian: settings.value.serbianGreeting)
    }

    /// First open of the day, before noon: show the morning sky until the person scrolls.
    private func checkMorning() {
        let key = DayEngine.shared.key(Date())
        guard isToday, settings.value.morningSummary, Calendar.current.component(.hour, from: Date()) < 12, morningSkyDay != key else { return }
        morningSkyDay = key
        skyTop = nil
        skyVisible = true
    }

    @ViewBuilder private var morningSky: some View {
        if skyVisible && isToday {
            VStack(alignment: .leading, spacing: 4) {
                Label(greetingText, systemImage: "sun.max.fill").labelStyle(AccentLabel(color: Theme.orange))
                    .font(Theme.display(24)).foregroundColor(Theme.text)
                Text(DetailMath.morningLine(asleepMin: record?.sleep?.asleepMin, recovery: record?.recovery))
                    .font(.system(size: 14)).foregroundColor(Color(hex: 0xC9D3CE))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 18)
            .background(LinearGradient(colors: [Theme.orange.opacity(0.35), Color(hex: 0xC7A6E8).opacity(0.18), Theme.bg.opacity(0)],
                                       startPoint: .top, endPoint: .bottom))
            .transition(.opacity.combined(with: .move(edge: .top)))
            .accessibilityElement(children: .combine)
        }
    }

    private var header: some View {
        HStack(alignment: showAsk ? .bottom : .top) {
            VStack(alignment: .leading, spacing: 0) {
                if isToday && !skyVisible {
                    Text(greetingText).font(.system(size: 13)).foregroundColor(Color(hex: 0xC9D3CE))
                }
                DayChevrons(text: Theme.dayText.string(from: day), canGoForward: !isToday, move: move)
                Text(isToday ? "Today" : Theme.weekday.string(from: day)).font(Theme.display(30)).foregroundColor(Theme.text)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                BandPill()
                if showAsk {
                    Button { asking = true } label: {
                        Label("Ask", systemImage: "sparkle").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.blue)
                            .padding(.horizontal, 14).frame(minHeight: 36)
                            .background(Color(hex: 0x26394A)).clipShape(Capsule())
                    }
                    .accessibilityLabel("Ask about your data")
                }
            }
        }
    }

    @ViewBuilder private var alerts: some View {
        if rec.charging != true, let b = rec.battery, b <= NotifyStore.shared.settings.lowBatteryAt {
            Card { Text("Band battery is at \(b)%. Charge it soon.").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.orange) }
        }
        if let expiry = Signing.expiry, expiry.timeIntervalSinceNow < 2 * 86_400 {
            Card {
                Text(expiry.timeIntervalSinceNow > 0 ? "App needs re-signing by \(expiry.formatted(date: .abbreviated, time: .shortened))" : "App signing has expired")
                    .font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.orange)
                Text("Close Zdravlje, connect your phone to your computer and run Sideloadly. Then reopen Zdravlje.").font(.system(size: 14)).foregroundColor(Theme.dim)
            }
        }
    }

    private var liveCard: some View {
        Card(accent: Theme.orange) {
            HStack {
                Label("Heart rate now", systemImage: "heart.fill").labelStyle(AccentLabel(color: Theme.orange))
                    .font(.system(size: 13)).foregroundColor(Theme.dim)
                Spacer()
                if rec.recording {
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle().fill(Theme.green).frame(width: 8, height: 8)
                            Text("Recording")
                        }
                        .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.green)
                        SyncLine()
                    }
                } else {
                    NavigationLink { SettingsView() } label: {
                        HStack(spacing: 6) {
                            Circle().stroke(Theme.orange, lineWidth: 1.5).frame(width: 8, height: 8)
                            Text("Not recording")
                        }
                        .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.orange)
                    }
                }
            }
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                let gap = LiveGap.minutes(last: rec.lastBeatAt, now: ctx.date)
                VStack(alignment: .leading, spacing: 2) {
                    Text(rec.recording && rec.bpm > 0 && gap == nil ? "\(rec.bpm)" : "--").font(Theme.display(50)).foregroundColor(Theme.text)
                    if rec.recording, let text = LiveGap.text(minutes: gap, status: rec.status, reconnecting: rec.reconnecting, charging: rec.charging == true) {
                        Text(text).font(.system(size: 13)).foregroundColor(Theme.orange)
                    }
                }
            }
            HStack(spacing: 10) {
                Button(acts.current == nil ? "Start activity" : "Return to activity") {
                    acts.pendingStart = true
                    openActivity()
                }
                .buttonStyle(TintButton(color: Theme.orange))
                if settings.value.mealsOn {
                    Button("Log a meal") { openMeals() }
                        .buttonStyle(TintButton(color: Theme.green))
                }
            }
            .padding(.top, 4)
        }
    }


    private var strainValue: Double? { record?.strain ?? (summary.hasData ? summary.strain : nil) }

    private var strainTarget: Double? { record?.recovery.map { SleepMath.strainTarget(recovery: $0) } }

    private var strainColor: Color {
        guard let s = strainValue, let t = strainTarget else { return Theme.blue }
        return s <= t ? Theme.green : s <= t + 2 ? Theme.blue : Theme.orange
    }

    private var strainNote: String? {
        guard let s = strainValue, let t = strainTarget else { return nil }
        let target = Int(t.rounded())
        if s <= t { return "In range for \(isToday ? "today's" : "this day's") recovery (up to \(target))" }
        if s <= t + 2 { return "Slightly over the target of \(target)" }
        return "Well past the target of \(target)"
    }

    private func score(_ v: Double?) -> String { v.map { "\(Int($0.rounded()))" } ?? "--" }

    private var scores: some View {
        let r = record
        return Card(accent: Theme.green) {
            Button { AppNav.shared.open(.recovery(day)) } label: {
                HStack(spacing: 14) {
                    RecoveryRing(value: r?.recovery)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(DetailMath.recoveryHeadline(r?.recovery)).font(.system(size: 18, weight: .semibold)).foregroundColor(Theme.text)
                        Text(DetailMath.recoveryReason(recovery: r?.recovery, hrv: r?.hrv, usualHRV: r?.usualHRV, rhr: r?.rhr, usualRHR: r?.usualRHR))
                            .font(.system(size: 14)).foregroundColor(Color(hex: 0xC9D3CE)).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(r?.recovery == nil)
            .accessibilityHint("Opens Recovery")
            HStack(spacing: 10) {
                Button { openSleep(day) } label: {
                    MiniScore(title: "Sleep", value: score(r?.sleepScore), fraction: r?.sleepScore.map { $0 / 100 }, color: Theme.blue,
                              note: r?.sleep.map { "\(Theme.duration($0.asleepMin * 60)) asleep" })
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Sleep")
                Button { AppNav.shared.open(.strain(day)) } label: {
                    MiniScore(title: "Strain", value: strainValue.map { String(format: "%.1f", $0) } ?? "--", fraction: strainValue.map { $0 / 21 },
                              color: strainColor, note: strainValue == nil ? nil : isToday ? "of 21, so far" : "of 21")
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Strain, in Activity")
            }
            .padding(.top, 4)
            if let note = strainNote { Text(note).font(.system(size: 12)).foregroundColor(Theme.dim) }
        }
    }

    private func suggestion(_ span: Metrics.Span) -> some View {
        Card {
            Text("Looks like an activity, \(Theme.clock(span.start)) to \(Theme.clock(span.end))")
                .font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text)
            HStack(spacing: 10) {
                Button("Save it") { acts.add(type: "Activity", start: span.start, end: span.end) }
                    .buttonStyle(TintButton(color: Theme.green))
                Button("Not an activity") { acts.add(type: "Dismissed", start: span.start, end: span.end, dismissed: true) }
                    .buttonStyle(TintButton(color: Theme.text))
            }
            .padding(.top, 2)
        }
    }

    private var tiles: some View {
        let r = record
        let hrv = r?.hrv ?? summary.hrv
        let rhr = r?.rhr ?? summary.resting
        let cal = r?.calories ?? summary.calories
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            Button { AppNav.shared.open(.hrv(day)) } label: {
                Tile(title: "HRV, overnight", value: hrv.map { "\(Int($0.rounded())) ms" } ?? "--", note: r?.usualHRV.map { "Usually \(Int($0.rounded()))" }, opens: true, accent: Theme.blue, icon: "waveform.path.ecg")
            }
            Button { AppNav.shared.open(.rhr(day)) } label: {
                Tile(title: "Resting heart rate", value: rhr.map { "\($0)" } ?? "--", note: r?.usualRHR.map { "Usually \(Int($0.rounded()))" }, opens: true, accent: Theme.orange, icon: "heart")
            }
            Button { AppNav.shared.open(.steps) } label: {
                Tile(title: steps.fromBand ? "Steps" : "Steps (iPhone)", value: steps.steps.map { $0.formatted() } ?? "--", note: steps.fromBand ? "From your band" : (steps.note.isEmpty ? nil : steps.note), opens: true, accent: Theme.green, icon: "figure.walk")
            }
            Button { AppNav.shared.open(.calories(day)) } label: {
                Tile(title: "Calories burned", value: cal.map { Int($0).formatted() } ?? "--",
                     note: whoopOr(settings.value.body == nil && cal == nil ? "Add your details in Settings" : "Estimate"), opens: true, accent: Theme.orange, icon: "flame")
            }
        }
        .buttonStyle(.plain)
    }

    private func whoopOr(_ note: String) -> String { record?.isWhoop == true ? "WHOOP" : note }

    @ViewBuilder private var dayActivities: some View {
        let start = Int64(day.timeIntervalSince1970 * 1000)
        let end = start + 86_400_000
        let list = acts.saved.filter { $0.start >= start && $0.start < end }
        if !list.isEmpty {
            Card {
                Text("Activities").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text)
                ForEach(list) { a in
                    NavigationLink { ActivitySummaryView(id: a.id) } label: { ActivityRow(record: a) }
                }
            }
        }
    }
}

private struct ScrollTopKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}


/// Under "Recording": "Syncing" while a band download runs, otherwise when the
/// last one finished. Orange once it's been over an hour, since downloads
/// normally happen every 15 minutes.
struct SyncLine: View {
    @ObservedObject private var link = BandLink.shared
    @ObservedObject private var capture = BandCapture.shared

    private var syncing: Bool {
        switch link.syncStatus {
        case .asking, .receiving: return true
        default: return false
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            if link.historyWithheld && !syncing {
                // Nothing is coming to catch up on, so say nothing here; the
                // Band screen in Settings explains.
                EmptyView()
            } else if syncing {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("Syncing")
                }
                .font(.system(size: 12)).foregroundColor(Theme.orange)
            } else if let n = capture.newestRecord, ctx.date.timeIntervalSince(n) > 3600 {
                Text("Catching up, band data to " + Self.when(n, now: ctx.date))
                    .font(.system(size: 12)).foregroundColor(Theme.orange)
            } else if let d = link.lastDownload {
                Text("Synced " + Self.when(d, now: ctx.date))
                    .font(.system(size: 12))
                    .foregroundColor(ctx.date.timeIntervalSince(d) > 3600 ? Theme.orange : Theme.dim)
            }
        }
    }

    static func when(_ d: Date, now: Date) -> String {
        let cal = Calendar.current
        let time = d.formatted(date: .omitted, time: .shortened)
        if cal.isDate(d, inSameDayAs: now) { return time }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return "yesterday \(time)" }
        return d.formatted(.dateTime.month(.abbreviated).day()) + ", " + time
    }
}

/// What Today says when the live heart rate has gone quiet.
enum LiveGap {
    /// Whole minutes since the last reading, once it's been at least two.
    static func minutes(last: Date?, now: Date) -> Int? {
        guard let last else { return nil }
        let m = Int(now.timeIntervalSince(last) / 60)
        return m >= 2 ? m : nil
    }

    static func text(minutes: Int?, status: String, reconnecting: Bool, charging: Bool) -> String? {
        if status == "Waiting for band" || status == "Retrying" {
            return "Band out of reach. It keeps recording and fills in when it's back."
        }
        if status == "Bluetooth is off" { return "Bluetooth is off. Turn it on to see your heart rate." }
        guard let m = minutes else { return nil }
        let span = m < 60 ? "\(m) min" : m < 120 ? "over an hour" : "\(m / 60) hours"
        if charging { return "No heart rate for \(span) (on the charger)" }
        return "No heart rate for \(span)" + (reconnecting ? ", reconnecting" : "")
    }
}

/// The last values Today showed for each day, so switching tabs or a slow
/// recalculation doesn't blank the screen.
enum TodayMemo {
    static var summary: [Date: DaySummary] = [:]
    static var record: [Date: DayRecord] = [:]
}
