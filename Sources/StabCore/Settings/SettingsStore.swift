import Foundation

public struct SettingsStore {
    private static let settingsKey = "stabilizationSettings"
    private static let codecKey = "exportCodec"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> StabilizationSettings {
        guard let data = defaults.data(forKey: Self.settingsKey),
              var settings = try? JSONDecoder().decode(StabilizationSettings.self, from: data) else {
            return StabilizationSettings()
        }
        settings.smoothingSeconds = min(max(settings.smoothingSeconds, StabilizationSettings.smoothingRange.lowerBound),
                                        StabilizationSettings.smoothingRange.upperBound)
        settings.cropPercent = min(max(settings.cropPercent, StabilizationSettings.cropRange.lowerBound),
                                   StabilizationSettings.cropRange.upperBound)
        return settings
    }

    public func save(_ settings: StabilizationSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Self.settingsKey)
        }
    }

    public func loadCodec() -> ExportCodec {
        guard let data = defaults.data(forKey: Self.codecKey),
              let codec = try? JSONDecoder().decode(ExportCodec.self, from: data) else {
            return .h264
        }
        return codec
    }

    public func saveCodec(_ codec: ExportCodec) {
        if let data = try? JSONEncoder().encode(codec) {
            defaults.set(data, forKey: Self.codecKey)
        }
    }
}
