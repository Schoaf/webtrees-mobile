import 'dart:io' show Platform;
import 'dart:ui' show PlatformDispatcher;

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/webtrees_client.dart';
import '../l10n/app_localizations.dart';
import '../repositories/quick_note_store.dart';
import '../services/biometric_auth_service.dart';
import 'language.dart';
import '../utils/webtrees_url.dart';
import '../services/diagnostic_log.dart';
import '../services/push_service.dart';

const _secureStorage = FlutterSecureStorage();

/// The real, migrated webtrees instance. This is the app's default target.
const productionServerUrl = 'https://stammbaum.familiescharf.at';
const productionTreeName = 'Famtree';

/// The local dev webtrees instance, only reachable from this machine.
///
/// The Android emulator can't reach the host's `localhost` directly — its
/// special alias `10.0.2.2` routes to the host instead. The iOS simulator
/// can use `localhost` as-is. This only matters for the dev server; the
/// production URL above is a real public host, reachable identically from
/// both.
String get devServerUrl =>
    Platform.isAndroid ? 'http://10.0.2.2:8080/' : 'http://localhost:8080/';
const devTreeName = 'devtree';

/// Secure-storage keys for the currently active server/tree - written
/// whenever a "Verbinden" link pairs the app to a (possibly different)
/// server, or "Stammbaum wechseln" picks a different tree on the same
/// server. Read once at startup, in [loadActiveConnection], before
/// [ServerUrlNotifier]/[TreeNameNotifier] are ever built - Riverpod
/// `Notifier.build()` can't be async, so the persisted value (if any) is
/// resolved ahead of time and injected via `overrideWith` in `main()`
/// rather than loaded lazily from inside the notifier.
const _kServerUrlStorageKey = 'active_server_url';
const _kTreeNameStorageKey = 'active_tree_name';

const _kInstalledMarkerKey = 'installed';

/// iOS keeps Keychain entries (everything in secure storage: session,
/// active server/tree, biometric-lock flag) after the app is deleted, so a
/// reinstall would silently pick up the old login. UserDefaults
/// (shared_preferences) *are* deleted with the app - a missing marker there
/// means a fresh install, so start from a clean secure storage. Called in
/// `main()` before anything reads secure storage.
Future<void> clearSecureStorageAfterReinstall() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_kInstalledMarkerKey) == true) return;
    await _secureStorage.deleteAll().timeout(const Duration(seconds: 3));
    await prefs.setBool(_kInstalledMarkerKey, true);
  } on Exception catch (error, stackTrace) {
    DiagnosticLog.instance.error('app_providers', error, stackTrace);
    // Storage unavailable - nothing to clear, try again next launch.
  }
}

/// The server+tree this device is currently connected to - read in
/// `main()` before `runApp`, see [_kServerUrlStorageKey]. An empty
/// serverUrl means none was chosen yet: the app then starts on the
/// server selection (ServerScreen) instead of the login screen.
Future<({String serverUrl, String treeName})> loadActiveConnection() async {
  try {
    final serverUrl = await _secureStorage.read(key: _kServerUrlStorageKey).timeout(const Duration(seconds: 3));
    final treeName = await _secureStorage.read(key: _kTreeNameStorageKey).timeout(const Duration(seconds: 3));
    return (serverUrl: serverUrl ?? '', treeName: treeName ?? '');
  } on Exception catch (error, stackTrace) {
    DiagnosticLog.instance.error('app_providers', error, stackTrace);
    return (serverUrl: '', treeName: ''); // secure storage unavailable
  }
}

/// The webtrees site to talk to - defaults to production, but a
/// "Verbinden" link can repoint this device at any other webtrees
/// instance running api4webtrees (see connect_deep_link.dart). Persisted
/// via [set] so the choice survives a relaunch; [loadActiveConnection]
/// supplies the initial value via `overrideWith` before this notifier is
/// ever built, so existing installations that never used a connect link
/// see no change in behavior.
class ServerUrlNotifier extends Notifier<String> {
  ServerUrlNotifier({this.initial = productionServerUrl});

  final String initial;

  @override
  String build() => initial;

  Future<void> set(String url) async {
    state = url;
    await _secureStorage.write(key: _kServerUrlStorageKey, value: url);
  }
}

final serverUrlProvider = NotifierProvider<ServerUrlNotifier, String>(
  ServerUrlNotifier.new,
);

/// The active tree on [serverUrlProvider]'s server - a server can host
/// more than one; see TreePickerScreen and "Stammbaum wechseln" in
/// account_screen.dart. Same persistence story as [ServerUrlNotifier].
class TreeNameNotifier extends Notifier<String> {
  TreeNameNotifier({this.initial = productionTreeName});

  final String initial;

  @override
  String build() => initial;

  Future<void> set(String tree) async {
    state = tree;
    await _secureStorage.write(key: _kTreeNameStorageKey, value: tree);
  }
}

final treeNameProvider = NotifierProvider<TreeNameNotifier, String>(
  TreeNameNotifier.new,
);

/// Which bottom-nav tab is showing (kHomeTabIndex ...).
class SelectedTabNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void select(int index) => state = index;
}

final selectedTabProvider = NotifierProvider<SelectedTabNotifier, int>(
  SelectedTabNotifier.new,
);

/// Asks the Search tab to put the cursor into its field, keyboard up -
/// counts up with each request (the Home page's search field).
class SearchFocusRequest extends Notifier<int> {
  @override
  int build() => 0;

  void request() => state++;
}

final searchFocusRequestProvider = NotifierProvider<SearchFocusRequest, int>(SearchFocusRequest.new);

final webtreesClientProvider = Provider<WebtreesClient>((ref) {
  final url = ref.watch(serverUrlProvider);
  String effective(String? picked) =>
      picked ?? resolveAppLocale(PlatformDispatcher.instance.locales).languageCode;
  final client = WebtreesClient(baseUrl: url)..language = effective(ref.read(languageProvider));
  // Listen rather than watch: a new client would lose the session cookie.
  ref.listen(languageProvider, (_, picked) => client.language = effective(picked));
  return client;
});

/// `GET Info` against a server that isn't the active one yet - lets
/// ServerScreen check an entered address (reachable? api4webtrees
/// installed? which trees?) before switching to it. A provider so tests
/// can stub it without a real network.
final serverProbeProvider = Provider<Future<Map<String, dynamic>> Function(String serverUrl)>(
  (ref) => (serverUrl) => WebtreesClient(baseUrl: serverUrl).info(null),
);

/// Whether an address is a webtrees site (see [WebtreesClient.isWebtrees]) -
/// ServerScreen's follow-up check when `Info` fails. Stubbable like
/// [serverProbeProvider].
final webtreesPingProvider = Provider<Future<bool> Function(String serverUrl)>(
  (ref) => (serverUrl) => WebtreesClient(baseUrl: serverUrl).isWebtrees(),
);

/// The oldest api4webtrees the app works with: API level 24 (1.13.0) brought
/// Info `startXref`, which Home and the Stammbaum tab rely on. Newer features
/// are checked one by one (e.g. [registerMinApiLevel] on the login screen)
/// and simply not offered by older servers - only below this level does the
/// app refuse a server. Raise it rarely and on purpose.
const minApiLevel = 24;
const minApiVersionName = '1.13.0';

/// Whether an Info response comes from an api4webtrees older than [minApiLevel].
bool isApiTooOld(Map<String, dynamic> info) => (info['api'] as int? ?? 0) < minApiLevel;

/// webtrees module names, as in api4webtrees' Info `availableModules`.
const privacyPolicyModule = 'privacy-policy';
const contributionRequestModule = '_webtrees-contribution-request_';
const familyHealthModule = '_family-health_';

/// The modules the current user can use in the active tree (Info
/// `trees[].availableModules`, api4webtrees API level 27) - so links and
/// buttons for optional modules (privacy policy, "Um Mithilfe bitten") only
/// show when the module is there. Null while loading, on error, or from a
/// server too old to say; callers then show the feature as before.
final availableModulesProvider = FutureProvider<Set<String>?>((ref) async {
  final client = ref.watch(webtreesClientProvider);
  final tree = ref.watch(treeNameProvider);
  ref.watch(authControllerProvider.select((auth) => auth.loggedIn)); // access depends on the user
  if (tree.isEmpty) return null;
  try {
    final info = await client.info(tree);
    final trees = (info['trees'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>();
    final modules = trees.where((t) => t['name'] == tree).firstOrNull?['availableModules'];
    return modules is List ? modules.whereType<String>().toSet() : null;
  } catch (error, stackTrace) {
    DiagnosticLog.instance.error('app_providers', error, stackTrace);
    return null; // offline etc. - unknown, not "missing" (and no retry loop)
  }
});

/// A legal page of the website's operator (Info `legalLinks`, api4webtrees
/// API level 70): legal notice, privacy policy and the like - whichever
/// module or page provides it.
class LegalLink {
  const LegalLink({required this.types, required this.title, required this.url});

  /// What the page covers: `imprint`, `privacy`, `terms` ... (several possible).
  final List<String> types;
  final String title;
  final Uri url;
}

/// The legal pages from an Info answer; null when the server doesn't say
/// (older api4webtrees) - callers then show the privacy policy as before.
/// Entries without a title or an http(s) address are skipped.
List<LegalLink>? parseLegalLinks(Map<String, dynamic> info) {
  final links = info['legalLinks'];
  if (links is! List) return null;
  final result = <LegalLink>[];
  for (final link in links.whereType<Map<String, dynamic>>()) {
    final title = link['title'];
    final url = Uri.tryParse(link['url'] as String? ?? '');
    if (title is! String || title.isEmpty || url == null || !(url.isScheme('http') || url.isScheme('https'))) {
      continue;
    }
    final types = link['types'];
    result.add(LegalLink(types: types is List ? types.whereType<String>().toList() : const [], title: title, url: url));
  }
  return result;
}

/// The website's legal pages ([parseLegalLinks]), also without signing in.
/// Null while loading, on error, or from a server too old to say.
final legalLinksProvider = FutureProvider<List<LegalLink>?>((ref) async {
  final client = ref.watch(webtreesClientProvider);
  final tree = ref.watch(treeNameProvider);
  ref.watch(authControllerProvider.select((auth) => auth.loggedIn)); // webtrees' privacy policy depends on the user
  try {
    return parseLegalLinks(await client.info(tree.isEmpty ? null : tree));
  } catch (error, stackTrace) {
    DiagnosticLog.instance.error('app_providers', error, stackTrace);
    return null;
  }
});

/// The api4webtrees API level of the server, null while loading or offline.
final apiLevelProvider = FutureProvider<int?>((ref) async {
  final client = ref.watch(webtreesClientProvider);
  final tree = ref.watch(treeNameProvider);
  ref.watch(authControllerProvider.select((auth) => auth.loggedIn));
  if (tree.isEmpty) return null;
  try {
    return (await client.info(tree))['api'] as int?;
  } catch (error, stackTrace) {
    DiagnosticLog.instance.error('app_providers', error, stackTrace);
    return null;
  }
});

/// Marking people on photos: crop per link, who is on a photo (api4webtrees
/// levels 38-40).
const photoMarkingApiLevel = 40;

/// Turning a photo on the server (api4webtrees MediaRotate): a new file, through pending changes.
const photoRotateApiLevel = 69;

/// Writing the parts of a name (GIVN, SURN ...) on their own (api4webtrees 1.29.0, issue #28).
const namePartsApiLevel = 46;

/// Device tokens: stay signed in after the server dropped the session
/// (api4webtrees 1.30.0).
const deviceTokenApiLevel = 47;

/// Whether the server has at least API [level] - unknown counts as no, as
/// these are new routes the server would not answer.
bool isApiAtLeast(WidgetRef ref, int level) => (ref.watch(apiLevelProvider).value ?? 0) >= level;

/// Whether [module] may be offered: false only when the server says it's
/// not available - unknown (still loading, older server) counts as yes.
bool isModuleAvailable(WidgetRef ref, String module) =>
    ref.watch(availableModulesProvider).value?.contains(module) ?? true;

/// The tree's privacy-policy page - the nearest thing to a legal-notice page
/// this site has (see the "Datenschutz" link in the account/login screens'
/// footers). Route format matches webtrees' own module-route convention,
/// same as [WebtreesClient]'s own URL building.
String privacyPolicyUrl(WidgetRef ref) {
  final tree = ref.read(treeNameProvider);
  return webtreesUrl(
    ref.read(serverUrlProvider),
    '/module/privacy-policy/Page/$tree',
    usePrettyUrls: ref.read(webtreesClientProvider).usePrettyUrls,
  ).toString();
}

/// A website URL opened from this device. `mobile=1` makes webtrees show its
/// "theme for mobile devices" (small pages like the privacy policy),
/// `mobile=0` its default theme (the full website) - either way for the rest
/// of that browser session, and overriding webtrees' own phone detection.
/// Only for links the app opens itself - links shared with other people
/// (e.g. the person page link) stay plain, the recipient may be on a desktop.
/// A bare folder URL gets `index.php`: webtrees' redirect from `/` mangles
/// any query string (`/?mobile=1` -> `/?mobile=1/index.php?route=0`).
Uri siteUrl(String url, {required bool mobile}) {
  final uri = Uri.parse(url);
  final hasRoute = uri.queryParameters.containsKey('route') || uri.path.endsWith('index.php');
  final path = hasRoute || uri.path.endsWith('.php')
      ? uri.path
      : '${uri.path.endsWith('/') ? uri.path : '${uri.path}/'}index.php';
  return uri.replace(
    path: path,
    queryParameters: {...uri.queryParameters, 'mobile': mobile ? '1' : '0'},
  );
}

/// The webtrees "forgot password" page. Same route-building convention as
/// [privacyPolicyUrl].
/// webtrees' own "Request a new user account" page - for servers without
/// in-app registration (see LoginScreen).
String registerPageUrl(WidgetRef ref) {
  final tree = ref.read(treeNameProvider);
  return webtreesUrl(
    ref.read(serverUrlProvider),
    '/register/$tree',
    usePrettyUrls: ref.read(webtreesClientProvider).usePrettyUrls,
  ).toString();
}

String passwordRequestUrl(WidgetRef ref) {
  final tree = ref.read(treeNameProvider);
  return webtreesUrl(
    ref.read(serverUrlProvider),
    '/password-request/$tree',
    usePrettyUrls: ref.read(webtreesClientProvider).usePrettyUrls,
  ).toString();
}

final quickNoteStoreProvider = Provider<QuickNoteStore>(
  (ref) => QuickNoteStore(),
);

final biometricAuthProvider = Provider<BiometricAuthService>(
  (ref) => BiometricAuthService(),
);

class AuthState {
  const AuthState({
    this.loggedIn = false,
    this.userName,
    this.realName,
    this.isAdmin = false,
  });

  final bool loggedIn;
  final String? userName;
  final String? realName;

  /// webtrees' real, site-wide Administrator flag (`Auth::isAdmin()`,
  /// already exposed as `user.isAdmin` in the Info response) - used to gate
  /// admin-only UI (e.g. the Stammbaum-Ansicht entry point). UI gate only,
  /// nothing further enforced server-side for this.
  final bool isAdmin;
}

/// Error codes for [AuthController.login]. Kept as codes rather than
/// pre-formatted strings so this state layer doesn't depend on
/// [AppLocalizations] (there's no BuildContext down here) —
/// [AuthErrorL10n.message] below maps a code to display text at the call
/// site, which does have one.
enum AuthError {
  invalidCredentials,
  loginDidNotWork,
  noTrees,
  serverUnreachable,
  insecureConnection,
  loginFailedGeneric,
}

extension AuthErrorL10n on AuthError {
  String message(AppLocalizations l10n) => switch (this) {
    AuthError.invalidCredentials => l10n.authErrorInvalidCredentials,
    AuthError.loginDidNotWork => l10n.authErrorLoginDidNotWork,
    AuthError.noTrees => l10n.serverErrorNoTrees,
    AuthError.serverUnreachable => l10n.authErrorServerUnreachable,
    AuthError.insecureConnection => l10n.authErrorInsecureConnection,
    AuthError.loginFailedGeneric => l10n.authErrorLoginFailedGeneric,
  };
}

/// Error codes for [AuthController.register] — mirrors the `error` codes
/// api4webtrees' `postRegisterAction` returns (see AppPages.php).
enum RegisterError {
  registrationDisabled,
  missingFields,
  weakPassword,
  usernameTaken,
  emailTaken,
  commentsLink,
  rateLimited,
  serverUnreachable,
  insecureConnection,
  registerFailedGeneric,
}

extension RegisterErrorL10n on RegisterError {
  String message(AppLocalizations l10n) => switch (this) {
    RegisterError.registrationDisabled => l10n.registerErrorDisabled,
    RegisterError.missingFields => l10n.registerErrorMissingFields,
    RegisterError.weakPassword => l10n.registerErrorWeakPassword,
    RegisterError.usernameTaken => l10n.registerErrorUsernameTaken,
    RegisterError.emailTaken => l10n.registerErrorEmailTaken,
    RegisterError.commentsLink => l10n.registerErrorCommentsLink,
    RegisterError.rateLimited => l10n.registerErrorRateLimited,
    RegisterError.serverUnreachable => l10n.authErrorServerUnreachable,
    RegisterError.insecureConnection => l10n.authErrorInsecureConnection,
    RegisterError.registerFailedGeneric => l10n.registerErrorGeneric,
  };
}

/// A raw exception message (timeouts, TLS, DNS, ...) is meaningless to
/// someone tapping "Anmelden" (or waiting on a "Verbinden" link to
/// resolve) on their phone — collapse it to one clear message instead of
/// surfacing Dio's internals. Shared by [AuthController.login] and
/// [AuthController.adoptPairedSession].
AuthError _authErrorFromDioException(DioException e) => switch (e.type) {
  DioExceptionType.connectionTimeout ||
  DioExceptionType.sendTimeout ||
  DioExceptionType.receiveTimeout ||
  DioExceptionType.connectionError =>
    AuthError.serverUnreachable,
  DioExceptionType.badCertificate => AuthError.insecureConnection,
  _ => AuthError.loginFailedGeneric,
};

const _kAccountLanguageAdoptedKey = 'account_language_adopted';
const _kDeviceTokenKey = 'wt_device_token';

/// How this device shows on the server's list of connected devices
/// (api4webtrees page "App", up to 32 characters).
String get _deviceName => 'webtrees-mobile (${Platform.isIOS ? 'iOS' : 'Android'})';

class AuthController extends Notifier<AuthState> {
  @override
  AuthState build() => const AuthState();

  Future<AuthError?> login(String username, String password) async {
    final client = ref.read(webtreesClientProvider);
    var tree = ref.read(treeNameProvider);

    try {
      // Establishes session cookie + CSRF token.
      await client.info(tree.isEmpty ? null : tree);
      final ok = await client.login(username: username, password: password);
      DiagnosticLog.instance.info('Login: accepted=$ok, pretty URLs=${client.usePrettyUrls}');
      if (!ok) {
        return AuthError.invalidCredentials;
      }

      final info = await client.info(tree.isEmpty ? null : tree);
      final user = info['user'] as Map<String, dynamic>;
      DiagnosticLog.instance.info('Login: signed in afterwards=${user['loggedIn']}');
      if (user['loggedIn'] != true) {
        // With pretty URLs webtrees answers a wrong password with a redirect
        // too, so only Info can tell - and then a wrong password is by far
        // the likeliest reason.
        return client.usePrettyUrls ? AuthError.invalidCredentials : AuthError.loginDidNotWork;
      }

      // No tree known yet (e.g. a site whose trees only signed-in users see,
      // so choosing the server found none): take the first one the account
      // can see now.
      if (tree.isEmpty) {
        final trees = (info['trees'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>();
        if (trees.isEmpty) return AuthError.noTrees;
        tree = trees.first['name'] as String;
        await ref.read(treeNameProvider.notifier).set(tree);
      }

      await _saveSession(client);
      await _adoptAccountLanguage(user);
      await _rememberDevice(client, info);
      state = AuthState(
        loggedIn: true,
        userName: user['userName'] as String?,
        realName: user['realName'] as String?,
        isAdmin: user['isAdmin'] as bool? ?? false,
      );
      return null;
    } on DioException catch (e, stackTrace) {
      DiagnosticLog.instance.error('app_providers', e, stackTrace);
      return _authErrorFromDioException(e);
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
      // Also TypeErrors - e.g. an HTML error page where JSON was expected.
      return AuthError.loginFailedGeneric;
    }
  }

  /// Completes a "Verbinden" pairing (see connect_deep_link.dart): the
  /// server has already authenticated this device via a one-time code
  /// (`WebtreesClient.pair`, called on `ref.read(webtreesClientProvider)`
  /// beforehand so it's talking to the *new* server/session already) - no
  /// password involved, unlike [login]. This just confirms the resulting
  /// session actually is logged in, then saves it the same way [login]
  /// does.
  Future<AuthError?> adoptPairedSession(String tree) async {
    final client = ref.read(webtreesClientProvider);

    try {
      final info = await client.info(tree);
      final user = info['user'] as Map<String, dynamic>;
      if (user['loggedIn'] != true) {
        return AuthError.loginDidNotWork;
      }

      await _saveSession(client);
      await _adoptAccountLanguage(user);
      await _rememberDevice(client, info);
      state = AuthState(
        loggedIn: true,
        userName: user['userName'] as String?,
        realName: user['realName'] as String?,
        isAdmin: user['isAdmin'] as bool? ?? false,
      );
      return null;
    } on DioException catch (e, stackTrace) {
      DiagnosticLog.instance.error('app_providers', e, stackTrace);
      return _authErrorFromDioException(e);
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
      return AuthError.loginFailedGeneric;
    }
  }

  /// Requests a new account. Unlike [login], success doesn't log the user
  /// in — the account still needs an email confirmation and an
  /// administrator's approval, same as webtrees' own web registration form.
  Future<RegisterError?> register({
    required String username,
    required String email,
    required String realName,
    required String password,
    required String comments,
  }) async {
    final client = ref.read(webtreesClientProvider);
    final tree = ref.read(treeNameProvider);

    try {
      await client.info(tree); // establishes session cookie + CSRF token
      final result = await client.register(
        tree,
        username: username,
        email: email,
        realName: realName,
        password: password,
        comments: comments,
      );
      if (result['ok'] == true) return null;
      return switch (result['error']) {
        'registration-disabled' => RegisterError.registrationDisabled,
        'missing-fields' => RegisterError.missingFields,
        'weak-password' => RegisterError.weakPassword,
        'username-taken' => RegisterError.usernameTaken,
        'email-taken' => RegisterError.emailTaken,
        'comments-link' => RegisterError.commentsLink,
        'rate-limited' => RegisterError.rateLimited,
        _ => RegisterError.registerFailedGeneric,
      };
    } on DioException catch (e, stackTrace) {
      DiagnosticLog.instance.error('app_providers', e, stackTrace);
      return switch (e.type) {
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout ||
        DioExceptionType.connectionError =>
          RegisterError.serverUnreachable,
        DioExceptionType.badCertificate => RegisterError.insecureConnection,
        _ => RegisterError.registerFailedGeneric,
      };
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
      return RegisterError.registerFailedGeneric;
    }
  }

  /// The first sign-in on this device starts the app in the language the
  /// account chose in webtrees (#30) - if the app has it, and the person
  /// hasn't picked one in the app. Only once: afterwards the app's own
  /// setting or the device language applies as usual.
  Future<void> _adoptAccountLanguage(Map<String, dynamic> user) async {
    final language = (user['language'] as String? ?? '').split(RegExp('[-_]')).first.toLowerCase();
    if (!appLanguages.containsKey(language)) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_kAccountLanguageAdoptedKey) ?? false) return;
      await prefs.setBool(_kAccountLanguageAdoptedKey, true);
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
      return; // Storage unavailable - better no language than one each sign-in.
    }
    // The device's own language stays "like the device", not a fixed pick.
    final deviceLanguage = resolveAppLocale(PlatformDispatcher.instance.locales).languageCode;
    if (ref.read(languageProvider) != null || language == deviceLanguage) return;
    await ref.read(languageProvider.notifier).set(language);
  }

  Future<void> _saveSession(WebtreesClient client) async {
    final cookie = client.sessionCookie;
    if (cookie != null) {
      await _secureStorage.write(key: 'wt_session_cookie', value: cookie);
    }
  }

  Future<void> logout() async {
    // While the session still exists: the site stops sending to this device.
    await PushService.instance.switchOff(ref.read(webtreesClientProvider));
    await forgetDevice();
    ref.read(webtreesClientProvider).clearSession();
    await _secureStorage.delete(key: 'wt_session_cookie');
    state = const AuthState();
  }

  /// With the biometric lock on, the device gets a token from the server
  /// (api4webtrees [deviceTokenApiLevel]) to sign in again once the
  /// server has dropped the session - the lock screen still guards it.
  /// Never fails a sign-in: without a token the login screen comes back.
  Future<void> _rememberDevice(WebtreesClient client, Map<String, dynamic> info) async {
    try {
      if ((info['api'] as int? ?? 0) < deviceTokenApiLevel) return;
      if (!await ref.read(biometricAuthProvider).isEnabled()) return;
      if (await _secureStorage.read(key: _kDeviceTokenKey) != null) return;
      final result = await client.issueDeviceToken(_deviceName);
      final token = result['deviceToken'];
      DiagnosticLog.instance.info('Device token: issued=${token is String}');
      if (token is String) await _secureStorage.write(key: _kDeviceTokenKey, value: token);
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
    }
  }

  /// For switching the biometric lock on while signed in.
  Future<void> rememberDevice() async {
    final client = ref.read(webtreesClientProvider);
    try {
      await _rememberDevice(client, await client.info(ref.read(treeNameProvider)));
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
    }
  }

  /// Disconnects this device on the server and drops its token - on
  /// signing out and on switching the biometric lock off.
  Future<void> forgetDevice() async {
    final token = await _readDeviceToken();
    if (token == null) return;
    await _secureStorage.delete(key: _kDeviceTokenKey);
    try {
      await ref.read(webtreesClientProvider).deleteDeviceToken(token);
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
    }
  }

  Future<String?> _readDeviceToken() async {
    try {
      return await _secureStorage.read(key: _kDeviceTokenKey);
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
      return null;
    }
  }

  /// Signs in with the device token after the server dropped the session.
  /// Every answer but `device-busy` (tried once more) that isn't a sign-in
  /// means the token is gone: drop it, the login screen asks for the
  /// password.
  Future<bool> _signInWithDeviceToken(WebtreesClient client, String token, String tree) async {
    var result = await client.signInWithDeviceToken(token);
    if (result['error'] == 'device-busy') {
      await Future<void>.delayed(const Duration(seconds: 1));
      result = await client.signInWithDeviceToken(token);
    }
    final next = result['deviceToken'];
    DiagnosticLog.instance.info('Session restore: device token ok=${result['ok']} error=${result['error']}');
    if (result['ok'] != true || next is! String) {
      if (result['error'] != 'device-busy') await _secureStorage.delete(key: _kDeviceTokenKey);
      return false;
    }
    await _secureStorage.write(key: _kDeviceTokenKey, value: next);

    final info = await client.info(tree);
    final user = info['user'] as Map<String, dynamic>;
    if (user['loggedIn'] != true) return false;
    await _saveSession(client);
    state = AuthState(
      loggedIn: true,
      userName: user['userName'] as String?,
      realName: user['realName'] as String?,
      isAdmin: user['isAdmin'] as bool? ?? false,
    );
    return true;
  }

  /// Try to resume a session saved from a previous launch.
  Future<void> tryRestoreSession() async {
    final String? cookie;
    try {
      cookie = await _secureStorage
          .read(key: 'wt_session_cookie')
          .timeout(const Duration(seconds: 3));
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
      return; // secure storage unavailable — fall back to the login screen
    }
    final deviceToken = await _readDeviceToken();
    DiagnosticLog.instance.info('Session restore: saved session=${cookie != null}, device token=${deviceToken != null}');
    if (cookie == null && deviceToken == null) return;

    final client = ref.read(webtreesClientProvider);
    if (cookie != null) client.restoreSession(cookie: cookie);

    final tree = ref.read(treeNameProvider);
    try {
      final info = await client.info(tree);
      final user = info['user'] as Map<String, dynamic>;
      DiagnosticLog.instance.info('Session restore: still signed in=${user['loggedIn']}');
      if (user['loggedIn'] == true) {
        state = AuthState(
          loggedIn: true,
          userName: user['userName'] as String?,
          realName: user['realName'] as String?,
          isAdmin: user['isAdmin'] as bool? ?? false,
        );
        return;
      }
      // Info just set up a guest session with a CSRF token for this POST.
      if (deviceToken != null && await _signInWithDeviceToken(client, deviceToken, tree)) return;
      if (cookie != null) {
        client.clearSession();
        await _secureStorage.delete(key: 'wt_session_cookie');
      }
    } on Exception catch (error, stackTrace) {
      DiagnosticLog.instance.error('app_providers', error, stackTrace);
      // Server unreachable — leave state logged-out; user can retry.
    }
  }
}

final authControllerProvider = NotifierProvider<AuthController, AuthState>(
  AuthController.new,
);
