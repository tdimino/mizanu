import MizanuCore
import Foundation
import ServiceManagement

enum LaunchAtLoginState: Equatable {
    case enabled
    case requiresApproval
    case disabled
}

@MainActor
final class PreferencesStore {
    private let defaults: UserDefaults
    private let key = "com.mizanu.settings.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> MizanuSettings {
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(MizanuSettings.self, from: data)
        {
            return decoded
        }
        // One-time migration from legacy DiskGuard settings if present.
        if let legacyDefaults = UserDefaults(suiteName: "com.tomdimino.diskguard"),
           let legacyData = legacyDefaults.data(forKey: "com.diskguard.settings.v1"),
           let decoded = try? JSONDecoder().decode(MizanuSettings.self, from: legacyData)
        {
            save(decoded)
            return decoded
        }
        return MizanuSettings()
    }

    func save(_ settings: MizanuSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: key)
        }
    }

    var launchAtLoginState: LaunchAtLoginState {
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        default:
            return .disabled
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
