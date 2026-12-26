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
    view.usesGPUForASR = true
    view.automaticMicInputVolume = false
    view.isAutoExportEnabled = false

    #expect(try ASRComputePreference.read(from: defaults) == .gpu)
    #expect(try MicInputVolumePreference.read(from: defaults) == false)
    #expect(try ExportDestinationStore(defaults: defaults).isAutoExportEnabled() == false)
}

@Test
func speechRecognitionUsesTheCPUUntilTheUserChoosesTheGPU() throws {
    let suiteName = "SettingsViewDefaultsTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    ASRComputePreference.register(in: defaults)
    #expect(try ASRComputePreference.read(from: defaults) == .cpu)
    defaults.set("yes", forKey: ASRComputePreference.key)
    #expect(throws: ASRComputePreferenceError.unreadable) { try ASRComputePreference.read(from: defaults) }
}
