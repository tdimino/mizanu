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
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(MizanuSettings.self, from: data) else {
            return MizanuSettings()
        }
        return decoded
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
