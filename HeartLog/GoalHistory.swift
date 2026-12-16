import Foundation
import SwiftUI

/// The goals a day was held to: calories, macros, water and steps. Saved per
/// day in goalhistory.json once the day is over, so changing a goal later
/// changes today and the days after, never the history. "Also change past
/// days" when changing a goal overwrites the saved ones on purpose.
///
/// The weight goal keeps its own dated changes in the Body log (BodyData).
struct DayGoals: Codable, Equatable {
    var calories: Int
    var protein: Int
    var carbs: Int
    var fat: Int
    var waterOz: Int
    var steps: Int
}

/// What today's goals are worked out from, read on the main thread.
struct GoalInputs {
    var meals: MealSettings
    var app: AppSettings
    var waterOz: Int
    var steps: Int

    @MainActor static func now() -> GoalInputs {
        GoalInputs(meals: MealStore.shared.settings, app: SettingsStore.shared.value,
                   waterOz: WaterStore.shared.goalOz, steps: max(1, NotifyStore.shared.settings.stepGoalCount))
    }

    /// Today's goals. Reads recent days' burn, so call it off the main thread.
    func goals() -> DayGoals {
        let cal = MealStore.goal(settings: meals, appSettings: app).calories
        let t = MacroMath.targets(calories: cal, weightKg: app.weightKg, settings: meals)
        return DayGoals(calories: cal, protein: t.protein, carbs: t.carbs, fat: t.fat, waterOz: waterOz, steps: steps)
    }
}

enum GoalHistory {
    static let fileName = "goalhistory.json"
    private static var url: URL { Store.shared.dir.appendingPathComponent(fileName) }
    private static let lock = NSLock()
    private static var loaded: [String: DayGoals]?

    private static func all() -> [String: DayGoals] {
        if let l = loaded { return l }
        let d = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: DayGoals].self, from: $0) } ?? [:]
        loaded = d
        return d
    }

    private static func write(_ d: [String: DayGoals]) {
        loaded = d
        JSONFile.write(d, to: url)
    }

    private static var todayKey: String { DayEngine.shared.key(Date()) }

    /// The saved goals for a past day, or nil for today, the future, or a day
    /// not saved yet (then the current goals apply).
    static func saved(_ key: String) -> DayGoals? {
        guard key < todayKey else { return nil }
        lock.lock(); defer { lock.unlock() }
        return all()[key]
    }

    /// Days with anything logged that goals apply to (meals, water).
    @MainActor static func loggedDays() -> Set<String> {
        Set(MealStore.shared.data.entries.map(\.day)).union(WaterStore.shared.data.days.keys)
    }

    /// Saves today's goals for every past logged day that has none yet. Run at
    /// launch and whenever a goal screen opens, so a change made there only
    /// reaches today and later.
    @MainActor static func freezePast() async {
        let inputs = GoalInputs.now()
        let today = todayKey
        let days = loggedDays().filter { $0 < today }
        let missing: [String] = {
            lock.lock(); defer { lock.unlock() }
            let have = all()
            return days.filter { have[$0] == nil }
        }()
        guard !missing.isEmpty else { return }
        let g = await Task.detached(priority: .utility) { inputs.goals() }.value
        lock.lock(); defer { lock.unlock() }
        var d = all()
        for k in missing where d[k] == nil { d[k] = g }
        write(d)
    }

    /// "Also change past days": every past logged day takes today's goals.
    @MainActor static func applyToPast() async { await apply(from: "") }

    /// Past logged days from `from` ("2026-12-12") on take today's goals;
    /// earlier days keep theirs. "" means every past day.
    @MainActor static func apply(from: String) async {
        let inputs = GoalInputs.now()
        let today = todayKey
        let days = loggedDays().filter { $0 < today && $0 >= from }
        let g = await Task.detached(priority: .userInitiated) { inputs.goals() }.value
        lock.lock(); defer { lock.unlock() }
        var d = all()
        for k in days { d[k] = g }
        write(d)
    }

    /// A backup's saved goals fill only days this phone has none for.
    static func merge(json: Data) {
        guard let incoming = try? JSONDecoder().decode([String: DayGoals].self, from: json) else { return }
        lock.lock(); defer { lock.unlock() }
        var d = all()
        for (k, v) in incoming where d[k] == nil { d[k] = v }
        write(d)
    }

    /// After a backup restore.
    static func reload() {
        lock.lock(); defer { lock.unlock() }
        loaded = nil
    }
}


/// On a goal screen: changes apply from today on; this offers earlier days too.
struct PastDaysSection: View {
    @State private var picking = false
    @State private var done: String?

    var body: some View {
        Section {
            Button(done ?? "Use these goals for earlier days too") { picking = true }
                .foregroundColor(done == nil ? Theme.blue : Theme.dim)
                .sheet(isPresented: $picking) {
                    GoalStartSheet { from in
                        Task {
                            await GoalHistory.apply(from: from.map { DayEngine.shared.key($0) } ?? "")
                            done = from.map { "Applied from \($0.formatted(.dateTime.month(.abbreviated).day()))" } ?? "Applied to all past days"
                        }
                    }
                }
        } footer: {
            Text("Changes here apply from today on. Past days keep the goals they had, so your history stays true to what you were aiming for.")
        }
    }
}

/// Picks the first day a goal change should count from: a date, or every past day.
struct GoalStartSheet: View {
    /// The chosen first day, or nil for all past days.
    let onPick: (Date?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var date = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text("Days before the one you pick keep the goals they had. Handy when you're catching up on logging, or your diet changed a few days ago.")
                    .font(.system(size: 14)).foregroundColor(Theme.dim)
                DatePicker("Starting from", selection: $date, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .tint(Theme.green)
                Button("Apply from \(date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))") {
                    onPick(Calendar.current.startOfDay(for: date))
                    dismiss()
                }
                .buttonStyle(TintButton(color: Theme.green))
                Button("All past days instead") {
                    onPick(nil)
                    dismiss()
                }
                .font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.blue)
                .frame(maxWidth: .infinity, minHeight: 44)
                Spacer(minLength: 0)
            }
            .padding(20)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Apply goals from")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }
}
