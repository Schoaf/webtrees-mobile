import CryptoKit
import Foundation
import Security

/// This device's X25519 key for push notifications, in a keychain group that
/// the app and its notification service extension share. The app gives the
/// site the public key; the extension opens the notifications with the
/// private key, which never leaves the keychain.
enum PushKey {
    /// Binds the key to this use - the same text as in the
    /// webtrees-mobile-push module (RelayClient::INFO) and push_crypto.dart.
    private static let info = Data("webtrees-mobile-push 1".utf8)

    private static func query() -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "net.webtrees.webtreesmobile.push",
            kSecAttrAccount: "device-key",
        ]
        // "$(AppIdentifierPrefix)net.webtrees.webtreesmobile.push", from Info.plist
        if let group = Bundle.main.object(forInfoDictionaryKey: "PushKeychainGroup") as? String {
            query[kSecAttrAccessGroup] = group
        }
        return query
    }

    static func load() -> Curve25519.KeyAgreement.PrivateKey? {
        var query = query()
        query[kSecReturnData] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data)
    }

    /// The public key, base64url without padding; creates the key first.
    static func publicKey() -> String? {
        if let key = load() {
            return base64URL(key.publicKey.rawRepresentation)
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        var query = query()
        query[kSecValueData] = key.rawRepresentation
        // The extension runs while the phone is locked.
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
            return nil
        }
        return base64URL(key.publicKey.rawRepresentation)
    }

    static func delete() {
        SecItemDelete(query() as CFDictionary)
    }

    /// Opens a notification the module sealed for this key:
    /// ephemeral public key (32) | nonce (12) | ChaCha20-Poly1305 ciphertext | tag (16).
    static func open(_ payload: String) -> [String: Any]? {
        guard let key = load(), let data = data(base64URL: payload), data.count >= 32 + 12 + 16 else {
            return nil
        }
        let ephemeral = data.prefix(32)
        let nonce = data.subdata(in: 32..<44)
        let sealed = data.subdata(in: 44..<data.count)
        do {
            let shared = try key.sharedSecretFromKeyAgreement(
                with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeral)
            )
            let secret = shared.hkdfDerivedSymmetricKey(
                using: SHA256.self,
                salt: ephemeral + key.publicKey.rawRepresentation,
                sharedInfo: info,
                outputByteCount: 32
            )
            let box = try ChaChaPoly.SealedBox(
                nonce: ChaChaPoly.Nonce(data: nonce),
                ciphertext: sealed.prefix(sealed.count - 16),
                tag: sealed.suffix(16)
            )
            let clearText = try ChaChaPoly.open(box, using: secret, authenticating: ephemeral)
            return try JSONSerialization.jsonObject(with: clearText) as? [String: Any]
        } catch {
            return nil
        }
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func data(base64URL text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 {
            base64 += "="
        }
        return Data(base64Encoded: base64)
    }
}
