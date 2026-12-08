import Foundation
import Testing
@testable import MacAmbientJev

@MainActor
@Test
func settingsViewWritesToTheInjectedDefaults() throws {
    let suiteName = "SettingsViewDefaultsTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let view = SettingsView(userDefaults: defaults)
    view.automaticMicInputVolume = false
    view.isAutoExportEnabled = false

    #expect(try MicInputVolumePreference.read(from: defaults) == false)
    #expect(try ExportDestinationStore(defaults: defaults).isAutoExportEnabled() == false)
}
