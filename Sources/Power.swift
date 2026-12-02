import Foundation
import IOKit
import IOKit.ps

/// IOPMrootDomain, looked up once: lid sensor, sleep state, last sleep reason.
final class RootDomain: @unchecked Sendable {  // immutable IOKit handle
    static let shared = RootDomain()
    let service: io_service_t

    private init() {
        service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    }

    private func flag(_ key: String) -> Bool? {
        guard service != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }

    /// The physical lid sensor.
    var lidClosed: Bool { flag("AppleClamshellState") ?? false }
    /// e.g. "Clamshell Sleep", "Idle Sleep", "Low Power Sleep".
    var lastSleepReason: String? {
        guard service != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(service, "Last Sleep Reason" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }
}

enum Lid {
    /// What the app acts on: the lid sensor, or the simulation's fake lid.
    static func closed() -> Bool {
        if let file = Env.fakeLidFile {
            return (try? String(contentsOfFile: file, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) == "closed"
        }
        return RootDomain.shared.lidClosed
    }

    /// The physical lid only. The real LED never trusts a fake lid.
    static func hardwareClosed() -> Bool { RootDomain.shared.lidClosed }
}

struct Battery: Equatable {
    let percent: Int
    let onBattery: Bool

    static func read() -> Battery? {
        if let file = Env.fakeBatteryFile {
            let parts = ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "").split(separator: " ")
            guard let p = parts.first.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return nil }
            return Battery(percent: p, onBattery: parts.dropFirst().first.map { $0.hasPrefix("battery") } ?? true)
        }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = d[kIOPSCurrentCapacityKey] as? Int,
                  let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            let state = d[kIOPSPowerSourceStateKey] as? String
            return Battery(percent: current * 100 / max, onBattery: state == kIOPSBatteryPowerValue)
        }
        return nil  // desktop Mac
    }
}

/// When Halo turns itself off: a Mac kept awake under a closed lid must not drain or overheat.
enum Safety {
    static func stopReason(battery: Battery?, autoOffPercent: Int, thermal: ProcessInfo.ThermalState) -> String? {
        if thermal == .serious || thermal == .critical {
            return "the Mac is too hot (thermal pressure \(thermal == .critical ? "critical" : "serious"))"
        }
        if autoOffPercent > 0, let b = battery, b.onBattery, b.percent < autoOffPercent {
            return "battery below \(autoOffPercent)%"
        }
        return nil
    }
}
