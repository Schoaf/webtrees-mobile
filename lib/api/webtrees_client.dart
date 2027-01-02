import 'dart:io' show Platform;

import 'package:dio/dio.dart';

import '../services/diagnostic_log.dart';
import '../utils/open_deep_link.dart';
import '../utils/webtrees_url.dart';

/// [RequestOptions.extra] key marking a request as already having gone
/// through one stale-connection retry - see the `onError` interceptor
/// below.
const _kRetriedKey = 'webtreesClient.retriedStaleConnection';

/// [RequestOptions.extra] key holding when a request started, for the
/// diagnostic log.
const _kStartedKey = 'webtreesClient.started';

Duration? _durationOf(RequestOptions options) => switch (options.extra[_kStartedKey]) {
  final DateTime started => DateTime.now().difference(started),
  _ => null,
};

/// Route name of the family-health module (folder `family-health`).
const familyHealthModuleSlug = '_family-health_';

/// Route name of the push module (folder `webtrees-mobile-push`).
const pushModuleSlug = '_webtrees-mobile-push_';

/// Talks to a webtrees instance's `api4webtrees` module.
///
/// webtrees uses session-cookie auth (`GET Info` for a CSRF token, `POST
/// /login`, then `X-CSRF-TOKEN` on writes). We manage the session cookie
/// manually instead of using a standard RFC 6265 cookie jar: webtrees emits
/// `Set-Cookie` with `path=//` for any site installed at its domain root
/// (see fisharebest/webtrees Session.php — path is built as `$path . '/'`
/// where `$path` is already `/`). Strict cookie jars refuse to resend a
/// cookie whose path doesn't prefix-match the request path, so `//` silently
/// breaks the session. Until that's fixed upstream, every real-world
/// instance can hit this, so we just track the raw cookies ourselves - all
/// of them by name: a hoster may add its own (load balancer, bot
/// protection), and keeping only one of them loses the webtrees session.
class WebtreesClient {
  WebtreesClient({required String baseUrl})
    : _baseUrl = baseUrl.endsWith('/') ? baseUrl : '$baseUrl/',
      _dio = Dio(
        BaseOptions(
          baseUrl: baseUrl.endsWith('/') ? baseUrl : '$baseUrl/',
          // The only redirect we ever get is login's 302, and it redirects
          // to the *server's* base_url — unreachable from behind a NAT
          // alias like the Android emulator's 10.0.2.2. We only care about
          // the status code, never the redirect target, so don't follow it.
          followRedirects: false,
          validateStatus: (status) => status != null && status < 500,
          // Without these, a request the server accepts but never actually
          // answers (a stuck PHP-FPM worker, a proxy silently holding the
          // connection open, ...) hangs forever - no exception, no timeout,
          // just an infinite loading spinner with no way out. A generous
          // but finite bound turns that into a real, catchable, user-
          // visible error instead. Generous because postMedia() uploads a
          // photo over what might be a slow mobile connection.
          connectTimeout: const Duration(seconds: 10),
          sendTimeout: const Duration(seconds: 25),
          receiveTimeout: const Duration(seconds: 25),
        ),
      ) {
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          options.extra[_kStartedKey] = DateTime.now();
          final cookie = sessionCookie;
          if (cookie != null) {
            options.headers['Cookie'] = cookie;
          }
          // api4webtrees answers labels and values (fact names, "Female",
          // dates ...) in this language - the app's, not the server's.
          if (language != null && !options.uri.queryParameters.containsKey('lang')) {
            options.queryParameters = {...options.queryParameters, 'lang': language};
          }
          if (_csrfToken != null) {
            options.headers['X-CSRF-TOKEN'] = _csrfToken;
          }
          handler.next(options);
        },
        onResponse: (response, handler) {
          DiagnosticLog.instance.request(
            response.requestOptions,
            response: response,
            duration: _durationOf(response.requestOptions),
          );
          _captureCookie(response);
          handler.next(response);
        },
        onError: (error, handler) async {
          DiagnosticLog.instance.request(
            error.requestOptions,
            response: error.response,
            error: error,
            duration: _durationOf(error.requestOptions),
          );
          if (error.response != null) {
            _captureCookie(error.response!);
          }
          // "Connection closed before full header was received": the OS's
          // HTTP stack reused a pooled keep-alive socket that the server (or
          // an intermediate proxy on shared hosting, whose own keep-alive
          // timeout is often much shorter than the client's) had already
          // silently closed - fails immediately, not after a real timeout,
          // and isn't reproducible on demand, matching exactly what this
          // looks like from the outside. Retrying once on a fresh
          // connection is the standard fix; only ever for GET, since that's
          // always safe to repeat.
          //
          // _dio.fetch() below re-enters this very interceptor, so without
          // the _kRetriedKey flag a retry that fails the same way would
          // retry itself again (and again) instead of stopping at one.
          final alreadyRetried = error.requestOptions.extra[_kRetriedKey] == true;
          if (!alreadyRetried && error.requestOptions.method == 'GET' && _isStaleConnectionError(error)) {
            try {
              final retryOptions = error.requestOptions..extra[_kRetriedKey] = true;
              handler.resolve(await _dio.fetch(retryOptions));
              return;
            } on DioException {
              // Retry failed too - fall through and surface the original
              // error below, not the retry's (closer to what actually went
              // wrong first).
            }
          }
          handler.next(error);
        },
      ),
    );
  }

  static bool _isStaleConnectionError(DioException error) =>
      error.type == DioExceptionType.connectionError ||
      (error.type == DioExceptionType.unknown && error.error.toString().contains('Connection closed'));

  /// The app's language code ('de', 'en'), sent as `lang` with every
  /// request - set by webtreesClientProvider, null in tests.
  String? language;

  final String _baseUrl;
  final Dio _dio;

  /// Test-only hook: exposes the internal [Dio] instance so tests can swap
  /// in a fake [HttpClientAdapter] and exercise real request-building/
  /// interceptor logic without touching the network. Not used by app code.
  Dio get debugDio => _dio;

  /// Cookie name -> value, in the order the server set them.
  final Map<String, String> _cookies = {};
  String? _csrfToken;
  String? _serverBaseUrl;

  bool get hasSession => _cookies.isNotEmpty;

  void _captureCookie(Response response) {
    for (final header in response.headers['set-cookie'] ?? const <String>[]) {
      // Keep only the "name=value" pair, drop path/domain/flags — we send
      // them back verbatim on every request regardless of path, sidestepping
      // the path=// bug entirely.
      final parts = header.split(';');
      final pair = parts.first.trim();
      final separator = pair.indexOf('=');
      if (separator <= 0) continue;
      final name = pair.substring(0, separator);
      final value = pair.substring(separator + 1);
      final isDeleted = value.isEmpty || value == 'deleted' || parts.skip(1).any(_isExpiredAttribute);
      if (isDeleted) {
        _cookies.remove(name);
      } else {
        _cookies[name] = value;
      }
    }
  }

  static bool _isExpiredAttribute(String attribute) {
    final trimmed = attribute.trim().toLowerCase();
    if (!trimmed.startsWith('max-age=')) return false;
    final maxAge = int.tryParse(trimmed.substring('max-age='.length));
    return maxAge != null && maxAge <= 0;
  }

  /// Restore previously-saved session cookies (e.g. from secure storage) so
  /// the user doesn't have to log in again on every app launch. [cookie] is
  /// a `Cookie` header value: one or more `name=value` pairs joined by `; `.
  void restoreSession({required String cookie, String? csrfToken}) {
    _cookies.clear();
    for (final pair in cookie.split(';')) {
      final trimmed = pair.trim();
      final separator = trimmed.indexOf('=');
      if (separator <= 0) continue;
      _cookies[trimmed.substring(0, separator)] = trimmed.substring(separator + 1);
    }
    _csrfToken = csrfToken;
  }

  /// All cookies as one `Cookie` header value, null without any.
  String? get sessionCookie =>
      _cookies.isEmpty ? null : _cookies.entries.map((cookie) => '${cookie.key}=${cookie.value}').join('; ');

  void clearSession() {
    _cookies.clear();
    _csrfToken = null;
  }

  /// Headers to pass to `Image.network`/`NetworkImage` so photo requests
  /// carry the same session — Flutter's image loader doesn't go through
  /// this client's Dio instance (and its cookie interceptor) on its own.
  Map<String, String> get imageHeaders => {
    'Cookie': ?sessionCookie,
  };

  /// webtrees names every custom module's route `_<folder-name>_`
  /// (ModuleService::customModules) regardless of what the README shows for
  /// readability — `modules_v4/webtrees-contribution-request` really is `_webtrees-contribution-request_`
  /// on the wire, same as `_api4webtrees_` (module renamed upstream from
  /// webtreesand-api to api4webtrees as of v1.7.0; we renamed the deployed
  /// folder to match rather than keep the old name for compatibility).
  /// Whether the site uses webtrees' "pretty URLs" (`{base}/tree/...` instead
  /// of `index.php?route=...`) - learnt from the first Info (a redirect, then
  /// `rewriteUrls`). Website links the app opens use it too.
  bool usePrettyUrls = false;

  static bool _isRedirect(Response<dynamic> response) {
    final status = response.statusCode ?? 0;
    return status >= 300 && status < 400;
  }

  /// The JSON body of an API response. Anything else (e.g. webtrees' HTML
  /// 404 page for a route an older module doesn't have) becomes an
  /// [UnexpectedResponseException] - a normal, catchable Exception, not a
  /// TypeError that would escape `on Exception` handlers and leave a
  /// spinner running forever.
  Map<String, dynamic> _json(Response<dynamic> response) {
    final data = response.data;
    if (data is Map<String, dynamic>) return data;
    throw UnexpectedResponseException(response.statusCode);
  }

  /// Whether [response] redirects to the pretty form of [route] - webtrees'
  /// answer to the index.php form when "pretty URLs" are on (possibly with a
  /// wrong subfolder). Other redirects - to https, to www, or webtrees' 302
  /// to its home page for a tree the visitor can't see - mustn't switch.
  static bool _isRedirectToPrettyForm(Response<dynamic> response, String route) {
    final location = response.headers.value('location');
    if (!_isRedirect(response) || location == null) return false;
    final target = response.requestOptions.uri.resolve(location);
    return !target.queryParameters.containsKey('route') && target.path.endsWith(Uri(path: route).path);
  }

  // Some actions (Pair, reached before any tree is even known) have no
  // tree segment at all in their route - not an empty one. Mirrors the
  // PHP side's own actionUrl($action, tree: null).
  static String _moduleRoute(String action, String? tree, String moduleSlug) =>
      tree == null || tree.isEmpty ? '/module/$moduleSlug/$action' : '/module/$moduleSlug/$action/$tree';

  Uri _moduleUri(
    String action,
    String? tree, [
    Map<String, dynamic>? query,
    String moduleSlug = '_api4webtrees_',
  ]) {
    return webtreesUrl(
      _baseUrl,
      _moduleRoute(action, tree, moduleSlug),
      usePrettyUrls: usePrettyUrls,
      query: {for (final e in (query ?? const {}).entries) e.key: '${e.value}'},
    );
  }

  /// The api4webtrees "App" page for [tree], asking to open this server's
  /// links in this app ("Open links in the app") - opened in the browser,
  /// since the choice is a cookie of the browser.
  Uri openLinksSetupUri(String tree) => _moduleUri('App', tree, {'open-in': openLinksAppId});

  /// Whether this server's module offers opening links in the app: its
  /// "App" page then has the set-up for this app. Older modules show the
  /// page without it. The page offers only apps for the device it sees in
  /// the User-Agent - Dart's own names none, so we name this platform.
  Future<bool> canOpenLinksInApp(String tree) async {
    final response = await _dio.getUri<String>(
      openLinksSetupUri(tree),
      options: Options(
        responseType: ResponseType.plain,
        headers: {'User-Agent': 'webtrees-mobile (${Platform.isIOS ? 'iPhone' : Platform.operatingSystem})'},
      ),
    );
    return (response.data ?? '').contains('name="all" value="always"');
  }

  Uri _shareModuleUri(
    String action,
    String tree, [
    Map<String, dynamic>? query,
  ]) => _moduleUri(action, tree, query, '_webtrees-contribution-request_');

  /// `GET Info` — also the way we discover/refresh the CSRF token and the
  /// server's own idea of its base URL (see [login]). [tree] may be null:
  /// the response covers every tree regardless, and a server the app has
  /// never talked to before (see ServerScreen) has no known tree name yet.
  ///
  /// [lang] (e.g. "de") picks the language of the texts in `login`.
  Future<Map<String, dynamic>> info(String? tree, {String? lang}) async {
    Future<Response<dynamic>> get() => _dio.getUri(_moduleUri('Info', tree, {'lang': ?lang}));
    var response = await get();
    if (usePrettyUrls && !_isRedirect(response) && response.data is! Map<String, dynamic>) {
      // The pretty form may stem from one stray redirect (https, www, a
      // proxy) on a server without pretty URLs - and would stay wrong for
      // good, as only Info's rewriteUrls corrects it. Try index.php again.
      usePrettyUrls = false;
      response = await get();
    }
    if (!usePrettyUrls && _isRedirectToPrettyForm(response, _moduleRoute('Info', tree, '_api4webtrees_'))) {
      // A server with "pretty URLs" redirects the index.php form - ask again
      // in its own form instead of following (its redirect may be wrong).
      usePrettyUrls = true;
      response = await get();
    }
    if (_isRedirect(response) && tree != null && tree.isNotEmpty) {
      // webtrees sends a tree the visitor can't see (members only, the
      // session expired) to its home page. Info covers every tree anyway.
      tree = null;
      response = await get();
    }
    final data = _json(response);
    if (data['rewriteUrls'] is bool) usePrettyUrls = data['rewriteUrls'] as bool;
    final csrf = data['csrf'];
    if (csrf is String) {
      _csrfToken = csrf;
    }
    final baseUrl = data['baseUrl'];
    if (baseUrl is String && baseUrl.isNotEmpty) {
      _serverBaseUrl = baseUrl;
    }
    return data;
  }

  static bool _isPingAnswer(String? body) => const {'OK', 'WARNING', 'ERROR'}.contains(body?.trim());

  /// Whether this address is a webtrees site at all, via webtrees' own
  /// `/ping` route (there since 2.0, answers OK/WARNING/ERROR as plain
  /// text). Lets a failed `Info` tell "api4webtrees missing" apart from
  /// "not webtrees".
  Future<bool> isWebtrees() async {
    try {
      Future<Response<String>> ping() => _dio.getUri<String>(
        webtreesUrl(_baseUrl, '/ping', usePrettyUrls: usePrettyUrls),
        options: Options(responseType: ResponseType.plain),
      );
      var response = await ping();
      if (usePrettyUrls && !_isPingAnswer(response.data)) {
        // As in info(): don't stay stuck on a wrong guess.
        usePrettyUrls = false;
        response = await ping();
      }
      if (!usePrettyUrls && _isRedirectToPrettyForm(response, '/ping')) {
        usePrettyUrls = true;
        response = await ping();
      }
      return _isPingAnswer(response.data);
    } on DioException catch (e, stackTrace) {
      DiagnosticLog.instance.error('webtrees_client', e, stackTrace);
      // ERROR comes as 503, which this client's validateStatus treats as an error.
      return e.response?.data.toString().trim() == 'ERROR';
    }
  }

  /// Logs in with a webtrees username/password. Call [info] first (on this
  /// same client instance) so a CSRF token and session cookie already exist
  /// — webtrees' CheckCsrf middleware rejects the login POST otherwise.
  Future<bool> login({
    required String username,
    required String password,
  }) async {
    // webtrees validates `url` with `str_starts_with($url, $base_url)`,
    // where $base_url is the server's *own* configured base_url — not
    // whatever host/port the client happened to connect through. Those
    // differ whenever there's a NAT alias or proxy in between (e.g. the
    // Android emulator's 10.0.2.2), so send the server's own baseUrl (from
    // Info) rather than our locally-configured one, or the login gets
    // rejected with "The parameter 'url' is invalid" before it even reaches
    // the credential check.
    final loginUrl = _serverBaseUrl ?? _baseUrl;
    final response = await _dio.postUri(
      webtreesUrl(_baseUrl, '/login', usePrettyUrls: usePrettyUrls),
      data: {
        'username': username,
        'password': password,
        'url': loginUrl,
        '_csrf': _csrfToken,
      },
      options: Options(
        contentType: Headers.formUrlEncodedContentType,
        validateStatus: (status) => status != null && status < 500,
      ),
    );
    // Success is a 302 redirect back to the site; failure re-renders the
    // login form (200) with a flash message, or 400 on a bad/missing CSRF.
    return response.statusCode == 302;
  }

  /// Requests a new account (the api4webtrees `Register` action) — same
  /// outcome as webtrees' own web registration form: the account exists
  /// right away but needs both an email confirmation and an administrator's
  /// approval before it can log in. Call [info] first on this same client
  /// instance, same as [login]. The response is `{ok: true}` on success or
  /// `{ok: false, error: <code>}` — see AppPages::postRegisterAction in
  /// api4webtrees for the possible codes.
  Future<Map<String, dynamic>> register(
    String tree, {
    required String username,
    required String email,
    required String realName,
    required String password,
    required String comments,
  }) async {
    final response = await _dio.postUri(
      _moduleUri('Register', tree),
      data: {
        'username': username,
        'email': email,
        'realName': realName,
        'password': password,
        'comments': comments,
      },
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Redeems a one-time "Verbinden" pairing code (see connect_deep_link.dart)
  /// — logs this device in as whichever user the website's "App" page
  /// issued the code to, without a password ever being typed here. Same
  /// precondition as [login]: call [info] on this client first so a CSRF
  /// token exists (the route has no tree segment - the account isn't tied
  /// to one yet at this point, `Info` still needs *some* tree name in its
  /// own URL, any valid one works since its response covers every tree the
  /// account can see regardless of which one was asked for).
  ///
  /// An invalid/expired/already-used code responds 400/403 with
  /// `{ok: false, error: '...'}` (same convention as every other endpoint's
  /// error path in this client - not a thrown [DioException], since this
  /// client's `validateStatus` treats anything under 500 as a normal
  /// response). On success: `{ok: true, tree, user}` - the tree the code
  /// was issued from and the now-logged-in username.
  Future<Map<String, dynamic>> pair(String code) async {
    final response = await _dio.postUri(
      _moduleUri('Pair', null),
      data: {'code': code},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// `POST Device {deviceName}` (api4webtrees level 47, signed in): a
  /// device token, so this device can sign in again without the password
  /// once the server has dropped the session - see [signInWithDeviceToken].
  /// Answer `{ok, deviceToken}` or `{ok: false, error}`.
  Future<Map<String, dynamic>> issueDeviceToken(String deviceName) async {
    final response = await _dio.postUri(
      _moduleUri('Device', null),
      data: {'deviceName': deviceName},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// `POST Device {deviceToken}`: signs this session in as the token's
  /// user. The answer's `deviceToken` replaces the one sent - store it at
  /// once. Errors: `device-invalid`, `device-expired`, `device-revoked`
  /// (the token is gone) and `device-busy` (try again).
  Future<Map<String, dynamic>> signInWithDeviceToken(String token) async {
    final response = await _dio.postUri(
      _moduleUri('Device', null),
      data: {'deviceToken': token},
      options: Options(contentType: Headers.jsonContentType),
    );
    final data = _json(response);
    final csrf = data['csrf'];
    if (csrf is String) _csrfToken = csrf;
    return data;
  }

  /// `POST DeviceDelete {deviceToken}`: disconnects this device on the
  /// server. Always answers `{ok: true}`.
  Future<void> deleteDeviceToken(String token) async {
    await _dio.postUri(
      _moduleUri('DeviceDelete', null),
      data: {'deviceToken': token},
      options: Options(contentType: Headers.jsonContentType),
    );
  }

  Future<Map<String, dynamic>> individuals(
    String tree, {
    String? query,
    int page = 1,
  }) async {
    final response = await _dio.getUri(
      _moduleUri('Individuals', tree, {
        if (query != null && query.isNotEmpty) 'q': query,
        'page': '$page',
      }),
    );
    return _json(response);
  }

  Future<Map<String, dynamic>> individual(String tree, String xref) async {
    final response = await _dio.getUri(
      _moduleUri('Individual', tree, {'xref': xref}),
    );
    return _json(response);
  }

  /// Ancestors with Kekulé numbers (1 = [xref], 2 = father, 3 = mother ...),
  /// [generations] counting [xref] itself (1-12).
  Future<Map<String, dynamic>> pedigree(String tree, String xref, int generations) async {
    final response = await _dio.getUri(_moduleUri('Pedigree', tree, {'xref': xref, 'generations': '$generations'}));
    return _json(response);
  }

  /// Descendants as a nested tree, [generations] counting [xref] itself (1-10).
  Future<Map<String, dynamic>> descendants(String tree, String xref, int generations) async {
    final response = await _dio.getUri(_moduleUri('Descendants', tree, {'xref': xref, 'generations': '$generations'}));
    return _json(response);
  }

  /// Labelled list of fact types the app can offer to add, e.g. for a quick
  /// "pick a fact type" chooser. [type] is `INDI` or `FAM`.
  Future<Map<String, dynamic>> tags(String tree, {String type = 'INDI'}) async {
    final response = await _dio.getUri(
      _moduleUri('Tags', tree, {'type': type}),
    );
    return _json(response);
  }

  /// Sets the logged-in user's own Startperson for [tree] (api4webtrees
  /// `StartPerson`, 1.13.0+); an empty [xref] removes it. Which person the
  /// account is *linked* to stays an admin-only setting in webtrees.
  Future<Map<String, dynamic>> setStartPerson(String tree, String xref) async {
    final response = await _dio.postUri(
      _moduleUri('StartPerson', tree),
      data: {'xref': xref},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Changes the logged-in user's display name (api4webtrees `MyAccount`).
  Future<Map<String, dynamic>> updateRealName(String realName) async {
    final response = await _dio.postUri(
      _moduleUri('MyAccount', null),
      data: {'realName': realName},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Adds or edits a single fact. Omit [factId] to add a new fact.
  Future<Map<String, dynamic>> postFact(
    String tree,
    String xref, {
    String? factId,
    required String tag,
    String? value,
    String? date,
    String? place,
    Map<String, String>? nameParts,
  }) async {
    final response = await _dio.postUri(
      _moduleUri('Fact', tree, {'xref': xref}),
      data: {
        'factId': ?factId,
        'tag': tag,
        'value': ?value,
        'date': ?date,
        'place': ?place,
        // Only the parts that changed: one not sent stays on the server as it is (api4webtrees 46).
        if (nameParts != null && nameParts.isNotEmpty) 'nameParts': nameParts,
      },
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Uploads a photo and links it to [xref] - as its last media link, see
  /// [postPrimaryMedia]. [note] becomes a note at the media object, [type]
  /// its kind (`photo`, `document` ...; default `photo`).
  Future<Map<String, dynamic>> postMedia(
    String tree,
    String xref, {
    required List<int> bytes,
    required String filename,
    String? title,
    String? note,
    String? type,
  }) async {
    final form = FormData.fromMap({
      'title': ?title,
      'note': ?note,
      'type': ?type,
      'file': MultipartFile.fromBytes(bytes, filename: filename),
    });
    final response = await _dio.postUri(
      _moduleUri('Media', tree, {'xref': xref}),
      data: form,
    );
    return _json(response);
  }

  /// Makes the already linked [media] the main photo of [xref] (webtrees
  /// shows the first linked image).
  Future<Map<String, dynamic>> postPrimaryMedia(String tree, String xref, {required String media}) async {
    final response = await _dio.postUri(
      _moduleUri('PrimaryMedia', tree, {'xref': xref}),
      data: {'media': media},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Turns the image of [media] clockwise by [quarterTurns] × 90° on the
  /// server; the crops of all links to it turn along (api4webtrees
  /// MediaRotate).
  Future<Map<String, dynamic>> postMediaRotate(String tree, String media, {required int quarterTurns}) async {
    final response = await _dio.postUri(
      _moduleUri('MediaRotate', tree, {'xref': media}),
      data: {'quarterTurns': quarterTurns},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// One media object with its files and everyone linked to it, each with
  /// the crop of their link (api4webtrees level 40).
  Future<Map<String, dynamic>> mediaObject(String tree, String xref) async {
    final response = await _dio.getUri(_moduleUri('MediaObject', tree, {'xref': xref}));
    return _json(response);
  }

  /// Sets the crop of the link from [xref] to [media] - the part of the photo
  /// that shows them - linking it first if needed; null removes it
  /// (api4webtrees level 38).
  Future<Map<String, dynamic>> postMediaCrop(
    String tree,
    String xref, {
    required String media,
    required Map<String, int>? crop,
  }) async {
    final response = await _dio.postUri(
      _moduleUri('MediaCrop', tree, {'xref': xref}),
      data: {'media': media, 'crop': crop},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Removes the link from [xref] to [media]; the media object and its file
  /// stay on the server.
  Future<Map<String, dynamic>> postUnlinkMedia(String tree, String xref, {required String media}) async {
    final response = await _dio.postUri(
      _moduleUri('UnlinkMedia', tree, {'xref': xref}),
      data: {'media': media},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Creates a new individual, optionally linked to [relativeTo] as their
  /// child, spouse, father or mother. `relation: 'none'` (the default)
  /// creates an unlinked individual.
  Future<Map<String, dynamic>> postAddIndividual(
    String tree, {
    String relation = 'none',
    String? relativeTo,
    String? family,
    required String given,
    required String surname,
    String sex = 'U',
    String? birthDate,
    String? birthPlace,
    bool dead = false,
    String? deathDate,
    String? deathPlace,
    String? marriageDate,
    String? marriagePlace,
  }) async {
    final response = await _dio.postUri(
      _moduleUri('AddIndividual', tree),
      data: {
        'relation': relation,
        'relativeTo': ?relativeTo,
        'family': ?family,
        'given': given,
        'surname': surname,
        'sex': sex,
        'birthDate': ?birthDate,
        'birthPlace': ?birthPlace,
        'dead': dead,
        'deathDate': ?deathDate,
        'deathPlace': ?deathPlace,
        'marriageDate': ?marriageDate,
        'marriagePlace': ?marriagePlace,
      },
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Upcoming birthdays/anniversaries within [days] days, soonest first.
  Future<Map<String, dynamic>> anniversaries(
    String tree, {
    int days = 14,
  }) async {
    final response = await _dio.getUri(
      _moduleUri('Anniversaries', tree, {'days': '$days'}),
    );
    return _json(response);
  }

  /// Place-name suggestions from the tree's own places, up to 20 — the
  /// `api4webtrees` module's own endpoint (API level 8+), not webtrees
  /// core's `/autocomplete/place` route. That route isn't a documented,
  /// stable API and the module's README warns it can change with webtrees
  /// 2.3; `Places` is versioned and meant for exactly this. Requires editor
  /// rights on [tree].
  Future<List<String>> placeAutocomplete(String tree, String query) async {
    final response = await _dio.getUri(
      _moduleUri('Places', tree, {'q': query}),
    );
    final data = _json(response)['data'];
    if (data is! List) return [];
    return data.whereType<String>().toList();
  }

  // --- family-health: illnesses in the family (separate, optional module) ---

  /// The family history from the family-health module: `{subjects: [{xref, name}], xref, earlyAge,
  /// illnesses: [{xref, name, relationship, degree, illness, category, icd, date, dateText, age, isEarly}]}`
  /// for [xref] - the account's own individual (default) or one of its children under 18.
  Future<Map<String, dynamic>> familyHistory(String tree, {String? xref}) async {
    final response = await _dio.getUri(_moduleUri('FamilyHistory', tree, {'xref': ?xref}, familyHealthModuleSlug));
    return _json(response);
  }

  /// Every illness the account may see (family-health `Illnesses`): `{illnesses: [{xref, name, illness, category,
  /// date, degree}]}` - for the tree view.
  Future<Map<String, dynamic>> familyHealthIllnesses(String tree) async {
    final response = await _dio.getUri(_moduleUri('Illnesses', tree, null, familyHealthModuleSlug));
    return _json(response);
  }

  /// Records an illness of [xref] (family-health `Illness`, editors only): the module writes the fact itself -
  /// confidential, through pending changes - and adds a new name with [category] to its catalog.
  /// `{ok: true}`, or `{ok: false, error}` with the reason in the user's language.
  Future<Map<String, dynamic>> postFamilyHealthIllness(
    String tree,
    String xref, {
    required String illness,
    String? date,
    String? category,
  }) async {
    final response = await _dio.postUri(
      _moduleUri('Illness', tree, null, familyHealthModuleSlug),
      data: {'xref': xref, 'illness': illness, 'date': ?date, 'category': ?category},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// The illnesses of [xref] for their page (family-health `PersonIllnesses`): `{illnesses: [{id, illness, category,
  /// icd, date, dateText, isPending}], canEdit}` - empty when the account may not see them.
  Future<Map<String, dynamic>> familyHealthPersonIllnesses(String tree, String xref) async {
    final response = await _dio.getUri(_moduleUri('PersonIllnesses', tree, {'xref': xref}, familyHealthModuleSlug));
    return _json(response);
  }

  /// Changes the illness [id] of [xref] (family-health `IllnessUpdate`, editors only). Answers like
  /// [postFamilyHealthIllness].
  Future<Map<String, dynamic>> postFamilyHealthIllnessUpdate(
    String tree,
    String xref, {
    required String id,
    required String illness,
    required String date,
  }) async {
    final response = await _dio.postUri(
      _moduleUri('IllnessUpdate', tree, null, familyHealthModuleSlug),
      data: {'xref': xref, 'id': id, 'illness': illness, 'date': date},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Deletes the illness [id] of [xref] (family-health `IllnessDelete`, editors only). Answers like
  /// [postFamilyHealthIllness].
  Future<Map<String, dynamic>> postFamilyHealthIllnessDelete(String tree, String xref, {required String id}) async {
    final response = await _dio.postUri(
      _moduleUri('IllnessDelete', tree, null, familyHealthModuleSlug),
      data: {'xref': xref, 'id': id},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Who the account decides for in family-health (`Participation`): `{subjects: [{xref, name, isOptedOut}],
  /// canManage, optedOut: [{xref, name}]}` - the own individual and children under 18; optedOut for managers only.
  Future<Map<String, dynamic>> familyHealthParticipation(String tree) async {
    final response = await _dio.getUri(_moduleUri('Participation', tree, null, familyHealthModuleSlug));
    return _json(response);
  }

  /// Takes [xref] out of family health or back in: nobody sees their illnesses while [isOptedOut]. Answers like
  /// [postFamilyHealthIllness].
  Future<Map<String, dynamic>> postFamilyHealthParticipation(String tree, String xref, {required bool isOptedOut}) async {
    final response = await _dio.postUri(
      _moduleUri('Participation', tree, null, familyHealthModuleSlug),
      data: {'xref': xref, 'isOptedOut': isOptedOut},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// The module's categories (`[{id, name}]`, names in the user's language) and its catalog of illnesses.
  Future<Map<String, dynamic>> familyHealthCatalog(String tree) async {
    final response = await _dio.getUri(_moduleUri('Catalog', tree, null, familyHealthModuleSlug));
    return _json(response);
  }

  // --- webtrees-mobile-push: push notifications (separate, optional module) ---

  /// `GET Status`: whether the site can send pushes, the user's devices
  /// (`isThisDevice` for [deviceId]) and the events with their switch.
  /// Throws [UnexpectedResponseException] (404) without the module.
  Future<Map<String, dynamic>> pushStatus(String? deviceId) async {
    final response = await _dio.getUri(_moduleUri('Status', null, {'device_id': ?deviceId}, pushModuleSlug));
    return _json(response);
  }

  /// `POST Register`: how the site reaches this device through the relay.
  Future<Map<String, dynamic>> pushRegister({
    required String deviceId,
    required String deviceSecret,
    required String publicKey,
    required String platform,
    required String name,
  }) async {
    final response = await _dio.postUri(
      _moduleUri('Register', null, null, pushModuleSlug),
      data: {
        'device_id': deviceId,
        'device_secret': deviceSecret,
        'public_key': publicKey,
        'platform': platform,
        'name': name,
      },
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// `POST Unregister`: the site forgets this device.
  Future<Map<String, dynamic>> pushUnregister(String deviceId) async {
    final response = await _dio.postUri(
      _moduleUri('Unregister', null, null, pushModuleSlug),
      data: {'device_id': deviceId},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// `POST Events`: switches single events on or off, e.g. `{'message': false}`.
  Future<Map<String, dynamic>> pushEvents(Map<String, bool> events) async {
    final response = await _dio.postUri(
      _moduleUri('Events', null, null, pushModuleSlug),
      data: {'events': events},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// `POST Test`: a notification to all of the user's devices.
  Future<Map<String, dynamic>> pushTest() async {
    final response = await _dio.postUri(
      _moduleUri('Test', null, null, pushModuleSlug),
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  // --- webtrees-contribution-request: "ask a relative to help" (separate, optional module,
  // not to be confused with the plain-link/text share in person_detail) ---

  /// Snapshots [xref]'s key facts and creates a share request for it.
  /// Returns `{url, expires}`. Requires editor rights on the record.
  Future<Map<String, dynamic>> createShareRequest(
    String tree,
    String xref,
  ) async {
    final response = await _dio.postUri(
      _shareModuleUri('CreateRequest', tree),
      data: {'xref': xref},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// The canonical subject/body for the "please help" email, `body`
  /// containing a `{{PERSONAL_MESSAGE}}` marker to fill in before sending —
  /// for previewing/editing the message before [sendShareRequestEmail].
  Future<Map<String, dynamic>> shareRequestEmailTemplate(
    String tree,
    String token,
  ) async {
    final response = await _dio.getUri(
      _shareModuleUri('RequestEmailTemplate', tree, {'token': token}),
    );
    return _json(response);
  }

  /// Sends the request by email — server-rendered, so [personalMessage] is
  /// the only free text the client contributes; subject/body always come
  /// from the server.
  Future<Map<String, dynamic>> sendShareRequestEmail(
    String tree, {
    required String token,
    required String recipientEmail,
    String? recipientName,
    String personalMessage = '',
  }) async {
    final response = await _dio.postUri(
      _shareModuleUri('SendRequestEmail', tree),
      data: {
        'token': token,
        'recipient_email': recipientEmail,
        'recipient_name': ?recipientName,
        'personal_message': personalMessage,
      },
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// `{unread}` — how many share-request answers are waiting for review.
  Future<int> shareRequestUnreadCount(String tree) async {
    final response = await _dio.getUri(
      _shareModuleUri('RequestNotifications', tree),
    );
    return (_json(response))['unread'] as int? ?? 0;
  }

  /// `{requests: [{id, xref, name, status, respondedAt}, ...]}` — the
  /// creator's own answered/applied share requests, for the native
  /// "Antworten" review screen.
  Future<List<Map<String, dynamic>>> shareRequestList(String tree) async {
    final response = await _dio.getUri(_shareModuleUri('RequestList', tree));
    final data = _json(response);
    return (data['requests'] as List<dynamic>).cast<Map<String, dynamic>>();
  }

  /// `{id, name, applied, compare: {FIELD: {before, after}}, note, photoUrl}`
  /// for one request — the before/after fields a guest changed, ready to
  /// review and selectively accept.
  Future<Map<String, dynamic>> shareRequestDetail(String tree, int id) async {
    // Uri's queryParameters only accepts String/Iterable<String> values - an
    // int here throws "type 'int' is not a subtype of type 'Iterable<...>'"
    // deep inside dart:core, which is exactly what surfaced as "Konnte
    // nicht laden" with no useful detail.
    final response = await _dio.getUri(
      _shareModuleUri('RequestDetail', tree, {'id': '$id'}),
    );
    return _json(response);
  }

  /// Applies exactly the fields/note/photo in [accept] (a `{key: true}` map
  /// for whatever the reviewer ticked) to the tree, under the reviewer's own
  /// session. Returns `{ok, nextId}` — `nextId` is the next request still
  /// waiting for review, or null once none are left.
  ///
  /// [photo]: the reviewer's turn, frame and description of an accepted
  /// photo (photoTurns, photoCrop, photoTitle, photoNote, photoType,
  /// photoIsProfile) - webtrees-contribution-request 0.3+.
  Future<Map<String, dynamic>> shareRequestApply(
    String tree,
    int id,
    Map<String, bool> accept, {
    Map<String, dynamic>? photo,
  }) async {
    final response = await _dio.postUri(
      _shareModuleUri('RequestApply', tree),
      data: {'id': id, 'accept': accept, ...?photo},
      options: Options(contentType: Headers.jsonContentType),
    );
    return _json(response);
  }

  /// Discards a request entirely (the row and any photo files it's
  /// holding) under the reviewer's own session. Same endpoint the web
  /// "Verwerfen" form posts to — it always responds with a redirect, so
  /// (like [login]) success is just the status code, not a JSON body.
  Future<bool> shareRequestDelete(String tree, int id) async {
    final response = await _dio.postUri(
      _shareModuleUri('RequestDelete', tree),
      data: {'id': id},
      options: Options(contentType: Headers.jsonContentType),
    );
    return response.statusCode == 302;
  }
}

/// The server answered, but not with the JSON the API returns - typically
/// an HTML error page because the api4webtrees module lacks the route.
class UnexpectedResponseException implements Exception {
  const UnexpectedResponseException(this.statusCode);

  final int? statusCode;

  @override
  String toString() => 'Unerwartete Antwort vom Server (HTTP ${statusCode ?? '?'})';
}
