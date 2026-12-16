import Charts
import SwiftUI

private let lilac = Color(hex: 0xC7A6E8)

/// Body log > Weight (approved mockup, Dec 16): progress to goal, this
/// week's weigh-in with optional measurements, a chart of weigh-ins with the
/// goal line, measurement changes, and the history.
struct WeightView: View {
    @ObservedObject private var store = BodyStore.shared
    @ObservedObject private var app = SettingsStore.shared
    @State private var weight = ""
    @State private var waist = ""
    @State private var hips = ""
    @State private var arm = ""
    @State private var thigh = ""
    @State private var date = Date()
    @State private var problem = ""
    @State private var saved = false
    @State private var editingGoal = false
    @FocusState private var focus: Int?

    private var m: Bool { app.value.metric }
    private var ins: [WeighIn] { store.data.weighIns }
    private var withWeight: [WeighIn] { ins.filter { $0.kg != nil } }
    private var todayKey: String { DayEngine.shared.key(Date()) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Weight").font(Theme.display(30)).foregroundColor(Theme.text)
                progress
                entry
                if withWeight.count >= 2 { chart }
                if ins.contains(where: { $0.measurementCount > 0 }) { measurements }
                if !ins.isEmpty { history }
                Text("Saving a weigh-in also updates the weight in your profile, so calories burned stay accurate. Units are in Settings, Profile and body.")
                    .font(.system(size: 12)).foregroundColor(Theme.dim)
            }
            .padding(20)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { focus = nil } } }
        .sheet(isPresented: $editingGoal) { WeightGoalSheet() }
    }

    // MARK: Progress

    private var progress: some View {
        let goal = store.data.weightGoal(on: todayKey)
        let latest = withWeight.first?.kg
        let start = withWeight.last?.kg
        return Card(accent: lilac) {
            HStack(alignment: .firstTextBaseline) {
                Text("Progress to goal").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text)
                Spacer()
                Button { editingGoal = true } label: {
                    Text(goal.map { "Goal \(Units.weight($0, m)) ›" } ?? "Set a goal ›").font(.system(size: 13)).foregroundColor(Theme.dim)
                        .frame(minHeight: 32)
                }
            }
            if let latest {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Units.one(Units.showWeight(latest, m))).font(Theme.display(34)).foregroundColor(Theme.text)
                    Text(Units.weightUnit(m)).font(.system(size: 15)).foregroundColor(Theme.dim)
                }
                if let goal, let start, abs(start - goal) > 0.05 {
                    let frac = min(1, max(0, (start - latest) / (start - goal)))
                    Bar(fraction: frac, color: lilac, height: 10)
                    HStack {
                        Text("Start \(Units.weight(start, m))").font(.system(size: 12)).foregroundColor(Theme.dim)
                        Spacer()
                        Text("Goal \(Units.weight(goal, m))").font(.system(size: 12)).foregroundColor(Theme.dim)
                    }
                    Text(progressLine(start: start, latest: latest, goal: goal)).font(.system(size: 14)).foregroundColor(Theme.text)
                } else if let start, withWeight.count >= 2 {
                    Text(changeLine(start: start, latest: latest)).font(.system(size: 14)).foregroundColor(Theme.text)
                }
            } else {
                Text("Log your first weigh-in below. That becomes your starting point.").font(.system(size: 14)).foregroundColor(Theme.dim)
            }
        }
    }

    private func changeLine(start: Double, latest: Double) -> String {
        let d = Units.showWeight(abs(latest - start), m)
        if d < 0.05 { return "Same as your first weigh-in" }
        return "\(Units.one(d)) \(Units.weightUnit(m)) \(latest < start ? "down" : "up") since your first weigh-in"
    }

    private func progressLine(start: Double, latest: Double, goal: Double) -> String {
        let losing = goal < start
        let moved = Units.showWeight(losing ? start - latest : latest - start, m)
        let left = Units.showWeight(losing ? latest - goal : goal - latest, m)
        let u = Units.weightUnit(m)
        if left <= 0.05 { return "Goal reached" }
        let dir = losing ? (moved >= 0 ? "down" : "up") : (moved >= 0 ? "up" : "down")
        return "\(Units.one(abs(moved))) \(u) \(dir), \(Units.one(left)) to go"
    }

    // MARK: Entry

    private var entry: some View {
        let lu = Units.lengthUnit(m)
        return Card {
            HStack(alignment: .firstTextBaseline) {
                Text("Weigh-in").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text)
                Spacer()
                DatePicker("Date", selection: $date, in: ...Date(), displayedComponents: .date).labelsHidden()
            }
            field("Weight (\(Units.weightUnit(m)))", $weight, 0, big: true)
            Text("Measurements (optional, \(m ? "centimeters" : "inches"))").font(.system(size: 12)).foregroundColor(Theme.dim).padding(.top, 4)
            HStack(spacing: 10) {
                field("Waist", $waist, 1)
                field("Hips", $hips, 2)
            }
            HStack(spacing: 10) {
                field("Upper arm", $arm, 3)
                field("Thigh", $thigh, 4)
            }
            Text("Fill in any or none, in \(lu). Measure the same side each time for arm and thigh.").font(.system(size: 12)).foregroundColor(Theme.dim)
            if !problem.isEmpty { Text(problem).font(.system(size: 13)).foregroundColor(Theme.orange) }
            Button(saved ? "Saved" : "Save weigh-in") { save() }
                .font(.system(size: 16, weight: .semibold)).foregroundColor(Theme.bg)
                .frame(maxWidth: .infinity, minHeight: 50).background(lilac).clipShape(RoundedRectangle(cornerRadius: 12))
                .buttonStyle(.plain).padding(.top, 4)
        }
    }

    private func field(_ label: String, _ text: Binding<String>, _ tag: Int, big: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 12)).foregroundColor(Theme.dim)
            TextField("--", text: text).keyboardType(.decimalPad).multilineTextAlignment(.center)
                .font(Theme.display(big ? 28 : 20)).foregroundColor(Theme.text)
                .frame(maxWidth: .infinity, minHeight: big ? 60 : 48)
                .background(Theme.bg)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focus == tag ? lilac : Theme.line, lineWidth: 1))
                .focused($focus, equals: tag)
                .accessibilityLabel(label)
        }
    }

    private func save() {
        func value(_ t: String) -> Double?? {
            let s = t.trimmingCharacters(in: .whitespaces)
            if s.isEmpty { return .some(nil) }
            guard let v = Units.parse(s), v > 0 else { return nil }
            return .some(v)
        }
        guard let w = value(weight), let wa = value(waist), let hi = value(hips), let ar = value(arm), let th = value(thigh) else {
            problem = "One of those isn't a number."
            return
        }
        let kg = w.map { Units.kg($0, m) }
        let cms = [wa, hi, ar, th].map { $0.map { Units.cm($0, m) } }
        guard kg != nil || cms.contains(where: { $0 != nil }) else {
            problem = "Enter a weight or at least one measurement."
            return
        }
        if let kg, !(25...350).contains(kg) {
            problem = "That weight doesn't look right. Check the units in Settings, Profile and body."
            return
        }
        if cms.contains(where: { ($0 ?? 50) < 5 || ($0 ?? 50) > 250 }) {
            problem = "A measurement doesn't look right. Check the units in Settings, Profile and body."
            return
        }
        // A weigh-in for today keeps the time now; another day goes at noon.
        let time = Calendar.current.isDateInToday(date) ? Date()
            : (Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date)
        let entry = WeighIn(id: UUID().uuidString, time: Int64(time.timeIntervalSince1970 * 1000), kg: kg,
                            waistCm: cms[0], hipsCm: cms[1], armCm: cms[2], thighCm: cms[3])
        store.change { $0.saveWeighIn(entry) }
        // The newest weight also becomes the profile weight (calories burned use it).
        if let kg, store.data.weighIns.first(where: { $0.kg != nil })?.id == entry.id {
            app.value.weightKg = kg
        }
        weight = ""; waist = ""; hips = ""; arm = ""; thigh = ""; problem = ""; date = Date()
        focus = nil
        saved = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { saved = false }
    }

    // MARK: Chart

    private struct Point: Identifiable { let id: String; let date: Date; let value: Double }

    private var chart: some View {
        let points = withWeight.reversed().map { w in
            Point(id: w.id, date: Date(timeIntervalSince1970: Double(w.time) / 1000), value: Units.showWeight(w.kg ?? 0, m))
        }
        let first = points.first?.date ?? Date(), last = max(points.last?.date ?? Date(), Date())
        // The goal as a step line: each day shows the goal it had.
        var goalPoints: [Point] = []
        let cal = Calendar.current
        var d = cal.startOfDay(for: first)
        while d <= last {
            if let g = store.data.weightGoal(on: DayEngine.shared.key(d)) {
                goalPoints.append(Point(id: "g\(goalPoints.count)", date: d, value: Units.showWeight(g, m)))
            }
            guard let n = cal.date(byAdding: .day, value: 1, to: d) else { break }
            d = n
        }
        let values = points.map(\.value) + goalPoints.map(\.value)
        let lo = (values.min() ?? 0) - 2, hi = (values.max() ?? 0) + 2
        return Card(accent: lilac) {
            HStack(alignment: .firstTextBaseline) {
                Text("Weigh-ins").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text)
                Spacer()
                Text("Since \(first.formatted(.dateTime.month(.abbreviated).day()))").font(.system(size: 13)).foregroundColor(Theme.dim)
            }
            Chart {
                ForEach(goalPoints) { p in
                    LineMark(x: .value("Day", p.date), y: .value("Goal", p.value), series: .value("Line", "Goal"))
                        .foregroundStyle(lilac.opacity(0.7))
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 5]))
                        .interpolationMethod(.stepEnd)
                }
                ForEach(points) { p in
                    LineMark(x: .value("Day", p.date), y: .value(Units.weightUnit(m), p.value), series: .value("Line", "Weight"))
                        .foregroundStyle(lilac)
                    PointMark(x: .value("Day", p.date), y: .value(Units.weightUnit(m), p.value))
                        .foregroundStyle(lilac)
                }
            }
            .chartYScale(domain: lo...hi)
            .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in AxisGridLine(); AxisValueLabel() } }
            .frame(height: 150)
            Text("One dot per weigh-in. Dashed: your goal, as it was on each day.").font(.system(size: 12)).foregroundColor(Theme.dim)
        }
    }

    // MARK: Measurements

    private var measurements: some View {
        let rows: [(String, KeyPath<WeighIn, Double?>)] = [("Waist", \.waistCm), ("Hips", \.hipsCm), ("Upper arm", \.armCm), ("Thigh", \.thighCm)]
        return Card {
            Text("Measurements since you started").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text)
            HStack(alignment: .top, spacing: 8) {
                ForEach(rows, id: \.0) { row in
                    let values = ins.compactMap { $0[keyPath: row.1] }   // newest first
                    VStack(spacing: 2) {
                        Text(row.0).font(.system(size: 12)).foregroundColor(Theme.dim).lineLimit(1).minimumScaleFactor(0.8)
                        Text(values.first.map { Units.one(Units.showLength($0, m)) } ?? "--").font(.system(size: 17, weight: .semibold)).foregroundColor(Theme.text)
                        Text(delta(values)).font(.system(size: 12)).foregroundColor(values.count >= 2 ? lilac : Theme.dim)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            Text("\(m ? "Centimeters" : "Inches"), latest vs your first measurement.").font(.system(size: 12)).foregroundColor(Theme.dim)
        }
    }

    private func delta(_ newestFirst: [Double]) -> String {
        guard newestFirst.count >= 2, let a = newestFirst.first, let b = newestFirst.last else { return " " }
        let d = Units.showLength(a - b, m)
        if abs(d) < 0.05 { return "same" }
        return (d < 0 ? "−" : "+") + Units.one(abs(d))
    }

    // MARK: History

    private var history: some View {
        VStack(spacing: 0) {
            ForEach(Array(ins.prefix(30).enumerated()), id: \.element.id) { i, w in
                if i > 0 { Divider().overlay(Theme.track) }
                row(w)
            }
        }
        .padding(.horizontal, 16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func row(_ w: WeighIn) -> some View {
        let d = Date(timeIntervalSince1970: Double(w.time) / 1000)
        let n = w.measurementCount
        return HStack(alignment: .firstTextBaseline) {
            (Text(d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())).foregroundColor(Theme.text)
             + Text(n > 0 ? "  + \(n) measurement\(n == 1 ? "" : "s")" : "").font(.system(size: 13)).foregroundColor(Theme.dim))
            Spacer()
            Text(w.kg.map { Units.weight($0, m) } ?? "measurements").fontWeight(.semibold).foregroundColor(Theme.text)
        }
        .font(.system(size: 15))
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Delete weigh-in", role: .destructive) { store.change { $0.weighIns.removeAll { $0.id == w.id } } }
        }
    }
}

/// Setting or changing the weight goal: from today on, or for past days too.
struct WeightGoalSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = BodyStore.shared
    @ObservedObject private var app = SettingsStore.shared
    @State private var text = ""
    @State private var ask = false
    @State private var pickStart = false
    @State private var problem = ""

    private var m: Bool { app.value.metric }
    private var todayKey: String { DayEngine.shared.key(Date()) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("Goal", text: $text).keyboardType(.decimalPad).font(Theme.display(28))
                        Text(Units.weightUnit(m)).foregroundColor(Theme.dim)
                    }
                    if !problem.isEmpty { Text(problem).font(.system(size: 13)).foregroundColor(Theme.orange) }
                } header: {
                    Text("Goal weight")
                } footer: {
                    Text("Your progress and chart count toward this. A change applies from today on unless you choose otherwise.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Weight goal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { trySave() } }
            }
            .confirmationDialog("Change your goal?", isPresented: $ask, titleVisibility: .visible) {
                Button("From today on") { save(past: false) }
                Button("Starting from a date…") { pickStart = true }
                Button("Also change all past days") { save(past: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("From today on keeps your history judged against the goal you had then.")
            }
            .sheet(isPresented: $pickStart) {
                GoalStartSheet { d in
                    if let d { save(from: DayEngine.shared.key(d)) } else { save(past: true) }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium])
        .onAppear { text = store.data.weightGoal(on: todayKey).map { Units.one(Units.showWeight($0, m)) } ?? "" }
    }

    private var kg: Double? { Units.parse(text).map { Units.kg($0, m) } }

    private func trySave() {
        guard let kg, (25...350).contains(kg) else {
            problem = "That goal doesn't look right."
            return
        }
        if store.data.weightGoals.isEmpty { save(past: true) } else { ask = true }
    }

    /// From a chosen day on; days before it keep their goal.
    private func save(from day: String) {
        guard let kg else { return }
        store.change { $0.setWeightGoal(kg, from: day, past: false) }
        dismiss()
    }

    private func save(past: Bool) {
        guard let kg else { return }
        // The first goal ever set counts from the first weigh-in.
        let from = store.data.weightGoals.isEmpty || past
            ? min(todayKey, store.data.weighIns.last.map { DayEngine.shared.key(Date(timeIntervalSince1970: Double($0.time) / 1000)) } ?? todayKey)
            : todayKey
        store.change { $0.setWeightGoal(kg, from: from, past: past) }
        dismiss()
    }
}
