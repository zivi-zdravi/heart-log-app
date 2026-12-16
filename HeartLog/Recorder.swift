import UserNotifications
import CoreBluetooth
import Foundation
import UIKit

struct FoundBand: Identifiable {
    let id: UUID
    let name: String
    var rssi: Int
    let peripheral: CBPeripheral
}

/// Client for the standard Bluetooth Heart Rate and Battery services, plus the
/// band's private channel through BandLink on the same connection.
final class Recorder: NSObject, ObservableObject {
    static let shared = Recorder()

    private let hrService = CBUUID(string: "180D")
    private let hrChar = CBUUID(string: "2A37")
    private let batService = CBUUID(string: "180F")
    private let batChar = CBUUID(string: "2A19")
    private let infoService = CBUUID(string: "180A")
    private let firmwareChar = CBUUID(string: "2A26")
    private let hardwareChar = CBUUID(string: "2A27")

    @Published var bpm = 0
    @Published var status = "Not connected"
    @Published var battery: Int?
    /// From the band's charger events (nil until one arrives, or after a disconnect).
    @Published var charging: Bool?
    /// The battery pack's own charge, when the band has reported it.
    @Published var packLevel: Int?
    @Published var packAttached: Bool?
    var packRemovedAt: Date?
    @Published var bands: [FoundBand] = []
    @Published var scanning = false
    @Published var recording = false
    @Published var readings = 0
    @Published var withBeatTiming = 0
    @Published var startedAt: Date?
    /// What the band reports in the standard Device Information service. Nil until read.
    @Published var firmware: String? = UserDefaults.standard.string(forKey: "band.firmware")
    @Published var hardware: String? = UserDefaults.standard.string(forKey: "band.hardware")
    @Published var infoMissing = false
    /// When the last real heart rate reading arrived (0 bpm readings don't count).
    @Published private(set) var lastBeatAt: Date?
    /// True while the watchdog is trying to bring the stream back.
    @Published private(set) var reconnecting = false

    private var central: CBCentralManager!
    private var band: CBPeripheral?
    private var batteryCharacteristic: CBCharacteristic?
    private var hrCharacteristic: CBCharacteristic?
    private var watchdog: Timer?
    private var resubscribedAt: Date?
    private var lastKick: Date?
    /// Launch or the latest connection; a stall is counted from here at the earliest.
    private var watchFrom = Date()
    private let defaults = UserDefaults.standard
    private var session: String? {
        get { defaults.string(forKey: "session") }
        set { defaults.set(newValue, forKey: "session") }
    }
    private var savedBand: UUID? {
        get { defaults.string(forKey: "band").flatMap { UUID(uuidString: $0) } }
        set { defaults.set(newValue?.uuidString, forKey: "band") }
    }
    var activeSession: String? { session }
    func flushActive() { if let s = session { Store.shared.flush(s) } }
    var profileName: String {
        get { SettingsStore.shared.value.profileName }
        set { SettingsStore.shared.value.profileName = newValue }
    }

    /// The last few hours of readings, kept in memory for live screens. Main thread only.
    private(set) var recent: [Sample] = []

    func didLaunch(background: Bool) {
        PhoneUse.appOnScreen = !background
        ClosedReminder.cancel()
        BandCapture.shared.restageIfRulesChanged()
        StageCalibration.runInBackground()
        // Past days keep the goals they had, whatever changes later.
        Task { await GoalHistory.freezePast() }
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "heartlog.central"])
        if let s = session {
            recording = true
            startedAt = Double(s.dropFirst()).map { Date(timeIntervalSince1970: $0 / 1000) }
            log("launch", background ? "background" : "foreground")
        }
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in PhoneUse.appOnScreen = false; self?.log("background") }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in PhoneUse.appOnScreen = true }
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in PhoneUse.appOnScreen = false }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in self?.log("foreground") }
        nc.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in self?.log("locked") }
        nc.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in self?.log("unlocked") }
        nc.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.log("terminating")
            if self?.recording == true { ClosedReminder.schedule() }
        }
        BandLink.shared.log = { [weak self] type, detail in self?.log(type, detail) }
        watchdog = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.checkStream()
            BandLink.shared.housekeeping()
        }
    }

    // MARK: Watchdog

    /// Seconds without a reading before the stream counts as stalled.
    static let stallAfter: TimeInterval = 90

    /// The live stream can go quiet while the band stays connected (the
    /// private channel keeps syncing, so nothing looks wrong). First ask the
    /// band to start sending again; if that doesn't help within two minutes,
    /// drop the connection so iOS reconnects from scratch. At most one full
    /// reconnect every 15 minutes, and none while the band is charging.
    /// Runs on a timer and on any band message, so it also works in the background.
    func checkStream(now: Date = Date()) {
        guard recording, let b = band, b.state == .connected, charging != true else {
            reconnecting = false
            return
        }
        let quietSince = max(lastBeatAt ?? .distantPast, watchFrom)
        guard now.timeIntervalSince(quietSince) >= Self.stallAfter else {
            reconnecting = false
            resubscribedAt = nil
            return
        }
        reconnecting = true
        if resubscribedAt == nil, let c = hrCharacteristic {
            resubscribedAt = now
            log("hr_stalled", "resubscribe after \(Int(now.timeIntervalSince(quietSince))) s")
            b.setNotifyValue(false, for: c)
            b.setNotifyValue(true, for: c)
            return
        }
        if resubscribedAt == nil {
            resubscribedAt = now
            log("hr_stalled", "rediscover")
            b.discoverServices(servicesToDiscover)
            return
        }
        guard let r = resubscribedAt, now.timeIntervalSince(r) >= 120 else { return }
        if let k = lastKick, now.timeIntervalSince(k) < 15 * 60 { return }
        // Don't cut a history download short.
        switch BandLink.shared.syncStatus {
        case .asking, .receiving: return
        default: break
        }
        lastKick = now
        resubscribedAt = nil
        log("hr_stalled", "reconnect")
        central.cancelPeripheralConnection(b)  // didDisconnect connects again
    }

    private var servicesToDiscover: [CBUUID] { [hrService, batService, infoService] + BandLink.shared.serviceUUIDs }

    private func log(_ type: String, _ detail: String = "") {
        if let s = session { Store.shared.addEvent(s, type, detail) }
    }

    func startScan() {
        guard central.state == .poweredOn else { status = "Turn on Bluetooth"; return }
        bands = central.retrieveConnectedPeripherals(withServices: [hrService]).map {
            FoundBand(id: $0.identifier, name: $0.name ?? "Unnamed device", rssi: 0, peripheral: $0)
        }
        scanning = true
        central.scanForPeripherals(withServices: [hrService],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func stopScan() {
        scanning = false
        if central.state == .poweredOn { central.stopScan() }
    }

    func start(_ chosen: FoundBand) {
        stopScan()
        let id = "s\(Store.nowMs())"
        session = id
        startedAt = Date()
        readings = 0
        withBeatTiming = 0
        recording = true
        savedBand = chosen.id
        log("start", "\(profileName)|\(chosen.name)")
        band = chosen.peripheral
        chosen.peripheral.delegate = self
        status = "Connecting"
        central.connect(chosen.peripheral, options: nil)
    }

    func stop() {
        log("stop")
        if let s = session { Store.shared.flush(s) }
        recording = false
        session = nil
        startedAt = nil
        if let b = band { central.cancelPeripheralConnection(b) }
        band = nil
        batteryCharacteristic = nil
        hrCharacteristic = nil
        reconnecting = false
        charging = nil
        BandLink.shared.reset()
        NotifyEngine.shared.recordingStopped()
        bpm = 0
        status = "Not connected"
    }

    private func resume() {
        guard recording else { return }
        if band == nil, let id = savedBand {
            band = central.retrievePeripherals(withIdentifiers: [id]).first
        }
        guard let b = band else { status = "Band not found"; log("resume_failed"); return }
        b.delegate = self
        if b.state == .connected {
            b.discoverServices(servicesToDiscover)
        } else {
            status = "Waiting for band"
            central.connect(b, options: nil)  // Never times out; iOS completes it when the band is in range.
        }
    }

    private func handleHR(_ data: Data) {
        guard data.count >= 2, let s = session else { return }
        let bytes = [UInt8](data)
        let flags = bytes[0]
        var i = 1
        var hr = 0
        if flags & 0x01 != 0 {
            guard bytes.count >= 3 else { return }
            hr = Int(bytes[1]) | Int(bytes[2]) << 8
            i = 3
        } else {
            hr = Int(bytes[1])
            i = 2
        }
        if flags & 0x08 != 0 { i += 2 }
        var rr: [Int] = []
        if flags & 0x10 != 0 {
            while i + 1 < bytes.count {
                let raw = Int(bytes[i]) | Int(bytes[i + 1]) << 8
                rr.append(raw * 1000 / 1024)
                i += 2
            }
        }
        if hr > 0 {
            lastBeatAt = Date()
            if reconnecting { reconnecting = false; log("hr_back") }
            resubscribedAt = nil
        }
        let now = Store.nowMs()
        Store.shared.addSample(s, ms: now, hr: hr, flags: flags, len: bytes.count, rr: rr)
        recent.append(Sample(t: now, hr: hr, rr: rr))
        if recent.count > 16_000 { recent.removeFirst(2_000) }
        bpm = hr
        readings += 1
        if !rr.isEmpty { withBeatTiming += 1 }
        // Every minute while charging, so the percentage climbs on screen; every 5 otherwise.
        if readings % (charging == true ? 60 : 300) == 0 { refreshBattery() }
    }

    func refreshBattery() {
        if let c = batteryCharacteristic, let b = band { b.readValue(for: c) }
    }

    func setCharging(_ on: Bool) {
        charging = on
        refreshBattery()
    }
}

extension Recorder: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        log("restored")
        if let p = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            band = p
            p.delegate = self
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("bluetooth_state", String(central.state.rawValue))
        if central.state == .poweredOn {
            NotifyEngine.shared.bluetoothBackOn()
            resume()
        } else if recording {
            status = "Bluetooth is off"
            if central.state == .poweredOff { NotifyEngine.shared.bluetoothWentOff() }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let name = p.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "Unnamed device"
        if let i = bands.firstIndex(where: { $0.id == p.identifier }) {
            bands[i].rssi = rssi.intValue
        } else {
            bands.append(FoundBand(id: p.identifier, name: name, rssi: rssi.intValue, peripheral: p))
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        watchFrom = Date()
        resubscribedAt = nil
        log("connected", p.name ?? "")
        status = p.name ?? "Connected"
        p.delegate = self
        p.discoverServices(servicesToDiscover)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("connect_failed", error?.localizedDescription ?? "")
        BandLink.shared.markPairingLost(error)
        if recording { status = "Retrying"; central.connect(p, options: nil) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard recording else { return }
        log("disconnected", error?.localizedDescription ?? "")
        BandLink.shared.reset()
        BandLink.shared.markPairingLost(error)
        status = "Waiting for band"
        central.connect(p, options: nil)
    }
}

extension Recorder: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let services = p.services ?? []
        for s in services {
            if s.uuid == hrService {
                p.discoverCharacteristics([hrChar], for: s)
            } else if s.uuid == batService {
                p.discoverCharacteristics([batChar], for: s)
            } else if s.uuid == infoService {
                p.discoverCharacteristics([firmwareChar, hardwareChar], for: s)
            } else {
                BandLink.shared.didDiscover(service: s, on: p)
            }
        }
        if !services.contains(where: { BandGeneration.fromServiceUUID($0.uuid.uuidString) != nil }) {
            BandLink.shared.markNotFound()
        }
        infoMissing = !services.contains { $0.uuid == infoService }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        if BandLink.shared.didDiscoverCharacteristics(for: s, on: p) { return }
        for c in s.characteristics ?? [] {
            if c.uuid == hrChar {
                hrCharacteristic = c
                p.setNotifyValue(true, for: c)
            } else if c.uuid == batChar {
                batteryCharacteristic = c
                p.readValue(for: c)
                if c.properties.contains(.notify) { p.setNotifyValue(true, for: c) }
            } else if c.uuid == firmwareChar || c.uuid == hardwareChar {
                p.readValue(for: c)
            }
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard let data = c.value else { return }
        if BandLink.shared.handles(c) {
            BandLink.shared.didReceive(data, from: c)
            checkStream()
        } else if c.uuid == hrChar {
            handleHR(data)
            BandLink.shared.tick()
        } else if c.uuid == batChar, let v = data.first {
            // Falling means it's off the charger even if that event was missed.
            if let old = battery, Int(v) < old, charging == true { charging = false }
            battery = Int(v)
            log("battery", String(v))
        } else if c.uuid == firmwareChar || c.uuid == hardwareChar {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            guard !text.isEmpty else { return }
            let key = c.uuid == firmwareChar ? "band.firmware" : "band.hardware"
            let old = defaults.string(forKey: key)
            if old != text {
                defaults.set(text, forKey: key)
                log(c.uuid == firmwareChar ? "firmware" : "hardware", old.map { "\($0) to \(text)" } ?? text)
            }
            if c.uuid == firmwareChar { firmware = text } else { hardware = text }
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        BandLink.shared.didUpdateNotificationState(for: c, error: error)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if let error { log("band_write_failed", error.localizedDescription) }
    }
}


/// When Zdravlje is swiped away mid-recording it can't send anything later,
/// so it schedules its reminders on the way out and clears them on launch.
enum ClosedReminder {
    static let ids = ["closed-now", "closed-later"]

    static func schedule() {
        guard NotifyStore.shared.settings.appClosed != .off else { return }
        let center = UNUserNotificationCenter.current()
        for (id, delay) in [(ids[0], 2.0), (ids[1], 3600.0)] {
            let c = UNMutableNotificationContent()
            c.title = "Zdravlje was closed"
            c.body = "Open Zdravlje to keep recording and downloading from your band. The band keeps everything until then."
            c.sound = .default
            center.add(UNNotificationRequest(identifier: id, content: c,
                                             trigger: UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)))
        }
    }

    static func cancel() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }
}
