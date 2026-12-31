import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:webtrees_mobile/api/webtrees_client.dart';
import 'package:webtrees_mobile/l10n/app_localizations.dart';
import 'package:webtrees_mobile/screens/auth/login_screen.dart';
import 'package:webtrees_mobile/screens/auth/register_screen.dart';
import 'package:webtrees_mobile/screens/auth/server_screen.dart';
import 'package:webtrees_mobile/state/app_providers.dart';

class MockWebtreesClient extends Mock implements WebtreesClient {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  PackageInfo.setMockInitialValues(
    appName: 'Stammbaum',
    packageName: 'at.familiescharf.stammbaum',
    version: '1.2.3',
    buildNumber: '9',
    buildSignature: '',
  );

  const secureStorageChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      secureStorageChannel,
      (call) async => null,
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

  Future<void> pumpScreen(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: Locale('de'),
          home: LoginScreen(),
        ),
      ),
    );
  }

  testWidgets('shows the tree title once info() resolves', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer(
      (_) async => {
        'trees': [
          {'name': 'Famtree', 'title': 'Familie Muster'},
        ],
      },
    );

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.text('Familie Muster'), findsOneWidget);
  });

  testWidgets('silently ignores a failed info() - no title, no crash', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer((_) => Future.error(Exception('offline')));

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.text('Anmelden'), findsWidgets);
  });

  testWidgets('lets the system password manager fill in username and password', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer((_) async => {});

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    final hints = tester.widgetList<TextField>(find.byType(TextField)).map((field) => field.autofillHints).toList();
    expect(hints, [
      [AutofillHints.username],
      [AutofillHints.password],
    ]);
    expect(find.byType(AutofillGroup), findsOneWidget);
  });

  testWidgets('shows the active server, and "Ändern" opens the server screen', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer((_) async => {'api': 99, 'trees': <dynamic>[]});

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.text('Server: stammbaum.familiescharf.at'), findsOneWidget);

    await tester.tap(find.text('Ändern'));
    await tester.pumpAndSettle();

    expect(find.byType(ServerScreen), findsOneWidget);
  });

  testWidgets('shows webtrees\' welcome text and hides "Registrieren" when the site disallows it', (tester) async {
    when(() => client.info('Famtree', lang: 'de')).thenAnswer(
      (_) async => {
        'trees': <dynamic>[],
        'loginForm': {
          'welcomeMessage': 'Nur f&uuml;r Familie.<br>Bitte anmelden.',
          'isSelfRegistrationAllowed': false,
          'registrationTerms': null,
        },
      },
    );

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.textContaining('Bitte anmelden.'), findsOneWidget);
    expect(find.text('Registrieren'), findsNothing);
  });

  testWidgets('hides "Datenschutz" when the server says the privacy-policy module is off', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer(
      (_) async => {
        'trees': [
          {'name': 'Famtree', 'availableModules': <String>['_api4webtrees_']},
        ],
      },
    );
    when(() => client.info('Famtree')).thenAnswer(
      (_) async => {
        'trees': [
          {'name': 'Famtree', 'availableModules': <String>['_api4webtrees_']},
        ],
      },
    );

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.text('Datenschutz'), findsNothing);
  });

  testWidgets('shows the legal pages the server lists instead of the privacy-policy module', (tester) async {
    final info = {
      'legalLinks': [
        {
          'types': ['imprint', 'privacy'],
          'title': 'Impressum und Datenschutzerklärung',
          'url': 'https://example.org/impressum',
        },
      ],
      'trees': [
        {'name': 'Famtree', 'availableModules': <String>['privacy-policy']},
      ],
    };
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer((_) async => info);
    when(() => client.info('Famtree')).thenAnswer((_) async => info);

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.text('Impressum und Datenschutzerklärung'), findsOneWidget);
    expect(find.text('Datenschutz'), findsNothing);
  });

  testWidgets('shows the app version once PackageInfo resolves', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer((_) async => {'api': 99, 'trees': <dynamic>[]});

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.text('App-Version 1.2.3'), findsOneWidget);
  });

  testWidgets('the password field starts obscured and the eye icon toggles visibility', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer((_) async => {'api': 99, 'trees': <dynamic>[]});

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    final passwordField = find.byType(TextField).at(1);
    expect(tester.widget<TextField>(passwordField).obscureText, isTrue);

    await tester.tap(find.byIcon(Icons.visibility_outlined));
    await tester.pump();

    expect(tester.widget<TextField>(passwordField).obscureText, isFalse);
    expect(find.byIcon(Icons.visibility_off_outlined), findsOneWidget);
  });

  testWidgets('submitting wrong credentials shows the error and re-enables the button', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer((_) async => {'api': 99, 'trees': <dynamic>[]});
    when(() => client.login(username: 'alice', password: 'wrong')).thenAnswer((_) async => false);

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).at(0), 'alice');
    await tester.enterText(find.byType(TextField).at(1), 'wrong');
    await tester.tap(find.text('Anmelden'));
    await tester.pumpAndSettle();

    expect(find.text('Benutzername oder Passwort ist falsch.'), findsOneWidget);
    final button = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(button.onPressed, isNotNull);
  });

  testWidgets('the username and password fields are present and hold exactly what was typed into them', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer((_) async => {'api': 99, 'trees': <dynamic>[]});

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsNWidgets(2));
    final usernameField = find.byType(TextField).at(0);
    final passwordField = find.byType(TextField).at(1);

    await tester.enterText(usernameField, 'bob');
    await tester.enterText(passwordField, 'hunter2');

    expect(tester.widget<TextField>(usernameField).controller!.text, 'bob');
    expect(tester.widget<TextField>(passwordField).controller!.text, 'hunter2');
  });

  testWidgets('the username is trimmed before being sent to login()', (tester) async {
    // Only the Info after login() needs a 'user' object - before it, the
    // screen and its providers (tree title, modules, legal links) ask too.
    var isLoginCalled = false;
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer((_) async {
      if (!isLoginCalled) return {'api': 99, 'trees': <dynamic>[]};
      return {
        'trees': <dynamic>[],
        'user': {'loggedIn': true, 'userName': 'alice', 'realName': 'Alice A.'},
      };
    });
    when(() => client.login(username: 'alice', password: 'secret')).thenAnswer((_) async {
      isLoginCalled = true;
      return true;
    });
    when(() => client.sessionCookie).thenReturn('wtcookie=abc');

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).at(0), '  alice  ');
    await tester.enterText(find.byType(TextField).at(1), 'secret');
    await tester.tap(find.text('Anmelden'));
    await tester.pumpAndSettle();

    verify(() => client.login(username: 'alice', password: 'secret')).called(1);
  });

  testWidgets('warns when the server\'s api4webtrees is older than the app supports', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer(
      (_) async => {'api': minApiLevel - 1, 'trees': <dynamic>[]},
    );

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.textContaining('zu alt', findRichText: true), findsOneWidget);
  });

  testWidgets('without in-app registration, "Registrieren" stays (browser) but doesn\'t open RegisterScreen', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer(
      (_) async => {
        'api': minApiLevel,
        'trees': <dynamic>[],
        'loginForm': {'welcomeMessage': '', 'isSelfRegistrationAllowed': true, 'registrationTerms': null},
      },
    );

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.text('Registrieren'), findsOneWidget);
    // url_launcher has no platform implementation in tests; the tap just must not push RegisterScreen.
    await tester.tap(find.text('Registrieren'));
    await tester.pumpAndSettle();
    expect(find.byType(RegisterScreen), findsNothing);
  });

  testWidgets('no "Registrieren" when the site doesn\'t allow self-registration', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer(
      (_) async => {
        'api': minApiLevel,
        'trees': <dynamic>[],
        'loginForm': {
          'welcomeMessage': '',
          'isSelfRegistrationAllowed': false,
          'isInAppRegistrationSupported': true,
          'registrationTerms': null,
        },
      },
    );

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    expect(find.text('Registrieren'), findsNothing);
  });

  testWidgets('"Registrieren" opens RegisterScreen in the app, not an external browser', (tester) async {
    when(() => client.info('Famtree', lang: any(named: 'lang'))).thenAnswer(
      (_) async => {
        'api': minApiLevel,
        'trees': <dynamic>[],
        'loginForm': {
          'welcomeMessage': '',
          'isSelfRegistrationAllowed': true,
          'isInAppRegistrationSupported': true,
          'registrationTerms': null,
        },
      },
    );

    await pumpScreen(tester);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Registrieren'));
    await tester.pumpAndSettle();

    expect(find.byType(RegisterScreen), findsOneWidget);
  });
}
