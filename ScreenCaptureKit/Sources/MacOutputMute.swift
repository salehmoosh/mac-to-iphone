import AppKit
import Foundation

/// Reversible local-speaker mute. We never change the user's numeric volume.
/// This is an OUTPUT mute, not a process-tap mute: it affects other Mac sounds.
/// The previous output-mute state is persisted for recovery after an app crash.
@MainActor
final class MacOutputMute {
    enum MuteError: LocalizedError {
        case script(String)
        var errorDescription: String? {
            switch self {
            case .script(let detail): return detail
            }
        }
    }

    private static let savedFlag = "macToIPhone.previousOutputMuted"
    private static let recoveryFlag = "macToIPhone.restoreOutputMute"

    private static func script(_ source: String) throws -> NSAppleEventDescriptor {
        var error: NSDictionary?
        guard let value = NSAppleScript(source: source)?.executeAndReturnError(&error) else {
            throw MuteError.script("Could not access Mac output mute control: \(error ?? [:])")
        }
        return value
    }

    static func isMuted() throws -> Bool {
        let result = try script("output muted of (get volume settings)")
        return result.booleanValue
    }

    private static func setMuted(_ muted: Bool) throws {
        _ = try script("set volume output muted \(muted ? "true" : "false")")
    }

    static func restoreAfterPreviousCrashIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: recoveryFlag) else { return }
        let previous = defaults.bool(forKey: savedFlag)
        do {
            try setMuted(previous)
            defaults.removeObject(forKey: recoveryFlag)
            defaults.removeObject(forKey: savedFlag)
        } catch {
            // Keep the recovery state; the app can retry on a later launch.
            NSLog("Mac to iPhone could not restore old output mute state: %@", String(describing: error))
        }
    }

    func silenceMac() throws {
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: Self.recoveryFlag) {
            let old = try Self.isMuted()
            defaults.set(old, forKey: Self.savedFlag)
            defaults.set(true, forKey: Self.recoveryFlag)
        }
        try Self.setMuted(true)
    }

    func restore() throws {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.recoveryFlag) else { return }
        try Self.setMuted(defaults.bool(forKey: Self.savedFlag))
        defaults.removeObject(forKey: Self.recoveryFlag)
        defaults.removeObject(forKey: Self.savedFlag)
    }
}
