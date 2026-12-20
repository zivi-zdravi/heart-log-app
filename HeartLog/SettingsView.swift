import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Settings home: band status on top, then short groups that each open a page.
struct SettingsView: View {
    @ObservedObject private var r = Recorder.shared
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var notify = NotifyStore.shared
    @ObservedObject private var ai = AIStore.shared
    @ObservedObject private var body_ = BodyStore.shared
    @State private var confirmStop = false
    @AppStorage("lastBackup") private var lastBackup = 0.0

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Band").font(.system(size: 15, weight: .semibold))
                        Spacer()
                        if r.recording {
                            Label("Recording", systemImage: "circle.fill").labelStyle(.titleAndIcon)
                                .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.green)
                        } else {
                            Text("Not recording").font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.orange)
                        }
                    }
                    HStack(spacing: 14) {
                        Text((r.battery.map { "\($0)%" } ?? "Battery unknown") + (r.charging == true ? ", charging" : ""))
                        Text(r.recording ? r.status : "Tap the band to wake it, then find it").foregroundColor(Theme.dim).lineLimit(1)
                    }
                    .font(.system(size: 14))
                    HStack(spacing: 10) {
                        NavigationLink { BandDetailsView() } label: {
                            Text(r.recording ? "Band details" : "Find my band").font(.system(size: 14, weight: .semibold))
                                .frame(maxWidth: .infinity, minHeight: 40).background(Theme.raised).clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        if r.recording {
                            Button("Stop recording") { confirmStop = true }
                                .buttonStyle(TintButton(color: Theme.orange))
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            Section("You") {
                link("Profile and body", "Name, weight, height, age, sex", settings.value.profileName, "person.fill", Theme.green) { ProfileBodyView() }
                link("Heart rate zones", "Max and resting, for strain", "\(settings.value.maxHR) / \(settings.value.restingForZones)", "heart.fill", Theme.orange) { ZonesView() }
            }
            Section("What Zdravlje does") {
                link("Notifications", "Battery, water, steps, wind-down", "\(notify.settings.onCount) on", "bell.fill", Theme.blue) { NotificationsView() }
                link("Double-tap", "What a double-tap on the band does", "", "hand.tap.fill", Color(hex: 0xDDE5E0)) { DoubleTapView() }
                link("Meals and water", "Goal, water, avoid list, food database", "", "fork.knife", Theme.green) { MealsSettingsView() }
                link("Body log", "Blood pressure, cycle, menopause", body_.data.settings.anyOn ? "\(body_.data.settings.countOn) on" : "Off", "heart.text.square.fill", Color(hex: 0xC7A6E8)) { BodySettingsView() }
                link("Steps", "The steps Shortcut and how to set it up", StepsLog.lastUpdate.map { "Ran \($0.formatted(date: .omitted, time: .shortened))" } ?? "", "figure.walk", Theme.green) { StepsSettingsView() }
                link("AI", "Home server, what Claude can help with", ai.isSetUp ? "Set up" : "Not set up", "sparkle", Theme.blue) { AISettingsView() }
            }
            Section("Your data") {
                link("Backup and restore", lastBackup > 0 ? "Last backup \(Date(timeIntervalSince1970: lastBackup).formatted(date: .abbreviated, time: .omitted))" : "No backup yet",
                     "", "externaldrive.fill", Color(hex: 0xDDE5E0)) { BackupView() }
                link("Import", "WHOOP history, OpenStrap export", "", "square.and.arrow.down.fill", Color(hex: 0xDDE5E0)) { ImportsView() }
            }
            Section("Help") {
                link("About and troubleshooting", "Firmware, band link, history, recording reports, app signing", "", "info", Theme.line) { AboutView() }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("Settings")
        .confirmationDialog("Stop recording?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { r.stop() }
        } message: {
            Text("Nothing is recorded until you start again.")
        }
    }

    private func link<D: View>(_ title: String, _ note: String, _ value: String, _ icon: String, _ color: Color,
                               @ViewBuilder destination: @escaping () -> D) -> some View {
        NavigationLink(destination: destination) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.bg)
                    .frame(width: 30, height: 30).background(color).clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(note).font(.system(size: 13)).foregroundColor(Theme.dim)
                }
                Spacer()
                if !value.isEmpty { Text(value).font(.system(size: 13)).foregroundColor(Theme.dim).lineLimit(1) }
            }
            .frame(minHeight: 44)
        }
    }
}

private func settingsRow(_ k: String, _ v: String) -> some View {
    HStack {
        Text(k).foregroundColor(Theme.dim)
        Spacer()
        Text(v).multilineTextAlignment(.trailing)
    }
}

private extension View {
    func settingsPage(_ title: String) -> some View {
        self.scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Band details

struct BandDetailsView: View {
    @ObservedObject private var r = Recorder.shared
    @ObservedObject private var link = BandLink.shared
    @State private var confirmStop = false
    @State private var confirmDownload = false

    private var isBusy: Bool {
        switch link.syncStatus {
        case .asking, .receiving: return true
        default: return false
        }
    }

    private var syncText: String {
        switch link.syncStatus {
        case .idle:
            if link.state == .pairingLost { return "The phone lost its pairing with the band. Forget the band in iPhone Settings → Bluetooth, put the band in pairing mode (tap until it flashes blue), then start recording again." }
            if !link.ready { return link.state == .noAnswer ? "The band isn't answering Zdravlje yet. It tries again every 2 minutes, or stop and restart recording." : "Waiting for the band to answer" }
            if link.historyWithheld { return withheldText }
            if let d = link.lastDownload { return "Last download \(d.formatted(date: .omitted, time: .shortened))" }
            return link.downloadOn ? "Waiting for the next download" : "Not tested yet"
        case .asking: return "Asking the band"
        case .receiving(let n): return "Receiving, \(n.formatted()) seconds"
        case .done(let t): return t
        case .failed(let t): return link.historyWithheld ? withheldText : t
        }
    }

    private var withheldText: String {
        "The band is holding back its stored history (its WHOOP membership token has run out). Live heart rate, the alarm and double-tap still work, and sleep stages are estimated from heart rate. Zdravlje checks again every 6 hours."
    }

    var body: some View {
        List {
            Section {
                settingsRow("Battery", (r.battery.map { "\($0)%" } ?? "Unknown") + (r.charging == true ? ", charging" : ""))
                if r.packAttached == true || r.packLevel != nil {
                    settingsRow("Battery pack", r.packLevel.map { "\($0)%" } ?? "On, level not reported yet")
                }
                settingsRow("Connection", r.recording ? r.status : "Not recording")
                if r.recording {
                    Button("Stop recording", role: .destructive) { confirmStop = true }
                } else if r.scanning {
                    ForEach(r.bands.sorted { $0.rssi > $1.rssi }) { b in
                        Button { r.start(b) } label: {
                            HStack {
                                Text(b.name)
                                Spacer()
                                Text(b.rssi > -60 ? "Very close" : b.rssi > -80 ? "Nearby" : "Far").foregroundColor(Theme.dim)
                            }
                        }
                    }
                    if r.bands.isEmpty { Text("Looking. Tap your band to wake it.").foregroundColor(Theme.dim) }
                    Button("Cancel") { r.stopScan() }
                } else {
                    Button("Find my band and start recording") { r.startScan() }
                }
            } footer: {
                Text("Recording keeps going with the phone locked. Swiping the app away stops it. The low battery alert is in Notifications.")
            }
            if link.generation != nil {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Download from band").foregroundColor(Theme.dim)
                        Text(syncText).font(.system(size: 15))
                    }
                    if link.downloadOn {
                        Button("Download now") { link.download() }
                            .disabled(!link.ready || isBusy)
                    } else {
                        Button("Test download") { link.testDownload() }
                            .disabled(!link.ready || isBusy)
                    }
                    Toggle("Download automatically", isOn: Binding(get: { link.downloadOn }, set: { on in
                        if on { confirmDownload = true } else { link.downloadOn = false }
                    }))
                    .disabled(!link.bigTestPassed && !link.downloadOn)
                } footer: {
                    Text(link.downloadOn
                         ? "Zdravlje downloads from the band every 15 minutes while connected, saves each batch, then tells the band it can erase it. Only batches where every piece arrived are confirmed."
                         : "A test asks the band for its stored history and checks that every piece arrives. It never tells the band to erase anything, so OpenStrap still gets everything too. Automatic downloading unlocks after a test batch arrives intact.")
                }
            }
        }
        .settingsPage("Band")
        .confirmationDialog("Let Zdravlje download from the band?", isPresented: $confirmDownload, titleVisibility: .visible) {
            Button("Turn on") { link.downloadOn = true }
        } message: {
            Text("Only do this after exporting from OpenStrap and turning off its Bluetooth. Once Zdravlje confirms a download, the band erases it, and no other app can get it.")
        }
        .confirmationDialog("Stop recording?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { r.stop() }
        } message: {
            Text("Nothing is recorded until you start again.")
        }
    }
}

// MARK: - Profile and body

struct ProfileBodyView: View {
    @ObservedObject private var settings = SettingsStore.shared
    @State private var weight = ""
    @State private var feet = ""
    @State private var inches = ""
    @State private var cm = ""
    @State private var age = ""

    private var metric: Bool { settings.value.metric }

    var body: some View {
        List {
            Section {
                labeled("Name") { TextField("Your name", text: $settings.value.profileName).multilineTextAlignment(.trailing) }
                labeled("Weight") {
                    TextField("0", text: $weight).keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 70)
                    Text(Units.weightUnit(metric)).foregroundColor(Theme.dim)
                }
                .onChange(of: weight) { v in
                    let kg = Units.parse(v).map { Units.kg($0, metric) }
                    // Only a real change: re-showing the same weight in other units mustn't nudge it.
                    if let kg, let old = settings.value.weightKg, abs(kg - old) < 0.05 { return }
                    settings.value.weightKg = kg
                }
                if metric {
                    labeled("Height") {
                        TextField("0", text: $cm).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 60)
                        Text("cm").foregroundColor(Theme.dim)
                    }
                    .onChange(of: cm) { v in
                        let new = Units.parse(v).flatMap { $0 > 0 ? $0 : nil }
                        if let new, let old = settings.value.heightCm, abs(new - old) < 0.5 { return }
                        settings.value.heightCm = new
                    }
                } else {
                    labeled("Height") {
                        TextField("0", text: $feet).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 36)
                        Text("ft").foregroundColor(Theme.dim)
                        TextField("0", text: $inches).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 36)
                        Text("in").foregroundColor(Theme.dim)
                    }
                    .onChange(of: feet) { _ in saveHeight() }
                    .onChange(of: inches) { _ in saveHeight() }
                }
                labeled("Age") {
                    TextField("0", text: $age).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 70)
                }
                .onChange(of: age) { v in settings.value.age = Int(v) }
                Picker("Sex", selection: $settings.value.female) {
                    Text("Female").tag(Bool?.some(true))
                    Text("Male").tag(Bool?.some(false))
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("Used for calorie estimates. Stays on this phone. Changes save automatically. Logging a weigh-in in the Body log updates your weight here too.")
            }
            Section {
                Picker("Units", selection: $settings.value.metric) {
                    Text("US customary").tag(false)
                    Text("Metric").tag(true)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Units")
            } footer: {
                Text(metric ? "Kilograms, centimeters and milliliters for weight, measurements, height and water." : "Pounds, inches and ounces for weight, measurements, height and water.")
                    + Text(" Food portions keep their own units.")
            }
            .onChange(of: settings.value.metric) { _ in fill() }
            Section {
                Toggle(isOn: $settings.value.serbianGreeting) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Greet me in Serbian")
                        Text("English unless this is on").font(.system(size: 13)).foregroundColor(Theme.dim)
                    }
                }
                Toggle(isOn: $settings.value.morningSummary) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Morning summary")
                        Text("First open before noon, until you scroll").font(.system(size: 13)).foregroundColor(Theme.dim)
                    }
                }
            } header: {
                Text("Greetings")
            }
        }
        .settingsPage("Profile and body")
        .onAppear(perform: fill)
    }

    private func fill() {
        weight = settings.value.weightKg.map { Units.one(Units.showWeight($0, metric)) } ?? ""
        if let c = settings.value.heightCm {
            cm = String(Int(c.rounded()))
            let total = Int((c / 2.54).rounded())
            feet = String(total / 12)
            inches = String(total % 12)
        }
        age = settings.value.age.map { "\($0)" } ?? ""
    }

    private func labeled<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 6) {
            Text(label)
            Spacer()
            content()
        }
    }

    private func saveHeight() {
        let f = Int(feet) ?? 0
        let i = Int(inches) ?? 0
        let new: Double? = (f > 0 || i > 0) ? Double(f * 12 + i) * 2.54 : nil
        if let new, let old = settings.value.heightCm, abs(new - old) < 1.3 { return }
        settings.value.heightCm = new
    }
}

// MARK: - Heart rate zones

struct ZonesView: View {
    @ObservedObject private var settings = SettingsStore.shared

    var body: some View {
        List {
            Section {
                Stepper("Max heart rate: \(settings.value.maxHR)", value: $settings.value.maxHR, in: 140...220)
                Stepper("Resting heart rate (for zones): \(settings.value.restingForZones)", value: $settings.value.restingForZones, in: 35...100)
                settingsRow("Zones start at", settings.value.zoneBounds.map { "\($0)" }.joined(separator: ", "))
            } footer: {
                Text("These two numbers set your five heart rate zones, which drive the zone bars and strain. Max is the highest your heart gets in an all-out effort. Resting is your usual low when relaxed. The defaults match your old WHOOP zones, so most people never change them.")
            }
        }
        .settingsPage("Heart rate zones")
    }
}

// MARK: - Steps

struct StepsSettingsView: View {
    @State private var showHelp = false

    var body: some View {
        List {
            Section {
                settingsRow("iPhone steps", PhoneMotion.denied ? "Off" : PhoneMotion.stepsAvailable ? "On" : "Not available")
            } footer: {
                Text(PhoneMotion.denied
                     ? "Turn on Motion & Fitness for Zdravlje in the iPhone's Settings, under Privacy & Security, so steps and walks come straight from your phone."
                     : "Zdravlje reads your iPhone's own step count and walking detection directly, so the Shortcut is no longer needed. Each day keeps the highest count from your phone, the Shortcut or the band.")
            }
            Section {
                settingsRow("Last update from Shortcut", StepsLog.lastUpdate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "None yet")
                Button("How to set up the steps Shortcut") { showHelp = true }
            } footer: {
                Text("The daily steps goal is in Notifications, next to the steps goal alert.")
            }
        }
        .settingsPage("Steps")
        .sheet(isPresented: $showHelp) { StepsHelp() }
    }
}

// MARK: - Import

struct ImportsView: View {
    var body: some View {
        List {
            Section {
                NavigationLink("Import WHOOP history") { ImportView() }
                NavigationLink("Import OpenStrap export") { OpenStrapImportView() }
            } footer: {
                Text("Imports only add days you don't already have.")
            }
        }
        .settingsPage("Import")
    }
}

// MARK: - Backup and restore

struct BackupView: View {
    @ObservedObject private var r = Recorder.shared
    @State private var backupFile: URL?
    @State private var showSave = false
    @State private var showRestore = false
    @State private var busy = false
    @State private var backupStatus = ""
    @AppStorage("lastBackup") private var lastBackup = 0.0

    var body: some View {
        List {
            Section {
                Button(busy ? "Working" : "Back up now") { backUp() }.disabled(busy)
                Button("Restore from a backup") { showRestore = true }.disabled(busy)
                if !backupStatus.isEmpty { Text(backupStatus).font(.footnote) }
            } footer: {
                Text(lastBackup > 0 ? "Last backup: \(Date(timeIntervalSince1970: lastBackup).formatted(date: .abbreviated, time: .shortened)). Restoring only adds data." : "No backup yet. Restoring only adds data.")
            }
        }
        .settingsPage("Backup and restore")
        .fileImporter(isPresented: $showRestore, allowedContentTypes: [.data]) { restore($0) }
        .fileMover(isPresented: $showSave, file: backupFile) { result in
            switch result {
            case .success:
                lastBackup = Date().timeIntervalSince1970
                backupStatus = "Backup saved and checked."
            case .failure(let error):
                backupStatus = "Backup was not saved: \(error.localizedDescription)"
            }
        }
    }

    private func refresh(_ pick: String?) {}

    private func backUp() {
        busy = true
        backupStatus = "Preparing backup"
        r.flushActive()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let stamp = ISO8601DateFormatter().string(from: Date()).prefix(10)
                let out = FileManager.default.temporaryDirectory.appendingPathComponent("heart-log-\(stamp).hlbackup")
                try? FileManager.default.removeItem(at: out)
                try BackupArchive.create(from: Store.shared.dir, to: out)
                _ = try BackupArchive.verify(out)
                DispatchQueue.main.async {
                    busy = false
                    backupStatus = "Choose where to save it"
                    backupFile = out
                    showSave = true
                }
            } catch {
                DispatchQueue.main.async {
                    busy = false
                    backupStatus = "Backup failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func restore(_ picked: Result<URL, Error>) {
        guard case .success(let url) = picked else { return }
        busy = true
        backupStatus = "Checking backup"
        r.flushActive()
        var skip = Set<String>()
        if let s = r.activeSession { skip = ["\(s).samples.csv", "\(s).events.csv"] }
        DispatchQueue.global(qos: .userInitiated).async {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let result = try BackupArchive.restore(url, into: Store.shared.dir, skipping: skip)
                let activities = try result.deferred.contains("activities.json") ? BackupArchive.extract(url, name: "activities.json") : nil
                if result.deferred.contains("history.json"), let h = try BackupArchive.extract(url, name: "history.json") {
                    HistoryStore.shared.merge(json: h)
                } else {
                    HistoryStore.shared.reload()
                }
                AlarmStore.shared.reload()
                WaterStore.shared.reload()
                NotifyStore.shared.reload()
                AIStore.shared.reload()
                if result.deferred.contains(BodyStore.fileName), let b = try BackupArchive.extract(url, name: BodyStore.fileName),
                   let other = try? JSONDecoder().decode(BodyData.self, from: b) {
                    DispatchQueue.main.async { BodyStore.shared.change { _ = $0.merge(other) } }
                } else {
                    BodyStore.shared.reload()
                }
                DoseStore.shared.reload()
                if result.deferred.contains(BandHistoryStore.fileName), let b = try BackupArchive.extract(url, name: BandHistoryStore.fileName) {
                    BandHistoryStore.shared.merge(json: b)
                } else {
                    BandHistoryStore.shared.reload()
                }
                if result.deferred.contains("overrides.json"), let o = try BackupArchive.extract(url, name: "overrides.json") {
                    Overrides.merge(o)
                }
                if result.deferred.contains(GoalHistory.fileName), let g = try BackupArchive.extract(url, name: GoalHistory.fileName) {
                    GoalHistory.merge(json: g)
                } else {
                    GoalHistory.reload()
                }
                let meals = try result.deferred.contains("meals.json") ? BackupArchive.extract(url, name: "meals.json") : nil
                DayEngine.shared.invalidateAll()
                DispatchQueue.main.async {
                    var merged = 0
                    if let data = activities { merged = ActivityStore.shared.merge(data) } else { ActivityStore.shared.load() }
                    SettingsStore.shared.reload()
                    if let m = meals { MealStore.shared.merge(m) } else { MealStore.shared.reload() }
                    busy = false
                    backupStatus = "Restore finished: \(result.added) added, \(result.updated) extended, \(result.kept) already up to date, \(merged) activities merged."
                    refresh(nil)
                }
            } catch {
                DispatchQueue.main.async {
                    busy = false
                    backupStatus = error.localizedDescription
                }
            }
        }
    }

}

// MARK: - About and troubleshooting

struct AboutView: View {
    @State private var previewWelcome = false
    @ObservedObject private var r = Recorder.shared
    @ObservedObject private var link = BandLink.shared
    @ObservedObject private var capture = BandCapture.shared
    @State private var sessions: [String] = []

    /// Shows what the imports put on this phone.
    private var whoopSummary: String {
        let days = HistoryStore.shared.days.values
        let b = days.filter { $0.respRate != nil }.count
        return days.isEmpty ? "None" : "\(days.count) days, \(b) with breathing rate"
    }

    /// Phase 1: what Zdravlje has heard of the band's history.
    private var downloadSummary: String {
        let nights = BandHistoryStore.shared.own.values.filter { $0.source != LiveStages.source }.count
        guard let last = capture.lastData else {
            return nights == 0 ? "Listening, nothing yet" : "\(nights) night\(nights == 1 ? "" : "s") staged"
        }
        let when = Calendar.current.isDateInToday(last) ? last.formatted(date: .omitted, time: .shortened) : last.formatted(date: .abbreviated, time: .shortened)
        return "Last data \(when), \(nights) night\(nights == 1 ? "" : "s") staged"
    }

    /// A time from the band's own clock, shown in phone time.
    private func bandTime(_ v: UInt32?) -> String {
        guard let v else { return "Not reported" }
        let d = Date(timeIntervalSince1970: Double(Int64(v) - Int64(link.clockOffset ?? 0)))
        return Calendar.current.isDateInToday(d) ? d.formatted(date: .omitted, time: .shortened) : d.formatted(date: .abbreviated, time: .shortened)
    }

    private var bandSummary: String {
        let days = BandHistoryStore.shared.imported.values
        let st = days.filter { !($0.stages ?? []).isEmpty }.count
        return days.isEmpty ? "None" : "\(days.count) days, \(st) with sleep stages"
    }


    var body: some View {
        List {
            Section {
                settingsRow("Zdravlje version", "\((Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "--"), build \((Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "--")")
                if let expiry = Signing.expiry {
                    settingsRow(expiry > Date() ? "Re-sign by" : "Signing expired", expiry.formatted(date: .abbreviated, time: .shortened))
                }
                settingsRow("Band firmware", r.firmware ?? (r.infoMissing ? "Not reported by the band" : "Read when the band connects"))
                if let h = r.hardware { settingsRow("Band hardware", h) }
                settingsRow("Band link", link.state.label)
                if let offset = link.clockOffset {
                    settingsRow("Band clock", abs(offset) <= 2 ? "In sync with phone" : "\(offset > 0 ? "Ahead" : "Behind") by \(abs(offset)) s")
                }
                settingsRow("Band download", downloadSummary)
                if let n = capture.newestRecord {
                    settingsRow("Band data up to", Calendar.current.isDateInToday(n) ? n.formatted(date: .omitted, time: .shortened) : n.formatted(date: .abbreviated, time: .shortened))
                }
                if let d = link.dataRange {
                    settingsRow("Band holds data to", bandTime(d.newest))
                    settingsRow("Band read position", bandTime(d.read))
                }
                BandStepsRow()
                settingsRow("WHOOP history", whoopSummary)
                settingsRow("Band days (OpenStrap import)", bandSummary)
            } footer: {
                Text("Read straight from the band, without the WHOOP app. Heart rate comes from the standard broadcast, which keeps working either way.")
            }
            if !sessions.isEmpty {
                Section {
                    NavigationLink("Recording reports") { RecordingReportsView() }
                    NavigationLink("Stage check") { StageCheckView() }
                }
            }
            Section {
                Button("Play the welcome animation") { previewWelcome = true }
            } footer: {
                Text("The welcome new people see after setup. Nothing is changed.")
            }
        }
        .settingsPage("About and troubleshooting")
        .fullScreenCover(isPresented: $previewWelcome) {
            WelcomeBurst(name: SettingsStore.shared.value.profileName) { previewWelcome = false }
                .background(Theme.bg).ignoresSafeArea()
        }
        .onAppear { sessions = Store.shared.sessions() }
    }
}

/// Compares heart-rate-only stages with the band's own stages on the same nights.
struct StageCheckView: View {
    @State private var report = "Calculating"
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Text(report).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                Button(copied ? "Copied" : "Copy report") {
                    UIPasteboard.general.string = report
                    copied = true
                }
            } footer: {
                Text("Works out each band-measured night again from the live heart rate alone and shows how closely it matches. Nothing is saved or changed.")
            }
        }
        .settingsPage("Stage check")
        .onAppear {
            guard report == "Calculating" else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let text = LiveStages.comparisonReport()
                DispatchQueue.main.async { report = text }
            }
        }
    }
}

struct RecordingReportsView: View {
    @ObservedObject private var r = Recorder.shared
    @State private var sessions: [String] = []
    @State private var report = ""
    @State private var selected: String?
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Picker("Recording", selection: Binding(get: { selected ?? "" }, set: { refresh($0) })) {
                    ForEach(sessions, id: \.self) { Text(Report.title($0)).tag($0) }
                }
                Text(report).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                Button(copied ? "Copied" : "Copy report") {
                    UIPasteboard.general.string = report
                    copied = true
                }
                if let id = selected { ShareLink("Save data file", item: Store.shared.samplesURL(id)) }
            }
        }
        .settingsPage("Recording reports")
        .onAppear { refresh(nil) }
    }

    private func refresh(_ pick: String?) {
        r.flushActive()
        sessions = Store.shared.sessions()
        copied = false
        selected = pick ?? sessions.first
        guard let id = selected else {
            report = ""
            return
        }
        report = "Calculating"
        DispatchQueue.global(qos: .userInitiated).async {
            let text = Report.build(id)
            DispatchQueue.main.async { if selected == id { report = text } }
        }
    }
}

struct RootView: View {
    @ObservedObject private var nav = AppNav.shared
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var bodyStore = BodyStore.shared
    @ObservedObject private var doses = DoseStore.shared
    @AppStorage("setupDone") private var setupDone = false
    @State private var welcome = false

    init() {
        // Decided once, on the first launch of this version: a phone already in use skips setup.
        // Stored right away so quitting halfway through setup brings it back next time.
        if UserDefaults.standard.object(forKey: "setupDone") == nil {
            UserDefaults.standard.set(SetupGate.alreadyInUse, forKey: "setupDone")
        }
        let appearance = UITabBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = UIColor(Theme.card)
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
    }

    var body: some View {
        TabView(selection: Binding(get: { nav.tab }, set: { nav.select($0) })) {
            TodayView(openActivity: { nav.openActivity() }, openMeals: { nav.openLog(body: false) }, openSleep: { day in nav.openSleep(day) }).id(nav.stackID(.today))
                .tabItem { Label("Today", systemImage: "sun.max") }.tag(AppTab.today)
            ActivityTab().id(nav.stackID(.activity))
                .tabItem { Label("Activity", systemImage: "figure.walk") }.tag(AppTab.activity)
            SleepView(day: $nav.day).id(nav.stackID(.sleep))
                .tabItem { Label("Sleep", systemImage: "moon") }.tag(AppTab.sleep)
            TrendsView().id(nav.stackID(.trends))
                .tabItem { Label("Trends", systemImage: "chart.bar") }.tag(AppTab.trends)
            LogTab().id(nav.stackID(.log))
                .tabItem { Label("Log", systemImage: "square.and.pencil") }.tag(AppTab.log)
        }
        .tint(Theme.orange)
        .overlay {
            if welcome {
                WelcomeBurst(name: settings.value.profileName) { welcome = false }
                    .ignoresSafeArea()
            }
        }
        .fullScreenCover(isPresented: Binding(get: { !setupDone }, set: { _ in })) {
            SetupFlow {
                welcome = true
                setupDone = true
            }
            .preferredColorScheme(.dark)
        }
    }
}

struct StepsHelp: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("Make the Shortcut") {
                    Text("1. Open the Shortcuts app, tap +, and name it Zdravlje Steps.")
                    Text("2. Add the action Find Health Samples. Set Type to Steps, and add a filter: Start Date is Today.")
                    Text("3. Add Calculate Statistics. Tap its first setting and choose Sum, and make sure it uses the Health Samples from step 2.")
                    Text("4. Add Log Steps in Zdravlje. Tap Steps, choose Select Variable, and pick Sum (the result of step 3).")
                    Text("5. Run it once. Allow Health access when asked, then check that Today shows your steps.")
                }
                Section("Run it automatically") {
                    Text("1. In Shortcuts, go to Automation and tap +.")
                    Text("2. Choose Time of Day, for example 12:00 PM, and set it to Run Immediately.")
                    Text("3. Pick Zdravlje Steps. Repeat for 6:00 PM and 11:55 PM if you want updates through the day.")
                }
                Section {
                    Text("Steps come from your iPhone, so they count when it's with you. Each run replaces today's number.")
                        .foregroundColor(Theme.dim)
                }
            }
            .navigationTitle("Steps Shortcut")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Band-counted steps for yesterday next to the phone's, while we check the
/// band's counter before it replaces the Shortcut.
private struct BandStepsRow: View {
    @State private var text = "Checking"

    var body: some View {
        HStack {
            Text("Band steps yesterday").foregroundColor(Theme.dim)
            Spacer()
            Text(text).multilineTextAlignment(.trailing)
        }
        .task { await load() }
    }

    private func load() async {
        let cal = Calendar.current
        guard let day = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: Date())) else { return }
        let band = await Task.detached { BandCapture.shared.steps(day: day) }.value
        let phone = StepsProvider()
        await phone.load(day: day, band: false)
        let p = phone.steps.map { "phone \($0.formatted())" } ?? "no phone count"
        if band.minutes == 0 {
            text = "No band data yet (\(p))"
        } else {
            let partial = band.minutes < 20 * 60 ? ", \(band.minutes / 60) h of data" : ""
            text = "\(band.steps.formatted()), \(p)\(partial)"
        }
    }
}
