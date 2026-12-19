import Foundation

/// Carbon-compatible modifier bits (cmdKey/shiftKey/optionKey/controlKey) kept as raw values so Ports stays Foundation-only.
struct HotKey: Codable, Equatable, Sendable {
    static let allowedModifierMask: UInt32 = 0x0100 | 0x0200 | 0x0800 | 0x1000
    var keyCode: UInt32
    var carbonModifiers: UInt32

    var isValid: Bool {
        keyCode <= 0x7F && carbonModifiers & ~Self.allowedModifierMask == 0 &&
            carbonModifiers & (0x0100 | 0x0800 | 0x1000) != 0 // shift alone would capture typing system-wide
    }
}

extension HotKey {
    private static let keyNames: [UInt32: String] = [
        49: "Space",
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L", 46: "M",
        45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
    ]

    /// Modifier order: ⌃⌥⇧⌘.
    var displayString: String {
        let m = carbonModifiers
        return (m & 0x1000 != 0 ? "⌃" : "") + (m & 0x0800 != 0 ? "⌥" : "") + (m & 0x0200 != 0 ? "⇧" : "") +
            (m & 0x0100 != 0 ? "⌘" : "") + (Self.keyNames[keyCode] ?? "Key \(keyCode)")
    }
}

struct ShelfSettings: Codable, Equatable, Sendable {
    enum FallbackMode: String, Codable, Sendable { case ownPanel }
    enum DisplayMode: String, Codable, Sendable { case automatic, floating, notch, minimal }

    var hiddenBundleIDs: [String] = []
    var menuBarSectionEnabled = false
    var menuBarSectionBundleIDs: [String] = []
    var perDisplayModes: [String: DisplayMode] = [:]
    var menuSearchEnabled = true
    // ⌃⌥⌘Space: keyCode 49 = kVK_Space; 0x1000 | 0x0800 | 0x0100 = controlKey | optionKey | cmdKey.
    // ⌃⌥Space is taken by macOS ("Select next source in Input menu").
    var menuSearchHotKey = HotKey(keyCode: 49, carbonModifiers: 0x1000 | 0x0800 | 0x0100)
    var menuIndexPersistenceEnabled = true
    var menuIndexExcludedBundleIDs: [String] = []
    /// How much of the bubble's glass lets the background through: 0 = the system glass, at most 80.
    var bubbleTransparencyPercent = 0
    let schemaVersion: Int
    var launchAtLogin: Bool
    var animationsEnabled: Bool
    var animationDurationMs: Int
    var dismissDelayMs: Int
    var fallbackMode: FallbackMode
    var defaultDisplayMode: DisplayMode

    static let defaults = ShelfSettings(schemaVersion: 1, launchAtLogin: false,
        animationsEnabled: true, animationDurationMs: 160, dismissDelayMs: 700,
        fallbackMode: .ownPanel, defaultDisplayMode: .automatic)

    var isValid: Bool {
        [hiddenBundleIDs, menuBarSectionBundleIDs, menuIndexExcludedBundleIDs].allSatisfy { ids in
            ids.count <= 128 && Set(ids).count == ids.count &&
            ids.allSatisfy { !$0.isEmpty && $0.utf8.count <= 255 && $0.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_").contains($0) } }
        } &&
        menuSearchHotKey.isValid &&
        perDisplayModes.count <= 64 && perDisplayModes.keys.allSatisfy { !$0.isEmpty && $0.utf8.count <= 128 } &&
        schemaVersion == 1 && (1...1000).contains(animationDurationMs) && (1...5000).contains(dismissDelayMs) &&
        (0...80).contains(bubbleTransparencyPercent)
    }
}

@MainActor
protocol SettingsStore {
    func load() -> ShelfSettings
    func save(_ settings: ShelfSettings) throws
}

enum SettingsStoreError: Error {
    case unsupportedVersion
    case invalidSettings
}

extension ShelfSettings {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, launchAtLogin, animationsEnabled, animationDurationMs, dismissDelayMs, menuBarSectionEnabled
        case fallbackMode, defaultDisplayMode, perDisplayModes, hiddenBundleIDs, menuBarSectionBundleIDs
        case menuSearchEnabled, menuSearchHotKey, menuIndexPersistenceEnabled, menuIndexExcludedBundleIDs
        case bubbleTransparencyPercent
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        launchAtLogin = try values.decode(Bool.self, forKey: .launchAtLogin)
        animationsEnabled = try values.decode(Bool.self, forKey: .animationsEnabled)
        animationDurationMs = try values.decode(Int.self, forKey: .animationDurationMs)
        dismissDelayMs = try values.decode(Int.self, forKey: .dismissDelayMs)
        fallbackMode = try values.decode(FallbackMode.self, forKey: .fallbackMode)
        defaultDisplayMode = try values.decode(DisplayMode.self, forKey: .defaultDisplayMode)
        hiddenBundleIDs = try values.decodeIfPresent([String].self, forKey: .hiddenBundleIDs) ?? []
        menuBarSectionEnabled = try values.decodeIfPresent(Bool.self, forKey: .menuBarSectionEnabled) ?? false
        menuBarSectionBundleIDs = try values.decodeIfPresent([String].self, forKey: .menuBarSectionBundleIDs) ?? []
        perDisplayModes = try values.decodeIfPresent([String: DisplayMode].self, forKey: .perDisplayModes) ?? [:]
        let searchDefaults = ShelfSettings.defaults
        menuSearchEnabled = try values.decodeIfPresent(Bool.self, forKey: .menuSearchEnabled) ?? searchDefaults.menuSearchEnabled
        menuSearchHotKey = try values.decodeIfPresent(HotKey.self, forKey: .menuSearchHotKey) ?? searchDefaults.menuSearchHotKey
        menuIndexPersistenceEnabled = try values.decodeIfPresent(Bool.self, forKey: .menuIndexPersistenceEnabled) ?? searchDefaults.menuIndexPersistenceEnabled
        menuIndexExcludedBundleIDs = try values.decodeIfPresent([String].self, forKey: .menuIndexExcludedBundleIDs) ?? []
        bubbleTransparencyPercent = try values.decodeIfPresent(Int.self, forKey: .bubbleTransparencyPercent) ?? 0
    }
}

// Registration is changed only by an explicit user action.
enum LoginItemStatus: Equatable {
    case notRegistered, enabled, requiresApproval, notFound
    var isRegistered: Bool { self == .enabled || self == .requiresApproval }
}

@MainActor
protocol LoginItemService {
    var status: LoginItemStatus { get }
    func setEnabled(_ enabled: Bool) throws
    func openSettings()
}

@MainActor
protocol VisibilityRecoveryStore {
    var requiresRecovery: Bool { get }
    func markActive()
    func clear()
}

@MainActor
protocol NativeVisibilityService {
    func hide(withAllowedBundleIDs bundleIDs: [String], completion: @escaping @Sendable (String?) -> Void)
    func restore()
}
