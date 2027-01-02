import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// Binds the key to this use - the same text as in the webtrees-mobile-push
/// module (RelayClient::INFO) and the iOS notification service extension.
const _info = 'webtrees-mobile-push 1';

const _keyLength = 32;
const _nonceLength = 12;
const _macLength = 16;

/// Opens a notification the webtrees-mobile-push module sealed for this
/// device's X25519 key:
/// ephemeral public key (32) | nonce (12) | ChaCha20-Poly1305 ciphertext | tag (16),
/// the key being HKDF-SHA256(X25519(key, ephemeral), salt: ephemeral | own public key).
/// Null for anything that isn't such a notification for this key.
Future<Map<String, dynamic>?> openPushPayload(String payload, SimpleKeyPair keyPair) async {
  try {
    final data = base64Url.decode(base64Url.normalize(payload));
    if (data.length < _keyLength + _nonceLength + _macLength) return null;
    final ephemeral = data.sublist(0, _keyLength);
    final nonce = data.sublist(_keyLength, _keyLength + _nonceLength);
    final cipherText = data.sublist(_keyLength + _nonceLength, data.length - _macLength);
    final mac = data.sublist(data.length - _macLength);

    final publicKey = await keyPair.extractPublicKey();
    final shared = await X25519().sharedSecretKey(
      keyPair: keyPair,
      remotePublicKey: SimplePublicKey(ephemeral, type: KeyPairType.x25519),
    );
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: shared,
      nonce: [...ephemeral, ...publicKey.bytes],
      info: utf8.encode(_info),
    );
    final clearText = await Chacha20.poly1305Aead().decrypt(
      SecretBox(cipherText, nonce: nonce, mac: Mac(mac)),
      secretKey: key,
      aad: ephemeral,
    );
    final content = jsonDecode(utf8.decode(clearText));
    return content is Map<String, dynamic> ? content : null;
  } on Exception {
    return null;
  } on Error {
    return null; // e.g. a wrong key: the tag doesn't match
  }
}

/// A new key pair for this device.
Future<SimpleKeyPair> newPushKeyPair() => X25519().newKeyPair();

/// The key pair from its stored private key ([pushPrivateKey]).
Future<SimpleKeyPair> pushKeyPairFrom(String privateKey) =>
    X25519().newKeyPairFromSeed(base64Url.decode(base64Url.normalize(privateKey)));

/// The private key, to store.
Future<String> pushPrivateKey(SimpleKeyPair keyPair) async =>
    _b64(await keyPair.extractPrivateKeyBytes());

/// The public key, as the module expects it.
Future<String> pushPublicKey(SimpleKeyPair keyPair) async => _b64((await keyPair.extractPublicKey()).bytes);

String _b64(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
