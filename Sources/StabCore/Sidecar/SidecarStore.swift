import Foundation

public enum SidecarStore {
    public static func sidecarURL(for video: URL) -> URL {
        video.deletingLastPathComponent()
            .appendingPathComponent(video.deletingPathExtension().lastPathComponent + ".stabilize.json")
    }

    public static func fallbackURL(for fingerprint: Fingerprint) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stabilize", isDirectory: true)
            .appendingPathComponent(fingerprint.headHash + ".json")
    }

    public static func load(for video: URL, expecting expected: Fingerprint) -> Sidecar? {
        for url in [sidecarURL(for: video), fallbackURL(for: expected)] {
            guard let data = try? Data(contentsOf: url),
                  let sidecar = try? JSONDecoder().decode(Sidecar.self, from: data),
                  sidecar.formatVersion == Sidecar.currentFormatVersion,
                  sidecar.fingerprint == expected else { continue }
            return sidecar
        }
        return nil
    }

    @discardableResult
    public static func save(_ sidecar: Sidecar, for video: URL) throws -> URL {
        let data = try encoder.encode(sidecar)
        let adjacent = sidecarURL(for: video)
        do {
            try data.write(to: adjacent, options: .atomic)
            return adjacent
        } catch {
            let fallback = fallbackURL(for: sidecar.fingerprint)
            try FileManager.default.createDirectory(at: fallback.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try data.write(to: fallback, options: .atomic)
            return fallback
        }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
