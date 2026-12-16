import Foundation

/// US customary (lb, in, oz) or metric (kg, cm, ml), chosen per person in
/// Settings, Profile and body. Everything is stored in metric (kg, cm) or, for
/// water, in ounces as before; only what's shown and typed changes.
enum Units {
    static let lbPerKg = 2.2046226218
    static let cmPerIn = 2.54
    static let mlPerOz = 29.5735

    static var metric: Bool { SettingsStore.shared.value.metric }

    // MARK: Weight

    static func weightUnit(_ metric: Bool) -> String { metric ? "kg" : "lb" }
    static func showWeight(_ kg: Double, _ metric: Bool) -> Double { metric ? kg : kg * lbPerKg }
    static func kg(_ shown: Double, _ metric: Bool) -> Double { metric ? shown : shown / lbPerKg }
    /// "176.4 lb" / "80.0 kg"
    static func weight(_ kg: Double, _ metric: Bool) -> String { one(showWeight(kg, metric)) + " " + weightUnit(metric) }

    // MARK: Length

    static func lengthUnit(_ metric: Bool) -> String { metric ? "cm" : "in" }
    static func showLength(_ cm: Double, _ metric: Bool) -> Double { metric ? cm : cm / cmPerIn }
    static func cm(_ shown: Double, _ metric: Bool) -> Double { metric ? shown : shown * cmPerIn }

    // MARK: Water (stored in ounces)

    static func waterUnit(_ metric: Bool) -> String { metric ? "ml" : "oz" }
    static func showWater(_ oz: Int, _ metric: Bool) -> Int {
        metric ? Int((Double(oz) * mlPerOz / 10).rounded()) * 10 : oz
    }
    /// "64 oz" / "1,890 ml"
    static func water(_ oz: Int, _ metric: Bool) -> String { showWater(oz, metric).formatted() + " " + waterUnit(metric) }

    // MARK: Formatting

    /// One decimal place, for weights and measurements.
    static func one(_ v: Double) -> String { String(format: "%.1f", v) }

    /// A typed number, allowing a comma as the decimal mark.
    static func parse(_ text: String) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
    }
}
