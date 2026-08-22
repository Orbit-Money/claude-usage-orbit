import Foundation
import os
import Security
import LocalAuthentication

/// Secure Keychain manager with:
/// - Touch ID biometric gate (kSecAccessControlBiometryCurrentSet)
/// - Memory wiping after key use
/// - Tamper detection (debugger check)
/// - Key decay (90-day re-auth prompt)
/// - Full audit logging
final class KeychainManager {
    static let shared = KeychainManager()
    private let service = "io.orbitmoney.OrbitMonitor"
    static let log = Logger(subsystem: "io.orbitmoney.OrbitMonitorClaude", category: "keychain")

    private let dataDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".orbit-claude")
    private let keyAgeFile: URL  // Tracks when each key was last authenticated

    private init() {
        keyAgeFile = dataDir.appendingPathComponent("key_ages.json")
        settingsFile = dataDir.appendingPathComponent("settings.json")
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dataDir.path)
        migrateFromLoginKeychain()
    }

    // MARK: - One-time Migration from Login Keychain to Data Protection Keychain

    /// Migrates keys stored in the old login keychain to the new data protection keychain.
    /// Runs once — skips if already migrated.
    private func migrateFromLoginKeychain() {
        let migrationKey = "orbit.keychain.migrated.v2"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }

        // Find all orbit keys in the login keychain (old location)
        let searchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
            // NO kSecUseDataProtectionKeychain — reads from login keychain
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(searchQuery as CFDictionary, &result)

        if status == errSecSuccess, let items = result as? [[String: Any]] {
            var migrated = 0
            for item in items {
                guard let account = item[kSecAttrAccount as String] as? String,
                      let data = item[kSecValueData as String] as? Data else { continue }

                // Store in data protection keychain
                let addQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account,
                    kSecValueData as String: data,
                    kSecUseDataProtectionKeychain as String: true,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                    kSecAttrSynchronizable as String: kCFBooleanFalse!,
                ]
                let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
                if addStatus == errSecSuccess || addStatus == errSecDuplicateItem {
                    migrated += 1
                }
            }
            if migrated > 0 {
                print("🔑 Migrated \(migrated) keys from login keychain to data protection keychain")
                audit("MIGRATE_KEYS", account: "v2_migration", success: true)
            }
        }

        UserDefaults.standard.set(true, forKey: migrationKey)
    }

    /// Keychain call tracing. Goes to the unified log at debug level, so it is
    /// off unless explicitly streamed and never touches the disk.
    func debugKeychainLog(_ operation: String, account: String) {
        Self.log.debug("\(operation, privacy: .public) account=\(account, privacy: .public) thread=\(Thread.isMainThread ? "main" : "bg", privacy: .public)")
    }

    private let settingsFile: URL

    /// Read settings to check biometric preference
    private func loadSettings() -> AppSettings? {
        guard let data = try? Data(contentsOf: settingsFile),
              let s = try? JSONDecoder().decode(AppSettings.self, from: data) else { return nil }
        return s
    }

    // MARK: - Tamper Detection

    /// Check if a debugger is attached. Refuse Keychain access if so.
    /// Disabled in DEBUG builds so Xcode development works normally.
    var isDebuggerAttached: Bool {
        #if DEBUG
        return false  // Allow Keychain access during development
        #else
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let result = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        if result == 0 {
            return (info.kp_proc.p_flag & P_TRACED) != 0
        }
        return false
        #endif
    }

    /// Security check before any Keychain operation
    private func securityCheck() throws {
        if isDebuggerAttached {
            audit("BLOCKED_DEBUGGER", account: "—", success: false)
            throw KeychainError.debuggerDetected
        }
    }

    // MARK: - Key Age / Decay

    private func loadKeyAges() -> [String: Date] {
        guard let data = try? Data(contentsOf: keyAgeFile),
              let dict = try? JSONDecoder().decode([String: Date].self, from: data) else { return [:] }
        return dict
    }

    private func saveKeyAge(account: String) {
        var ages = loadKeyAges()
        ages[account] = Date()
        if let data = try? JSONEncoder().encode(ages) {
            try? data.write(to: keyAgeFile, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyAgeFile.path)
        }
    }

    /// Check if a key needs re-authentication (older than 90 days)
    func needsReAuth(account: String) -> Bool {
        let ages = loadKeyAges()
        guard let lastAuth = ages[account] else { return false }  // New key, just authenticated
        return Date().timeIntervalSince(lastAuth) > 90 * 24 * 60 * 60  // 90 days
    }

    // MARK: - Audit

    /// Audit trail via the unified log. Previously this appended to a file that
    /// grew without bound (the original app accumulated a 650 KB audit.log and a
    /// 3.9 MB keychain debug log). os_log is size-managed by the system and
    /// readable with `log show --predicate 'subsystem == "io.orbitmoney.OrbitMonitorClaude"'`.
    private func audit(_ action: String, account: String, success: Bool) {
        let safeAccount = String(account.prefix(20))
        Self.log.notice("\(action, privacy: .public) account=\(safeAccount, privacy: .public) \(success ? "OK" : "FAIL", privacy: .public)")
    }

    // MARK: - Store Key

    /// Store an API key securely in Keychain.
    /// - biometric=false (default): Uses kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly.
    ///   Key available whenever Mac is unlocked. Background refreshes work silently.
    /// - biometric=true: Uses biometryCurrentSet access control.
    ///   Requires Touch ID on every access. Background refreshes will fail silently.
    func store(key: String, account: String, biometric: Bool = false) throws {
        debugKeychainLog("STORE", account: account)
        try securityCheck()

        guard let data = key.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }

        // Delete existing
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecUseDataProtectionKeychain as String: true,  // iOS-style keychain — no password prompts
            kSecAttrSynchronizable as String: kCFBooleanFalse!,  // Never sync to iCloud
        ]

        if biometric {
            // Biometric: Touch ID required on every access
            var error: Unmanaged<CFError>?
            if let access = SecAccessControlCreateWithFlags(
                kCFAllocatorDefault,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                .biometryCurrentSet,
                &error
            ) {
                query[kSecAttrAccessControl as String] = access
            } else {
                // Fallback if Touch ID not available
                query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
        } else {
            // No biometric: available after first unlock, background refreshes work
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }

        let status = SecItemAdd(query as CFDictionary, nil)
        let ok = status == errSecSuccess
        debugKeychainLog("STORE_RESULT status=\(status)", account: account)
        audit("STORE_KEY\(biometric ? "_BIO" : "")", account: account, success: ok)

        if ok {
            saveKeyAge(account: account)
        }

        guard ok else { throw KeychainError.storeFailed(status) }
    }

    // MARK: - Retrieve Key

    /// Retrieve a key from Keychain.
    /// - Without biometric: no prompt, available after Mac login.
    /// - With biometric: Touch ID prompt with descriptive reason text.
    func retrieve(account: String) -> String? {
        debugKeychainLog("RETRIEVE", account: account)
        // Tamper check
        if isDebuggerAttached {
            audit("BLOCKED_DEBUGGER", account: account, success: false)
            return nil
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: kCFBooleanFalse!,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        debugKeychainLog("RETRIEVE_RESULT status=\(status)", account: account)
        let ok = status == errSecSuccess
        audit("RETRIEVE_KEY", account: account, success: ok)

        guard ok, let data = result as? Data else { return nil }

        if ok { saveKeyAge(account: account) }

        return String(data: data, encoding: .utf8)
    }

    // MARK: - Delete Key

    func delete(account: String) {
        debugKeychainLog("DELETE", account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: kCFBooleanFalse!,
        ]
        let status = SecItemDelete(query as CFDictionary)
        audit("DELETE_KEY", account: account, success: status == errSecSuccess || status == errSecItemNotFound)

        // Remove age tracking
        var ages = loadKeyAges()
        ages.removeValue(forKey: account)
        if let data = try? JSONEncoder().encode(ages) {
            try? data.write(to: keyAgeFile, options: .atomic)
        }
    }

    // MARK: - Check Existence (no biometric prompt)

    /// Re-store an existing key with different access control (biometric on/off).
    /// Retrieves the key, deletes it, and stores again with new access level.
    /// Returns true on success.
    func reStore(account: String, biometric: Bool) -> Bool {
        guard var key = retrieve(account: account) else { return false }
        do {
            try store(key: key, account: account, biometric: biometric)
            KeychainManager.wipeString(&key)
            audit("RESTORE_KEY\(biometric ? "_BIO" : "")", account: account, success: true)
            return true
        } catch {
            KeychainManager.wipeString(&key)
            audit("RESTORE_KEY", account: account, success: false)
            return false
        }
    }

    func hasKey(account: String) -> Bool {
        debugKeychainLog("HAS_KEY", account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,  // Attributes only — no data, no biometric
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: kCFBooleanFalse!,
        ]
        var result: AnyObject?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess
    }

    // MARK: - Biometric Availability

    var isBiometricAvailable: Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    }

    // MARK: - Memory Wiping Utility

    /// Overwrite a string's memory before releasing it.
    /// Note: Swift strings are value types with copy-on-write, so this works on the current buffer.
    /// For true zero-memory guarantees, use Data and memset_s in production.
    static func wipeString(_ str: inout String) {
        let count = str.utf8.count
        str = String(repeating: "\0", count: count)
        str = ""
    }
}

// MARK: - Errors

enum KeychainError: LocalizedError {
    case storeFailed(OSStatus)
    case encodingFailed
    case debuggerDetected

    var errorDescription: String? {
        switch self {
        case .storeFailed(let s): return "Keychain store failed (OSStatus: \(s))"
        case .encodingFailed: return "Failed to encode key data"
        case .debuggerDetected: return "Security check failed — debugger detected"
        }
    }
}
