import Foundation

/// Where preferences live: UserDefaults in normal use, memory in the self-test and the simulation
/// (so they never create a preferences file).
protocol SettingsStore: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: SettingsStore {}

final class MemoryStore: SettingsStore {
    private var values: [String: Any]
    init(_ values: [String: Any] = [:]) { self.values = values }
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

/// Halo's preferences.
final class Settings {
    let store: SettingsStore

    init(store: SettingsStore = UserDefaults.standard) { self.store = store }

    private func bool(_ key: String, _ fallback: Bool) -> Bool { store.object(forKey: key) as? Bool ?? fallback }
    private func int(_ key: String, _ fallback: Int) -> Int { store.object(forKey: key) as? Int ?? fallback }

    /// Halo was on when it last ran: turn it back on at launch.
    var haloOn: Bool { get { bool("haloOn", false) } set { store.set(newValue, forKey: "haloOn") } }
    var logoEnabled: Bool { get { bool("logoEnabled", true) } set { store.set(newValue, forKey: "logoEnabled") } }
    /// Also show the status while the lid is open (macOS's own glow comes back when this is off).
    var logoLidOpen: Bool { get { bool("logoLidOpen", false) } set { store.set(newValue, forKey: "logoLidOpen") } }
    /// Show heavy jobs (CI runners, builds, test runs) in the menu and on the logo.
    var showJobs: Bool { get { bool("showJobs", true) } set { store.set(newValue, forKey: "showJobs") } }
    /// Logo brightness cap: 1, 0.6 or 0.3.
    var brightness: Double {
        get { min(1, max(0.3, store.object(forKey: "brightness") as? Double ?? 1)) }
        set { store.set(min(1, max(0.3, newValue)), forKey: "brightness") }
    }
    var quietHours: Bool { get { bool("quietHours", true) } set { store.set(newValue, forKey: "quietHours") } }
    /// Minutes since midnight.
    var quietStart: Int { get { int("quietStart", 23 * 60) } set { store.set(newValue, forKey: "quietStart") } }
    var quietEnd: Int { get { int("quietEnd", 7 * 60) } set { store.set(newValue, forKey: "quietEnd") } }
    static let quietCap = 0.3
    var escalation: Bool { get { bool("escalation", true) } set { store.set(newValue, forKey: "escalation") } }
    /// Turn Halo off on battery below this percentage (0 = never).
    var batteryAutoOff: Int { get { int("batteryAutoOff", 15) } set { store.set(newValue, forKey: "batteryAutoOff") } }
    /// The first-launch question about Claude Code hooks was asked.
    var hooksAsked: Bool { get { bool("hooksAsked", false) } set { store.set(newValue, forKey: "hooksAsked") } }

    /// Quiet hours may wrap midnight (23:00–07:00).
    static func inQuietHours(minute: Int, start: Int, end: Int) -> Bool {
        if start == end { return false }
        return start < end ? (minute >= start && minute < end) : (minute >= start || minute < end)
    }

    func quietActive(at date: Date, calendar: Calendar = .current) -> Bool {
        guard quietHours else { return false }
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return Self.inQuietHours(minute: (c.hour ?? 0) * 60 + (c.minute ?? 0), start: quietStart, end: quietEnd)
    }

    /// Brightness cap for the logo right now.
    func cap(at date: Date) -> Double {
        quietActive(at: date) ? min(brightness, Self.quietCap) : brightness
    }

    static func clock(_ minute: Int) -> String { String(format: "%02d:%02d", minute / 60, minute % 60) }

}
