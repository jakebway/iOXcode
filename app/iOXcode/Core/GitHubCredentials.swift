import Foundation
import Security

/// The GitHub personal access token used to run and watch workflows on GitHub's own servers. Kept in the Keychain,
/// not a plain file under Paths like everything else iOXcode reads - unlike those, this is a real credential
/// (needs `repo` + `workflow` scope, or a fine-grained token with Actions: Read & write, Contents: Read).
enum GitHubCredentials {
    private static let service = "com.jakebway.ioxcode.github-token"

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    static func save(_ token: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(base as CFDictionary)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func clear() {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(base as CFDictionary)
        UserDefaults.standard.set(true, forKey: declinedKey)
    }

    // MARK: - Built-in token (baked in at CI time from the PERSONAL_ACCESS_KEY repo secret)
    //
    // CI drops a `.ghtoken` file at the root of the app bundle (see "Assemble the IPA" in app.yml) when that
    // secret is set. We only ever read it once, into the Keychain, so a stale bundled copy from an old build
    // can't silently resurrect a token you've deliberately removed - that's what `declinedKey` guards.
    private static let declinedKey = "GitHubCredentials.declinedBuiltInToken"

    static func importBuiltInIfNeeded() {
        guard load() == nil, !UserDefaults.standard.bool(forKey: declinedKey) else { return }
        let path = Bundle.main.bundlePath + "/.ghtoken"
        guard let s = try? String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return }
        save(s)
    }
}
