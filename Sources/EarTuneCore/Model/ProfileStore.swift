import Foundation

/// JSON files in ~/Library/Application Support/local.eartune.desktop.
public enum ProfileStore {
    public static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("local.eartune.desktop", isDirectory: true)
    }

    private static var profileURL: URL { directory.appendingPathComponent("profile.json") }
    private static var settingsURL: URL { directory.appendingPathComponent("settings.json") }

    public static func loadProfile() -> HearingProfile? { load(profileURL) }
    public static func loadSettings() -> AppSettings? { load(settingsURL) }
    public static func save(_ profile: HearingProfile) { write(profile, to: profileURL) }
    public static func save(_ settings: AppSettings) { write(settings, to: settingsURL) }

    private static func load<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(T.self, from: data)
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            NSLog("EarTune: couldn't save \(url.lastPathComponent): \(error)")
        }
    }
}
