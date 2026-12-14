import Foundation
import Security

nonisolated enum TerminalSSHPasswordStore {
    private static let queue = DispatchQueue(label: "com.foofoil.ssh.keychain")

    static func load(for ssh: TerminalLaunchConfiguration.SSH) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                var query = query(for: ssh)
                query[kSecReturnData as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                let password = (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
                continuation.resume(returning: status == errSecSuccess ? password : nil)
            }
        }
    }

    static func save(_ password: String, for ssh: TerminalLaunchConfiguration.SSH) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                let lookup = query(for: ssh)
                let value = [kSecValueData as String: Data(password.utf8)]
                var attributes = lookup.merging(value) { _, new in new }
                attributes[kSecAttrLabel as String] = "foofoil · \(account(for: ssh))"
                let added = SecItemAdd(attributes as CFDictionary, nil)
                let status = added == errSecDuplicateItem
                    ? SecItemUpdate(lookup as CFDictionary, value as CFDictionary)
                    : added
                continuation.resume(returning: status == errSecSuccess)
            }
        }
    }

    private static func query(for ssh: TerminalLaunchConfiguration.SSH) -> [String: Any] {
        // macOS 登录钥匙串按应用签名控制访问，条目仅保存在本机。
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.markonce.foofoil.ssh",
         kSecAttrAccount as String: account(for: ssh)]
    }

    static func account(for ssh: TerminalLaunchConfiguration.SSH) -> String {
        "\(ssh.username)@[\(ssh.host.lowercased())]:\(ssh.port)"
    }
}
