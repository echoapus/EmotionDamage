import Foundation
import Darwin

public enum SidecarStore {
    public static func sidecarURL(for video: URL) -> URL {
        video.deletingLastPathComponent()
            .appendingPathComponent(video.lastPathComponent + ".stabilize.json")
    }

    public static func fallbackURL(for fingerprint: Fingerprint) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stabilize", isDirectory: true)
            .appendingPathComponent(fingerprint.headHash + ".json")
    }

    public static func load(for video: URL, expecting expected: Fingerprint) -> Sidecar? {
        newest(for: video, expecting: expected, anyVersion: false)
    }

    /// Manual cut edits from a sidecar of any format version, so the re-analysis a format change forces keeps them.
    public static func manualCuts(for video: URL, expecting expected: Fingerprint) -> (added: [Int], removed: [Int]) {
        guard let old = newest(for: video, expecting: expected, anyVersion: true) else { return ([], []) }
        return (old.cutsAdded, old.cutsRemoved)
    }

    private static func newest(for video: URL, expecting expected: Fingerprint, anyVersion: Bool) -> Sidecar? {
        let candidates = [sidecarURL(for: video), fallbackURL(for: expected)].compactMap { url -> (Sidecar, Date?)? in
            guard let data = try? Data(contentsOf: url),
                  let sidecar = try? JSONDecoder().decode(Sidecar.self, from: data),
                  anyVersion || sidecar.formatVersion == Sidecar.currentFormatVersion,
                  sidecar.fingerprint == expected else {
                return nil
            }
            return (sidecar, (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date)
        }
        guard let first = candidates.first else { return nil }
        guard candidates.count > 1, let firstDate = first.1, let secondDate = candidates[1].1 else {
            return first.0
        }
        return firstDate >= secondDate ? first.0 : candidates[1].0
    }

    @discardableResult
    public static func save(_ sidecar: Sidecar, for video: URL) throws -> URL {
        let data = try encoder.encode(sidecar)
        let adjacent = sidecarURL(for: video)
        do {
            try data.write(to: adjacent, options: .atomic)
            try? FileManager.default.removeItem(at: fallbackURL(for: sidecar.fingerprint))
            return adjacent
        } catch {
            guard isLocationNotWritable(error) else { throw error }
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

    private static func isLocationNotWritable(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain {
            if error.code == CocoaError.Code.fileWriteNoPermission.rawValue ||
                error.code == CocoaError.Code.fileWriteVolumeReadOnly.rawValue {
                return true
            }
        }
        if error.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM), Int(EROFS)].contains(error.code) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isLocationNotWritable(underlying)
        }
        return false
    }
}
