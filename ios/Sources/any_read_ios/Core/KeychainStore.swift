import AnyDiagnostics
import Foundation
import Security

/// Secure Keychain wrapper for storing Any Read Access Token, Translation API Keys (DeepL, etc.)
/// and LLM Provider API Keys strictly inside iOS/iPadOS Keychain — never written to plaintext UserDefaults or logs.
public enum KeychainStore {
    private static let service: String = {
        let bid = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "\(bid.isEmpty ? "app.anyread.ios" : bid).credentials"
    }()
    private nonisolated(unsafe) static var memoryCache: [String: String?] = [:]
    private static let cacheLock = NSLock()

    private static func invalidateCache(for account: String) {
        cacheLock.lock()
        memoryCache.removeValue(forKey: account)
        cacheLock.unlock()
    }

    @discardableResult
    public static func save(_ value: String, account: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return delete(account: account)
        }
        let targetKind = AppDiagnostics.keychainCategory(for: account)
        let data = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        invalidateCache(for: account)

        var status = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        if status == errSecSuccess {
            #if targetEnvironment(simulator)
            removeSimulatorFallbackFile(account: account)
            #endif
            cacheLock.lock()
            memoryCache[account] = .some(trimmed)
            cacheLock.unlock()
            AppDiagnostics.logger.log(
                .debug,
                module: "keychain",
                event: "saved",
                fields: ["target_kind": .string(targetKind), "used_fallback": .bool(false)]
            )
            return true
        }
        #if targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            let ok = writeSimulatorFallbackFile(data, account: account)
            if ok {
                cacheLock.lock()
                memoryCache[account] = .some(trimmed)
                cacheLock.unlock()
                AppDiagnostics.logger.log(
                    .debug,
                    module: "keychain",
                    event: "saved",
                    fields: ["target_kind": .string(targetKind), "used_fallback": .bool(true)]
                )
            } else {
                AppDiagnostics.logger.log(
                    .error,
                    module: "keychain",
                    event: "save_failed",
                    fields: ["target_kind": .string(targetKind), "os_status": .integer(Int64(status)), "used_fallback": .bool(true)]
                )
            }
            return ok
        }
        #endif
        AppDiagnostics.logger.log(
            .error,
            module: "keychain",
            event: "save_failed",
            fields: ["target_kind": .string(targetKind), "os_status": .integer(Int64(status))]
        )
        return false
    }

    public static func load(account: String) -> String? {
        cacheLock.lock()
        if let cached = memoryCache[account] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            let decoded = String(data: data, encoding: .utf8)
            cacheLock.lock()
            memoryCache[account] = .some(decoded)
            cacheLock.unlock()
            return decoded
        }
        #if targetEnvironment(simulator)
        if let data = readSimulatorFallbackFile(account: account) {
            let decoded = String(data: data, encoding: .utf8)
            cacheLock.lock()
            memoryCache[account] = .some(decoded)
            cacheLock.unlock()
            return decoded
        }
        if status == errSecMissingEntitlement {
            cacheLock.lock()
            memoryCache[account] = .some(nil)
            cacheLock.unlock()
            return nil
        }
        #endif
        if status == errSecItemNotFound {
            cacheLock.lock()
            memoryCache[account] = .some(nil)
            cacheLock.unlock()
            return nil
        }
        AppDiagnostics.logger.log(
            .warning,
            module: "keychain",
            event: "load_failed",
            fields: [
                "target_kind": .string(AppDiagnostics.keychainCategory(for: account)),
                "os_status": .integer(Int64(status)),
            ]
        )
        return nil
    }

    @discardableResult
    public static func delete(account: String) -> Bool {
        invalidateCache(for: account)
        let targetKind = AppDiagnostics.keychainCategory(for: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        #if targetEnvironment(simulator)
        removeSimulatorFallbackFile(account: account)
        #endif
        if status == errSecSuccess || status == errSecItemNotFound {
            cacheLock.lock()
            memoryCache[account] = .some(nil)
            cacheLock.unlock()
            if status == errSecSuccess {
                AppDiagnostics.logger.log(
                    .debug,
                    module: "keychain",
                    event: "deleted",
                    fields: ["target_kind": .string(targetKind)]
                )
            }
            return true
        }
        #if targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            cacheLock.lock()
            memoryCache[account] = .some(nil)
            cacheLock.unlock()
            return true
        }
        #endif
        AppDiagnostics.logger.log(
            .warning,
            module: "keychain",
            event: "delete_failed",
            fields: ["target_kind": .string(targetKind), "os_status": .integer(Int64(status))]
        )
        return false
    }

    public static func hasValue(account: String) -> Bool {
        guard let v = load(account: account) else { return false }
        return !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    #if targetEnvironment(simulator)
    private static func simulatorFallbackURL(account: String) -> URL {
        let safeName = account.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = appSupport.appendingPathComponent("AnyReadStore", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(".sim_key_\(safeName)")
    }

    private static func writeSimulatorFallbackFile(_ data: Data, account: String) -> Bool {
        let url = simulatorFallbackURL(account: account)
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    private static func readSimulatorFallbackFile(account: String) -> Data? {
        try? Data(contentsOf: simulatorFallbackURL(account: account))
    }

    private static func removeSimulatorFallbackFile(account: String) {
        try? FileManager.default.removeItem(at: simulatorFallbackURL(account: account))
    }
    #endif
}
