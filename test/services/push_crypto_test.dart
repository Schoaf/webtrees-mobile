import 'package:flutter_test/flutter_test.dart';
import 'package:webtrees_mobile/services/push_crypto.dart';

// Sealed by the webtrees-mobile-push module (RelayClient::seal) for this key.
const _privateKey = 'BwcHBwcHBwcHBwcHBwcHByoqKioqKioqKioqKioqKio';
const _publicKey = 'tA_cMUbha41KbsWuKSQyM5LIxHGacduqLWb1luHiYEk';
const _payload =
    'dvV4Y7Zly-Zi28HnG-KTlQ_SI2yi8syaD3Haxeivkm0vpOuMZUjnZYExKH-EmE0Li3YbhbcQJ6ctvFIG0ErFPwHw9GgTbg2HmdRqatTVNlIqTgv-BpGqOEfaUI9PqwK3u0r4osJCpdmJhovDvnUxOkuDPIkvWoiyZL8';

void main() {
  test('opens what the module sealed', () async {
    final keyPair = await pushKeyPairFrom(_privateKey);
    expect(await pushPublicKey(keyPair), _publicKey);
    expect(await openPushPayload(_payload, keyPair), {'v': 1, 'title': 'Neue Nachricht von Anna', 'body': 'Grüße ✓'});
  });

  test('another key cannot open it', () async {
    expect(await openPushPayload(_payload, await newPushKeyPair()), isNull);
  });

  test('a changed payload does not open', () async {
    final keyPair = await pushKeyPairFrom(_privateKey);
    final changed = _payload.replaceRange(60, 61, _payload[60] == 'A' ? 'B' : 'A');
    expect(await openPushPayload(changed, keyPair), isNull);
    expect(await openPushPayload('not base64!', keyPair), isNull);
  });

  test('a stored key keeps its public key', () async {
    final keyPair = await newPushKeyPair();
    final again = await pushKeyPairFrom(await pushPrivateKey(keyPair));
    expect(await pushPublicKey(again), await pushPublicKey(keyPair));
  });
}
