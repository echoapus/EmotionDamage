# Task M3 — Codex: manual cut edits, settings persistence

Read first: `ED_RFP.md` (#23, #34, #40, #41), `Sources/StabCore/Contracts/Models.swift` (read-only:
`Sidecar.cutsAdded`, `cutsRemoved`, `effectiveCuts`, `StabilizationSettings` and its ranges), and your
`Sources/StabCore/Sidecar/SidecarStore.swift`.

## Rules

- Only create or edit files under `Sources/StabCore/Sidecar/`, `Sources/StabCore/Settings/`, and
  `Tests/StabCoreTests/Codex/`. Touch nothing else. Do not run git.
- Swift 5 language mode, macOS 15, Foundation only. No CI until M3 ends: be exact about API names/types.
- Tests use swift-testing.

## 1. `Sources/StabCore/Sidecar/CutEditor.swift` (#23)

```swift
public enum CutEditor {
    /// Make `frame` a shot boundary. If it was a detected cut the user had removed, un-remove it;
    /// otherwise add it to cutsAdded. Frame 0 and out-of-range frames are ignored. No duplicates.
    public static func markCut(at frame: Int, in sidecar: inout Sidecar)
    /// Make `frame` not a boundary. If it was manually added, drop it from cutsAdded; if it is a
    /// detected cut, add it to cutsRemoved. No duplicates.
    public static func removeCut(at frame: Int, in sidecar: inout Sidecar)
    /// Frame index whose time is closest to `seconds` (frames are sorted by time). Empty → nil.
    public static func frameIndex(nearest seconds: Double, in sidecar: Sidecar) -> Int?
}
```

`cutsAdded` and `cutsRemoved` stay sorted. The caller saves with `SidecarStore.save` (reused on reload, #23).

## 2. `Sources/StabCore/Settings/SettingsStore.swift` (#34, #41)

```swift
public struct SettingsStore {
    public init(defaults: UserDefaults = .standard)
    /// Last-used settings, or `StabilizationSettings()` when none / undecodable. Values are clamped to
    /// `smoothingRange` and `cropRange` on load.
    public func load() -> StabilizationSettings
    public func save(_ settings: StabilizationSettings)
    /// Last-used export codec (default .h264) — remembered separately.
    public func loadCodec() -> ExportCodec
    public func saveCodec(_ codec: ExportCodec)
}
```

Store JSON (`JSONEncoder`) under the keys `"stabilizationSettings"` and `"exportCodec"`.

## 3. Tests (`Tests/StabCoreTests/Codex/`)

- Mark/remove combinations: detected cut removed then re-marked → back to original; added cut removed →
  gone from both lists; marking frame 0 or out of range → unchanged; no duplicates; lists stay sorted;
  `effectiveCuts` matches expectations.
- Edits survive `SidecarStore.save` + `load` (temp dir).
- `frameIndex(nearest:)` for times before, between, after the frames; empty sidecar.
- Settings round trip through a `UserDefaults(suiteName: UUID().uuidString)!` (remove the suite at the end);
  out-of-range stored values are clamped; garbage data → defaults; codec round trip.

End with: files changed, anything unsure.
