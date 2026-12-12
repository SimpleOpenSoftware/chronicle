import Foundation
import Security

enum ReconnectSetting: String, CaseIterable, Identifiable {
    case untilStopped
    case five
    case ten
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .untilStopped: return "Until stopped"
        case .five: return "5 retries"
        case .ten: return "10 retries"
        case .off: return "Off"
        }
    }

    var policy: ReconnectPolicy {
        switch self {
        case .untilStopped: return .untilStopped
        case .five: return .maxAttempts(count: 5)
        case .ten: return .maxAttempts(count: 10)
        case .off: return .off
        }
    }
}

struct SavedWearableProfile: Codable, Identifiable, Equatable {
    let id: String // iOS CBPeripheral UUID string
    var name: String
    var hardwareMac: String?
    var manufacturer: String?
    var model: String?
    var firmware: String?
    var hardwareRevision: String?
    var serialNumber: String?
    var codecLabel: String?
    var serviceCount: Int
    var characteristicCount: Int
    var capabilities: [String]
    var probedAtIso: String
}

/// Shared credentials and settings store accessible from both the main app and Share Extension.
///
/// Keychain items automatically inherit the first `keychain-access-groups` entitlement
/// (`$(AppIdentifierPrefix)com.simpleoss.chronicle`), which is identical in both targets.
final class ChronicleStore {
    static let shared = ChronicleStore()

    private static let appGroupSuite = "group.com.simpleoss.chronicle"
    private static let keychainService = "com.simpleoss.chronicle.auth"

    private enum DefaultsKey {
        static let backendUrl = "backend_url"
        static let authEmail = "auth_email"
        static let autoReconnect = "auto_reconnect_wearable"
        static let reconnectSetting = "reconnect_setting"
        static let autoStartWearableRelay = "auto_start_wearable_relay"
        static let autoSyncUnsentAudio = "auto_sync_unsent_audio"
        static let keepWearableLightOff = "keep_wearable_light_off"
        static let preferredLedBrightness = "preferred_led_brightness"
        static let notifyOnUnexpectedDrop = "notify_on_unexpected_drop"
        static let lastWearableId = "last_wearable_uuid"
        static let lastWearableName = "last_wearable_name"
        static let phoneSourceId = "phone_source_id"
        static let desiredCaptureSource = "desired_capture_source"
        static let savedWearableProfiles = "saved_wearable_profiles_json"
    }

    private enum KeychainAccount {
        static let bearerToken = "bearer_token"
        static let password = "login_password"
    }

    private let defaults: UserDefaults

    private init() {
        self.defaults = UserDefaults(suiteName: Self.appGroupSuite) ?? .standard
    }

    var backendUrl: String {
        get { defaults.string(forKey: DefaultsKey.backendUrl) ?? "" }
        set { defaults.set(newValue, forKey: DefaultsKey.backendUrl) }
    }

    var authEmail: String {
        get { defaults.string(forKey: DefaultsKey.authEmail) ?? "" }
        set { defaults.set(newValue, forKey: DefaultsKey.authEmail) }
    }

    var autoReconnectWearable: Bool {
        get {
            if defaults.object(forKey: DefaultsKey.autoReconnect) == nil {
                return true
            }
            return defaults.bool(forKey: DefaultsKey.autoReconnect)
        }
        set { defaults.set(newValue, forKey: DefaultsKey.autoReconnect) }
    }

    var reconnectSetting: String {
        get { defaults.string(forKey: DefaultsKey.reconnectSetting) ?? ReconnectSetting.untilStopped.rawValue }
        set { defaults.set(newValue, forKey: DefaultsKey.reconnectSetting) }
    }

    var autoStartWearableRelay: Bool {
        get {
            if defaults.object(forKey: DefaultsKey.autoStartWearableRelay) == nil {
                return true
            }
            return defaults.bool(forKey: DefaultsKey.autoStartWearableRelay)
        }
        set { defaults.set(newValue, forKey: DefaultsKey.autoStartWearableRelay) }
    }

    var autoSyncUnsentAudio: Bool {
        get {
            if defaults.object(forKey: DefaultsKey.autoSyncUnsentAudio) == nil {
                return true
            }
            return defaults.bool(forKey: DefaultsKey.autoSyncUnsentAudio)
        }
        set { defaults.set(newValue, forKey: DefaultsKey.autoSyncUnsentAudio) }
    }

    var keepWearableLightOff: Bool {
        get {
            if defaults.object(forKey: DefaultsKey.keepWearableLightOff) == nil {
                return false
            }
            return defaults.bool(forKey: DefaultsKey.keepWearableLightOff)
        }
        set { defaults.set(newValue, forKey: DefaultsKey.keepWearableLightOff) }
    }

    var preferredLedBrightness: Int {
        get {
            if defaults.object(forKey: DefaultsKey.preferredLedBrightness) == nil {
                return 50
            }
            return min(max(defaults.integer(forKey: DefaultsKey.preferredLedBrightness), 10), 100)
        }
        set { defaults.set(min(max(newValue, 10), 100), forKey: DefaultsKey.preferredLedBrightness) }
    }

    var spoolDirectoryUrl: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("unsent_audio", isDirectory: true)
    }

    var logDirectoryUrl: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("logs", isDirectory: true)
    }

    var notifyOnUnexpectedDrop: Bool {
        get {
            if defaults.object(forKey: DefaultsKey.notifyOnUnexpectedDrop) == nil {
                return false
            }
            return defaults.bool(forKey: DefaultsKey.notifyOnUnexpectedDrop)
        }
        set { defaults.set(newValue, forKey: DefaultsKey.notifyOnUnexpectedDrop) }
    }

    var lastWearableId: UUID? {
        get {
            guard let raw = defaults.string(forKey: DefaultsKey.lastWearableId) else { return nil }
            return UUID(uuidString: raw)
        }
        set {
            if let uuid = newValue {
                defaults.set(uuid.uuidString, forKey: DefaultsKey.lastWearableId)
            } else {
                defaults.removeObject(forKey: DefaultsKey.lastWearableId)
            }
        }
    }

    var lastWearableName: String? {
        get { defaults.string(forKey: DefaultsKey.lastWearableName) }
        set {
            if let value = newValue {
                defaults.set(value, forKey: DefaultsKey.lastWearableName)
            } else {
                defaults.removeObject(forKey: DefaultsKey.lastWearableName)
            }
        }
    }

    /// Persisted recording intent (`"wearable"` or `nil`) so CoreBluetooth background restoration
    /// can resume capturing seamlessly if iOS relaunches the app after suspension/termination.
    var desiredCaptureSource: String? {
        get { defaults.string(forKey: DefaultsKey.desiredCaptureSource) }
        set {
            if let value = newValue {
                defaults.set(value, forKey: DefaultsKey.desiredCaptureSource)
            } else {
                defaults.removeObject(forKey: DefaultsKey.desiredCaptureSource)
            }
        }
    }

    var phoneSourceId: String {
        if let existing = defaults.string(forKey: DefaultsKey.phoneSourceId), !existing.isEmpty {
            return existing
        }
        let created = "ios-\(UUID().uuidString.lowercased().prefix(8))"
        defaults.set(created, forKey: DefaultsKey.phoneSourceId)
        return created
    }

    var savedWearableProfiles: [SavedWearableProfile] {
        get {
            guard let data = defaults.data(forKey: DefaultsKey.savedWearableProfiles),
                  let decoded = try? JSONDecoder().decode([SavedWearableProfile].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            if let encoded = try? JSONEncoder().encode(newValue) {
                defaults.set(encoded, forKey: DefaultsKey.savedWearableProfiles)
            }
        }
    }

    func upsertWearableProfile(_ profile: SavedWearableProfile) {
        var list = savedWearableProfiles
        if let idx = list.firstIndex(where: { $0.id == profile.id }) {
            list[idx] = profile
        } else {
            list.insert(profile, at: 0)
        }
        savedWearableProfiles = list
    }

    func removeWearableProfile(id: String) {
        savedWearableProfiles = savedWearableProfiles.filter { $0.id != id }
    }

    var bearerToken: String? {
        get { readKeychain(account: KeychainAccount.bearerToken) }
        set {
            if let token = newValue, !token.isEmpty {
                writeKeychain(value: token, account: KeychainAccount.bearerToken)
            } else {
                deleteKeychain(account: KeychainAccount.bearerToken)
            }
        }
    }

    var savedPassword: String? {
        get { readKeychain(account: KeychainAccount.password) }
        set {
            if let pw = newValue, !pw.isEmpty {
                writeKeychain(value: pw, account: KeychainAccount.password)
            } else {
                deleteKeychain(account: KeychainAccount.password)
            }
        }
    }

    func clearAuth() {
        bearerToken = nil
        savedPassword = nil
        authEmail = ""
    }

    // MARK: - Keychain helpers

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account,
        ]
    }

    private func writeKeychain(value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        deleteKeychain(account: account)
        var query = baseQuery(account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(query as CFDictionary, nil)
    }

    private func readKeychain(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func deleteKeychain(account: String) {
        let query = baseQuery(account: account)
        SecItemDelete(query as CFDictionary)
    }
}
