import Foundation
import Security

/// iPhone 與 iPad 之間共用的 256-bit TLS-PSK 配對憑證資料。
struct GPSPairingCredential: Equatable, Codable {
    let keyID: String
    let pskData: Data
    let deviceName: String

    /// 將配對金鑰編碼為 URL 字串，供 QR Code 掃描或跨裝置複製貼上。
    var pairingURLString: String {
        var components = URLComponents()
        components.scheme = "tlocation"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "id", value: keyID),
            URLQueryItem(name: "psk", value: Self.base64URLEncode(pskData)),
            URLQueryItem(name: "name", value: deviceName)
        ]
        return components.string ?? ""
    }

    static func parse(pairingURLString: String) -> GPSPairingCredential? {
        let trimmed = pairingURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "tlocation",
              url.host?.lowercased() == "pair",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            return nil
        }

        func value(_ name: String) -> String? {
            items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value
        }

        guard value("v") == "1",
              let keyID = value("id"), !keyID.isEmpty,
              let pskText = value("psk"),
              let pskData = base64URLDecode(pskText),
              pskData.count == 32 else {
            return nil
        }

        let name = value("name")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return GPSPairingCredential(
            keyID: keyID,
            pskData: pskData,
            deviceName: (name?.isEmpty == false) ? name! : "iPhone"
        )
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var base64 = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}

/// 發送端專用的 Keychain 配對金鑰管理。
///
/// 嚴格使用 `SecRandomCopyBytes` 生成 256-bit 高熵隨機金鑰，符合 RFC 9257
/// 外部預共享金鑰（>= 128 bits）規範，並以 `WhenUnlockedThisDeviceOnly` 保存。
enum GPSPairingStore {
    private static let service = "com.local.hotspotgps.sender.psk"
    private static let account = "active-pairing-v1"

    static func loadOrCreate(deviceName: String) -> GPSPairingCredential {
        if let existing = load() {
            return existing
        }
        return regenerate(deviceName: deviceName)
    }

    static func load() -> GPSPairingCredential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let credential = try? JSONDecoder().decode(GPSPairingCredential.self, from: data),
              credential.pskData.count == 32 else {
            return nil
        }
        return credential
    }

    @discardableResult
    static func regenerate(deviceName: String) -> GPSPairingCredential {
        var keyBytes = [UInt8](repeating: 0, count: 32)
        let keyStatus = SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes)
        var idBytes = [UInt8](repeating: 0, count: 4)
        let idStatus = SecRandomCopyBytes(kSecRandomDefault, idBytes.count, &idBytes)

        // 若系統 RNG 異常回退，不應繼續使用全零金鑰；實務上 iOS/macOS 皆會成功，
        // 若失敗仍填入 UUID 位元組作為最後防線。
        let finalKeyData: Data
        if keyStatus == errSecSuccess {
            finalKeyData = Data(keyBytes)
        } else {
            var fallback = Data()
            while fallback.count < 32 {
                var uuid = UUID().uuid
                withUnsafeBytes(of: &uuid) { fallback.append(contentsOf: $0) }
            }
            finalKeyData = fallback.prefix(32)
        }

        let finalKeyID: String
        if idStatus == errSecSuccess {
            finalKeyID = idBytes.map { String(format: "%02x", $0) }.joined()
        } else {
            finalKeyID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        }

        let credential = GPSPairingCredential(
            keyID: finalKeyID,
            pskData: finalKeyData,
            deviceName: deviceName
        )
        save(credential)
        return credential
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    @discardableResult
    private static func save(_ credential: GPSPairingCredential) -> Bool {
        delete()
        guard let encoded = try? JSONEncoder().encode(credential) else { return false }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }
}
