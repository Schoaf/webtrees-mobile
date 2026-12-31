import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webtrees_mobile/api/webtrees_client.dart';
import 'package:webtrees_mobile/state/app_providers.dart';
import 'package:webtrees_mobile/state/language.dart';

class MockWebtreesClient extends Mock implements WebtreesClient {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // AuthController persists the session cookie via flutter_secure_storage,
  // which talks to a real platform channel with no native implementation
  // under `flutter test`. Fake that channel with a tiny in-memory store so
  // the real save/restore/clear code paths run instead of always hitting
  // the "secure storage unavailable" catch branches.
  const secureStorageChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final secureStore = <String, String>{};

  Future<Object?> handleSecureStorageCall(MethodCall call) async {
    final args = call.arguments as Map;
    switch (call.method) {
      case 'write':
        secureStore[args['key'] as String] = args['value'] as String;
        return null;
      case 'read':
        return secureStore[args['key'] as String];
      case 'delete':
        secureStore.remove(args['key'] as String);
        return null;
      case 'deleteAll':
        secureStore.clear();
        return null;
    }
    return null;
  }

  setUp(() {
    secureStore.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      secureStorageChannel,
      handleSecureStorageCall,
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      secureStorageChannel,
      null,
    );
  });

  late MockWebtreesClient client;
  late ProviderContainer container;

  setUp(() {
    client = MockWebtreesClient();
    when(() => client.usePrettyUrls).thenReturn(false);
    container = ProviderContainer(overrides: [webtreesClientProvider.overrideWithValue(client)]);
    addTearDown(container.dispose);
  });

  group('SelectedTabNotifier', () {
    test('defaults to 0 and updates on select()', () {
      final notifier = container.read(selectedTabProvider.notifier);
      expect(container.read(selectedTabProvider), 0);
      notifier.select(2);
      expect(container.read(selectedTabProvider), 2);
    });
  });

  group('ServerUrlNotifier / TreeNameNotifier', () {
    test('default to the production server and tree', () {
      expect(container.read(serverUrlProvider), productionServerUrl);
      expect(container.read(treeNameProvider), productionTreeName);
    });

    test('set() updates state and persists to secure storage', () async {
      await container.read(serverUrlProvider.notifier).set('https://other.example.com/');
      await container.read(treeNameProvider.notifier).set('OtherTree');

      expect(container.read(serverUrlProvider), 'https://other.example.com/');
      expect(container.read(treeNameProvider), 'OtherTree');
      expect(secureStore['active_server_url'], 'https://other.example.com/');
      expect(secureStore['active_tree_name'], 'OtherTree');
    });
  });

  group('loadActiveConnection', () {
    test('is empty when no server was ever chosen (first start shows the server selection)', () async {
      final active = await loadActiveConnection();
      expect(active.serverUrl, isEmpty);
      expect(active.treeName, isEmpty);
    });

    test('returns a previously persisted server/tree', () async {
      secureStore['active_server_url'] = 'https://other.example.com/';
      secureStore['active_tree_name'] = 'OtherTree';

      final active = await loadActiveConnection();

      expect(active.serverUrl, 'https://other.example.com/');
      expect(active.treeName, 'OtherTree');
    });
  });

  group('parseLegalLinks', () {
    test('is null when the server does not say (older api4webtrees)', () {
      expect(parseLegalLinks({'api': 69}), isNull);
    });

    test('reads types, title and url, and skips entries without title or http(s) address', () {
      final links = parseLegalLinks({
        'legalLinks': [
          {
            'types': ['imprint', 'privacy'],
            'title': 'Impressum und Datenschutzerklärung',
            'url': 'https://example.org/impressum',
          },
          {'types': ['terms'], 'title': '', 'url': 'https://example.org/terms'},
          {'types': ['privacy'], 'title': 'Datenschutz', 'url': 'javascript:alert(1)'},
          {'title': 'Ohne Art', 'url': 'http://example.org/x'},
        ],
      })!;

      expect(links.map((link) => link.title), ['Impressum und Datenschutzerklärung', 'Ohne Art']);
      expect(links.first.types, ['imprint', 'privacy']);
      expect(links.first.url, Uri.parse('https://example.org/impressum'));
      expect(links.last.types, isEmpty);
    });

    test('an empty list means the website offers none', () {
      expect(parseLegalLinks({'legalLinks': <dynamic>[]}), isEmpty);
    });
  });

  group('privacyPolicyUrl', () {
    testWidgets('builds the module route for the current tree against the current server', (tester) async {
      late String url;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: Consumer(
            builder: (context, ref, _) {
              url = privacyPolicyUrl(ref);
              return const SizedBox();
            },
          ),
        ),
      );

      expect(
        url,
        '$productionServerUrl/'
        'index.php?route=%2Fmodule%2Fprivacy-policy%2FPage%2F$productionTreeName',
      );
    });
  });

  group('siteUrl', () {
    test('adds index.php and the mobile flag to a plain server URL', () {
      expect(siteUrl('https://example.org/', mobile: true).toString(), 'https://example.org/index.php?mobile=1');
      expect(siteUrl('https://example.org', mobile: false).toString(), 'https://example.org/index.php?mobile=0');
      expect(siteUrl('https://example.org/webtrees/', mobile: false).toString(), 'https://example.org/webtrees/index.php?mobile=0');
    });

    test('keeps an existing route parameter', () {
      final uri = siteUrl('https://example.org/index.php?route=%2Fmodule%2Fprivacy-policy%2FPage%2Ftree', mobile: true);

      expect(uri.path, '/index.php');
      expect(uri.queryParameters, {'route': '/module/privacy-policy/Page/tree', 'mobile': '1'});
    });
  });

  group('AuthController.login', () {
    test('without a saved tree, picks the first tree the account sees after signing in', () async {
      final c = ProviderContainer(
        overrides: [
          webtreesClientProvider.overrideWithValue(client),
          treeNameProvider.overrideWith(() => TreeNameNotifier(initial: '')),
        ],
      );
      addTearDown(c.dispose);
      // Guests see no tree on this site - only the signed-in account does.
      var calls = 0;
      when(() => client.info(null)).thenAnswer((_) async {
        calls++;
        return calls == 1
            ? {'csrf': 'tok', 'trees': <dynamic>[]}
            : {
                'user': {'loggedIn': true, 'userName': 'alice'},
                'trees': [
                  {'name': 'Ahnen'},
                ],
              };
      });
      when(() => client.login(username: 'alice', password: 'pw')).thenAnswer((_) async => true);
      when(() => client.sessionCookie).thenReturn('c');

      final error = await c.read(authControllerProvider.notifier).login('alice', 'pw');

      expect(error, isNull);
      expect(c.read(treeNameProvider), 'Ahnen');
    });

    test('an account that sees no tree at all gets a clear error', () async {
      final c = ProviderContainer(
        overrides: [
          webtreesClientProvider.overrideWithValue(client),
          treeNameProvider.overrideWith(() => TreeNameNotifier(initial: '')),
        ],
      );
      addTearDown(c.dispose);
      when(() => client.info(null)).thenAnswer(
        (_) async => {
          'csrf': 'tok',
          'user': {'loggedIn': true},
          'trees': <dynamic>[],
        },
      );
      when(() => client.login(username: 'alice', password: 'pw')).thenAnswer((_) async => true);

      expect(await c.read(authControllerProvider.notifier).login('alice', 'pw'), AuthError.noTrees);
    });

    test('an unexpected response (e.g. an HTML error page) ends with an error, not a stuck spinner', () async {
      when(() => client.info('Famtree')).thenAnswer((_) async => throw TypeError());

      final error = await container.read(authControllerProvider.notifier).login('alice', 'pw');

      expect(error, AuthError.loginFailedGeneric);
    });

    test('on success, saves the session and reflects the logged-in user', () async {
      var infoCallCount = 0;
      when(() => client.info('Famtree')).thenAnswer((_) async {
        infoCallCount++;
        if (infoCallCount == 1) return {'csrf': 'tok-1'};
        return {
          'user': {'loggedIn': true, 'userName': 'alice', 'realName': 'Alice A.'},
        };
      });
      when(() => client.login(username: 'alice', password: 's3cret')).thenAnswer((_) async => true);
      when(() => client.sessionCookie).thenReturn('wtcookie=abc');

      final error = await container.read(authControllerProvider.notifier).login('alice', 's3cret');

      expect(error, isNull);
      final state = container.read(authControllerProvider);
      expect(state.loggedIn, isTrue);
      expect(state.userName, 'alice');
      expect(state.realName, 'Alice A.');
      expect(infoCallCount, 2);
      expect(secureStore['wt_session_cookie'], 'wtcookie=abc');
    });

    test('a wrong password returns the German "wrong credentials" message without a second info() call', () async {
      when(() => client.info('Famtree')).thenAnswer((_) async => {'csrf': 'tok-1'});
      when(() => client.login(username: 'alice', password: 'wrong')).thenAnswer((_) async => false);

      final error = await container.read(authControllerProvider.notifier).login('alice', 'wrong');

      expect(error, AuthError.invalidCredentials);
      expect(container.read(authControllerProvider).loggedIn, isFalse);
      verify(() => client.info('Famtree')).called(1);
    });

    test('login() succeeding but the follow-up info() showing loggedIn=false surfaces a retry message', () async {
      var infoCallCount = 0;
      when(() => client.info('Famtree')).thenAnswer((_) async {
        infoCallCount++;
        if (infoCallCount == 1) return {'csrf': 'tok-1'};
        return {
          'user': {'loggedIn': false},
        };
      });
      when(() => client.login(username: 'alice', password: 's3cret')).thenAnswer((_) async => true);

      final error = await container.read(authControllerProvider.notifier).login('alice', 's3cret');

      expect(error, AuthError.loginDidNotWork);
      expect(container.read(authControllerProvider).loggedIn, isFalse);
    });

    test('a connection-error DioException is collapsed to a friendly unreachable-server message', () async {
      when(() => client.info('Famtree')).thenThrow(
        DioException(requestOptions: RequestOptions(path: '/'), type: DioExceptionType.connectionError),
      );

      final error = await container.read(authControllerProvider.notifier).login('alice', 's3cret');

      expect(error, AuthError.serverUnreachable);
    });

    test('a badCertificate DioException gets its own message', () async {
      when(() => client.info('Famtree')).thenThrow(
        DioException(requestOptions: RequestOptions(path: '/'), type: DioExceptionType.badCertificate),
      );

      final error = await container.read(authControllerProvider.notifier).login('alice', 's3cret');

      expect(error, AuthError.insecureConnection);
    });

    test('any other Exception falls back to a generic failure message', () async {
      when(() => client.info('Famtree')).thenThrow(Exception('boom'));

      final error = await container.read(authControllerProvider.notifier).login('alice', 's3cret');

      expect(error, AuthError.loginFailedGeneric);
    });
  });

  group('account language on the first sign-in (#30)', () {
    void signInAnswers(String language) {
      var calls = 0;
      when(() => client.info('Famtree')).thenAnswer((_) async {
        calls++;
        if (calls.isOdd) return {'csrf': 'tok'};
        return {
          'user': {'loggedIn': true, 'userName': 'alice', 'language': language},
        };
      });
      when(() => client.login(username: 'alice', password: 'pw')).thenAnswer((_) async => true);
      when(() => client.sessionCookie).thenReturn('c');
    }

    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('the app starts in the account language, but only on the first sign-in', () async {
      signInAnswers('nl');
      await container.read(authControllerProvider.notifier).login('alice', 'pw');
      expect(container.read(languageProvider), 'nl');

      await container.read(languageProvider.notifier).set(null);
      signInAnswers('de');
      await container.read(authControllerProvider.notifier).login('alice', 'pw');
      expect(container.read(languageProvider), isNull, reason: 'afterwards the app setting applies');
    });

    test('a language picked in the app wins, and one the app lacks is ignored', () async {
      await container.read(languageProvider.notifier).set('de');
      signInAnswers('nl');
      await container.read(authControllerProvider.notifier).login('alice', 'pw');
      expect(container.read(languageProvider), 'de');

      await container.read(languageProvider.notifier).set(null);
      SharedPreferences.setMockInitialValues({});
      signInAnswers('fr');
      await container.read(authControllerProvider.notifier).login('alice', 'pw');
      expect(container.read(languageProvider), isNull);
    });
  });

  group('AuthController.adoptPairedSession', () {
    test('on success, saves the session and reflects the logged-in user - only one info() call', () async {
      when(() => client.info('Famtree')).thenAnswer(
        (_) async => {
          'user': {'loggedIn': true, 'userName': 'alice', 'realName': 'Alice A.', 'isAdmin': true},
        },
      );
      when(() => client.sessionCookie).thenReturn('wtcookie=paired');

      final error = await container.read(authControllerProvider.notifier).adoptPairedSession('Famtree');

      expect(error, isNull);
      final state = container.read(authControllerProvider);
      expect(state.loggedIn, isTrue);
      expect(state.userName, 'alice');
      expect(state.isAdmin, isTrue);
      expect(secureStore['wt_session_cookie'], 'wtcookie=paired');
      // Unlike login(), pairing already authenticated server-side - this
      // only needs to confirm it, not establish a CSRF context first.
      verify(() => client.info('Famtree')).called(1);
    });

    test('a session that somehow is not actually logged in surfaces a retry message', () async {
      when(() => client.info('Famtree')).thenAnswer(
        (_) async => {
          'user': {'loggedIn': false},
        },
      );

      final error = await container.read(authControllerProvider.notifier).adoptPairedSession('Famtree');

      expect(error, AuthError.loginDidNotWork);
      expect(container.read(authControllerProvider).loggedIn, isFalse);
    });

    test('a connection-error DioException is collapsed to a friendly unreachable-server message', () async {
      when(() => client.info('Famtree')).thenThrow(
        DioException(requestOptions: RequestOptions(path: '/'), type: DioExceptionType.connectionError),
      );

      final error = await container.read(authControllerProvider.notifier).adoptPairedSession('Famtree');

      expect(error, AuthError.serverUnreachable);
    });
  });

  group('AuthController.logout', () {
    test('clears the client session, deletes the stored cookie, and resets state', () async {
      secureStore['wt_session_cookie'] = 'wtcookie=abc';
      when(() => client.clearSession()).thenReturn(null);

      await container.read(authControllerProvider.notifier).logout();

      final state = container.read(authControllerProvider);
      expect(state.loggedIn, isFalse);
      expect(state.userName, isNull);
      verify(() => client.clearSession()).called(1);
      expect(secureStore.containsKey('wt_session_cookie'), isFalse);
    });
  });

  group('AuthController.tryRestoreSession', () {
    test('does nothing when no cookie was saved', () async {
      await container.read(authControllerProvider.notifier).tryRestoreSession();

      expect(container.read(authControllerProvider).loggedIn, isFalse);
      verifyNever(() => client.restoreSession(cookie: any(named: 'cookie')));
    });

    test('restores a saved cookie and logs the user in when the session is still valid', () async {
      secureStore['wt_session_cookie'] = 'wtcookie=abc';
      when(() => client.restoreSession(cookie: 'wtcookie=abc')).thenReturn(null);
      when(() => client.info('Famtree')).thenAnswer(
        (_) async => {
          'user': {'loggedIn': true, 'userName': 'bob', 'realName': 'Bob B.'},
        },
      );

      await container.read(authControllerProvider.notifier).tryRestoreSession();

      final state = container.read(authControllerProvider);
      expect(state.loggedIn, isTrue);
      expect(state.userName, 'bob');
      verify(() => client.restoreSession(cookie: 'wtcookie=abc')).called(1);
    });

    test('a no-longer-valid session clears the client and the stored cookie', () async {
      secureStore['wt_session_cookie'] = 'wtcookie=stale';
      when(() => client.restoreSession(cookie: 'wtcookie=stale')).thenReturn(null);
      when(() => client.info('Famtree')).thenAnswer(
        (_) async => {
          'user': {'loggedIn': false},
        },
      );
      when(() => client.clearSession()).thenReturn(null);

      await container.read(authControllerProvider.notifier).tryRestoreSession();

      expect(container.read(authControllerProvider).loggedIn, isFalse);
      verify(() => client.clearSession()).called(1);
      expect(secureStore.containsKey('wt_session_cookie'), isFalse);
    });

    test('an unreachable server during restore leaves state logged-out without throwing', () async {
      secureStore['wt_session_cookie'] = 'wtcookie=abc';
      when(() => client.restoreSession(cookie: 'wtcookie=abc')).thenReturn(null);
      when(() => client.info('Famtree')).thenThrow(Exception('unreachable'));

      await container.read(authControllerProvider.notifier).tryRestoreSession();

      expect(container.read(authControllerProvider).loggedIn, isFalse);
    });
  });

  group('device token (api4webtrees level 47)', () {
    const loggedIn = {'loggedIn': true, 'userName': 'bob'};

    test('signing in with the biometric lock on gets a token', () async {
      secureStore['biometric_lock_enabled'] = '1';
      var calls = 0;
      when(() => client.info('Famtree')).thenAnswer((_) async {
        calls++;
        return calls == 1 ? {'csrf': 'tok'} : {'api': 47, 'user': loggedIn};
      });
      when(() => client.login(username: 'bob', password: 'pw')).thenAnswer((_) async => true);
      when(() => client.sessionCookie).thenReturn('c');
      when(() => client.issueDeviceToken(any())).thenAnswer((_) async => {'ok': true, 'deviceToken': 't1'});

      expect(await container.read(authControllerProvider.notifier).login('bob', 'pw'), isNull);
      expect(secureStore['wt_device_token'], 't1');
    });

    test('without the biometric lock, or on an older server, there is no token', () async {
      when(() => client.info('Famtree')).thenAnswer((_) async => {'api': 47, 'user': loggedIn});
      when(() => client.login(username: 'bob', password: 'pw')).thenAnswer((_) async => true);
      when(() => client.sessionCookie).thenReturn('c');

      await container.read(authControllerProvider.notifier).login('bob', 'pw');
      secureStore['biometric_lock_enabled'] = '1';
      when(() => client.info('Famtree')).thenAnswer((_) async => {'api': 46, 'user': loggedIn});
      await container.read(authControllerProvider.notifier).login('bob', 'pw');

      verifyNever(() => client.issueDeviceToken(any()));
      expect(secureStore.containsKey('wt_device_token'), isFalse);
    });

    test('a dropped session signs in again with the token and keeps the next one', () async {
      secureStore['wt_session_cookie'] = 'wtcookie=stale';
      secureStore['wt_device_token'] = 't1';
      when(() => client.restoreSession(cookie: 'wtcookie=stale')).thenReturn(null);
      var calls = 0;
      when(() => client.info('Famtree')).thenAnswer((_) async {
        calls++;
        return {'user': calls == 1 ? {'loggedIn': false} : loggedIn};
      });
      when(() => client.signInWithDeviceToken('t1')).thenAnswer((_) async => {'ok': true, 'deviceToken': 't2'});
      when(() => client.sessionCookie).thenReturn('wtcookie=new');

      await container.read(authControllerProvider.notifier).tryRestoreSession();

      expect(container.read(authControllerProvider).loggedIn, isTrue);
      expect(secureStore['wt_device_token'], 't2');
      expect(secureStore['wt_session_cookie'], 'wtcookie=new');
      verifyNever(() => client.clearSession());
    });

    test('a token the server no longer accepts is dropped and the login screen stays', () async {
      secureStore['wt_device_token'] = 't1';
      when(() => client.info('Famtree')).thenAnswer((_) async => {'user': {'loggedIn': false}});
      when(() => client.signInWithDeviceToken('t1')).thenAnswer((_) async => {'ok': false, 'error': 'device-expired'});

      await container.read(authControllerProvider.notifier).tryRestoreSession();

      expect(container.read(authControllerProvider).loggedIn, isFalse);
      expect(secureStore.containsKey('wt_device_token'), isFalse);
    });

    test('signing out disconnects the device on the server', () async {
      secureStore['wt_device_token'] = 't1';
      when(() => client.deleteDeviceToken('t1')).thenAnswer((_) async {});
      when(() => client.clearSession()).thenReturn(null);

      await container.read(authControllerProvider.notifier).logout();

      verify(() => client.deleteDeviceToken('t1')).called(1);
      expect(secureStore.containsKey('wt_device_token'), isFalse);
    });
  });

  group('clearSecureStorageAfterReinstall', () {
    test('a fresh install (no marker) wipes what iOS kept in the Keychain', () async {
      SharedPreferences.setMockInitialValues({});
      secureStore['session_cookie'] = 'old';
      secureStore['active_server_url'] = 'https://old.example.org';

      await clearSecureStorageAfterReinstall();

      expect(secureStore, isEmpty);
    });

    test('later launches (marker present) keep the session', () async {
      SharedPreferences.setMockInitialValues({});
      await clearSecureStorageAfterReinstall();
      secureStore['session_cookie'] = 'current';

      await clearSecureStorageAfterReinstall();

      expect(secureStore['session_cookie'], 'current');
    });
  });
}
