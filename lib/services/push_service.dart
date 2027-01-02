import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../api/webtrees_client.dart';
import '../firebase_options.dart';
import 'diagnostic_log.dart';
import 'push_crypto.dart';

/// The relay that forwards the site's sealed notifications to Firebase
/// Cloud Messaging. It knows this device's push token, never the content.
const pushRelayUrl = 'https://webtrees-mobile.net/relay';

const _secureStorage = FlutterSecureStorage();
const _kDeviceIdKey = 'push_device_id';
const _kDeviceSecretKey = 'push_device_secret';
// Android only: iOS keeps the key in the keychain of the notification
// service extension, which opens the notifications there (PushKey.swift).
const _kPrivateKeyKey = 'push_private_key';

const _iosKeyChannel = MethodChannel('net.webtrees.webtreesmobile/push');

const _androidChannel = AndroidNotificationDetails(
  'webtrees',
  'webtrees',
  importance: Importance.high,
  priority: Priority.high,
);

/// Why push notifications couldn't be switched on.
enum PushError { permissionDenied, noToken, relayUnreachable, siteRefused }

/// One kind of event the site can notify about, with the user's switch.
class PushEvent {
  const PushEvent({required this.type, required this.label, required this.isEnabled});

  final String type;
  final String label;
  final bool isEnabled;
}

/// What the site's push module says for the signed-in user.
class PushStatus {
  const PushStatus({required this.isAvailable, required this.isThisDeviceOn, required this.events});

  /// The site is registered with the relay and can send.
  final bool isAvailable;

  /// The site has this device among the user's devices.
  final bool isThisDeviceOn;

  final List<PushEvent> events;
}

/// Push notifications through the optional webtrees-mobile-push module.
///
/// Switching them on asks for the permission, registers the push token with
/// the relay and gives the site the relay's device id and secret plus this
/// device's public key. The site encrypts every notification for that key;
/// Firebase, Apple and the relay only ever see ciphertext. Nothing of
/// Firebase runs until the user switches push notifications on.
class PushService {
  PushService._();

  static final instance = PushService._();

  final _relay = Dio(
    BaseOptions(
      baseUrl: '$pushRelayUrl/',
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 15),
      validateStatus: (status) => status != null && status < 500,
    ),
  );

  bool _isStarted = false;

  /// At app start: listen for notifications again if they are switched on.
  Future<void> startIfOn() async {
    try {
      if (await _read(_kDeviceIdKey) != null) await _start();
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
    }
  }

  Future<void> _start() async {
    if (_isStarted) return;
    _isStarted = true;
    if (Firebase.apps.isEmpty) await Firebase.initializeApp(options: firebaseOptions);
    final messaging = FirebaseMessaging.instance;
    if (Platform.isAndroid) {
      FirebaseMessaging.onBackgroundMessage(showPushInBackground);
      await _initLocalNotifications();
      FirebaseMessaging.onMessage.listen((message) => _show(message));
    } else {
      // The extension has already opened it; show it in the app too.
      await messaging.setForegroundNotificationPresentationOptions(alert: true, badge: true, sound: true);
    }
    // The relay sends to FCM registration tokens; FCM's newer registration
    // by installation ID would need the relay changed first.
    // ignore: deprecated_member_use
    messaging.onTokenRefresh.listen((token) async {
      try {
        await _updateToken(token);
      } on Exception catch (error, stackTrace) {
        DiagnosticLog.instance.error('push', error, stackTrace);
      }
    });
  }

  /// What the site offers; null without the module (or offline).
  Future<PushStatus?> status(WebtreesClient client) async {
    try {
      final data = await client.pushStatus(await _read(_kDeviceIdKey));
      if (data['ok'] != true) return null;
      final devices = (data['devices'] as List<dynamic>? ?? []).whereType<Map<String, dynamic>>();
      return PushStatus(
        isAvailable: data['isAvailable'] == true,
        isThisDeviceOn: devices.any((device) => device['isThisDevice'] == true),
        events: [
          for (final event in (data['events'] as List<dynamic>? ?? []).whereType<Map<String, dynamic>>())
            PushEvent(
              type: '${event['type']}',
              label: '${event['label']}',
              isEnabled: event['isEnabled'] == true,
            ),
        ],
      );
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
      return null;
    }
  }

  /// Switches push notifications on for this device and the signed-in user.
  Future<PushError?> switchOn(WebtreesClient client, {required String deviceName}) async {
    try {
      await _start();
      final messaging = FirebaseMessaging.instance;
      final permission = await messaging.requestPermission();
      if (permission.authorizationStatus == AuthorizationStatus.denied) return PushError.permissionDenied;
      if (Platform.isIOS && await messaging.getAPNSToken() == null) return PushError.noToken;
      // ignore: deprecated_member_use
      final token = await messaging.getToken(); // see onTokenRefresh
      if (token == null) return PushError.noToken;

      if (!await _registerWithRelay(token)) return PushError.relayUnreachable;
      final result = await client.pushRegister(
        deviceId: (await _read(_kDeviceIdKey))!,
        deviceSecret: (await _read(_kDeviceSecretKey))!,
        publicKey: await _publicKey(),
        platform: Platform.isIOS ? 'ios' : 'android',
        name: deviceName,
      );
      DiagnosticLog.instance.info('Push: registered ok=${result['ok']} available=${result['isAvailable']}');
      return result['ok'] == true ? null : PushError.siteRefused;
    } on DioException catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
      return PushError.relayUnreachable;
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
      return PushError.noToken;
    }
  }

  /// Switches them off: the site and the relay forget this device. Also on
  /// signing out, while the session still exists.
  Future<void> switchOff(WebtreesClient client) async {
    final String? id;
    final String? secret;
    try {
      id = await _read(_kDeviceIdKey);
      secret = await _read(_kDeviceSecretKey);
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
      return; // secure storage unavailable
    }
    if (id == null) return;
    try {
      await client.pushUnregister(id);
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
    }
    try {
      await _relay.delete<dynamic>('v1/devices/$id', options: Options(headers: {'Authorization': 'Bearer $secret'}));
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
    }
    await _secureStorage.delete(key: _kDeviceIdKey);
    await _secureStorage.delete(key: _kDeviceSecretKey);
    await _secureStorage.delete(key: _kPrivateKeyKey);
    if (Platform.isIOS) await _iosKeyChannel.invokeMethod<void>('deleteKey');
    try {
      // ignore: deprecated_member_use
      if (Firebase.apps.isNotEmpty) await FirebaseMessaging.instance.deleteToken(); // see onTokenRefresh
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
    }
  }

  /// Switches one kind of event on or off.
  Future<bool> setEvent(WebtreesClient client, String type, bool isEnabled) async {
    try {
      return (await client.pushEvents({type: isEnabled}))['ok'] == true;
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
      return false;
    }
  }

  /// A test notification to all of the user's devices.
  Future<bool> sendTest(WebtreesClient client) async {
    try {
      return (await client.pushTest())['ok'] == true;
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('push', error, stackTrace);
      return false;
    }
  }

  /// The relay's device for this push token: a new one, or the known one
  /// with the current token.
  Future<bool> _registerWithRelay(String token) async {
    if (await _read(_kDeviceIdKey) != null && await _updateToken(token)) return true;
    final response = await _relay.post<dynamic>(
      'v1/devices',
      data: {'platform': Platform.isIOS ? 'ios' : 'android', 'token': token},
    );
    final data = response.data;
    if (response.statusCode != 201 || data is! Map || data['device_id'] is! String || data['device_secret'] is! String) {
      DiagnosticLog.instance.info('Push: relay answered ${response.statusCode}');
      return false;
    }
    await _secureStorage.write(key: _kDeviceIdKey, value: data['device_id'] as String);
    await _secureStorage.write(key: _kDeviceSecretKey, value: data['device_secret'] as String);
    return true;
  }

  Future<bool> _updateToken(String token) async {
    final id = await _read(_kDeviceIdKey);
    final secret = await _read(_kDeviceSecretKey);
    if (id == null || secret == null) return false;
    final response = await _relay.put<dynamic>(
      'v1/devices/$id',
      data: {'token': token},
      options: Options(headers: {'Authorization': 'Bearer $secret'}),
    );
    return response.statusCode == 200;
  }

  Future<String> _publicKey() async {
    if (Platform.isIOS) return (await _iosKeyChannel.invokeMethod<String>('publicKey'))!;
    return pushPublicKey(await _androidKeyPair(create: true) ?? (throw StateError('no key')));
  }
}

Future<String?> _read(String key) => _secureStorage.read(key: key);

Future<SimpleKeyPair?> _androidKeyPair({bool create = false}) async {
  final stored = await _read(_kPrivateKeyKey);
  if (stored != null) return pushKeyPairFrom(stored);
  if (!create) return null;
  final keyPair = await newPushKeyPair();
  await _secureStorage.write(key: _kPrivateKeyKey, value: await pushPrivateKey(keyPair));
  return keyPair;
}

final _notifications = FlutterLocalNotificationsPlugin();

Future<void> _initLocalNotifications() => _notifications.initialize(
  settings: const InitializationSettings(android: AndroidInitializationSettings('@mipmap/ic_launcher')),
);

/// Android: Firebase hands over the sealed data message; this opens it and
/// shows it. Anything this device's key can't open is dropped.
Future<void> _show(RemoteMessage message) async {
  final payload = message.data['p'];
  if (payload is! String) return;
  final keyPair = await _androidKeyPair();
  if (keyPair == null) return;
  final content = await openPushPayload(payload, keyPair);
  if (content == null) return;
  await _notifications.show(
    id: '${content['id'] ?? payload}'.hashCode & 0x7fffffff,
    title: '${content['title'] ?? ''}',
    body: '${content['body'] ?? ''}',
    notificationDetails: const NotificationDetails(android: _androidChannel),
  );
}

/// The same while the app isn't running (its own isolate).
@pragma('vm:entry-point')
Future<void> showPushInBackground(RemoteMessage message) async {
  await _initLocalNotifications();
  await _show(message);
}
