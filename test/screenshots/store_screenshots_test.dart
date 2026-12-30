// Store-screenshot generator - NOT a CI test suite.
//
// This renders real app screens (with mocktail-mocked `WebtreesClient` data,
// following the same setUp/pumpWidget pattern as
// test/screens/home_screen_test.dart, search_screen_test.dart and
// person_detail_screen_test.dart) to raw PNGs at the exact pixel dimensions
// the App Store and Play Store expect, for App Store Connect / Play Console
// upload. It is NOT wired into any CI workflow and is not meant to run as
// part of the normal `flutter test` suite - see `_render` below, which skips
// every test here unless explicitly opted in, so this file existing doesn't
// slow down or clutter the real 182-test suite.
//
// Run it explicitly with:
//   flutter test test/screenshots/store_screenshots_test.dart --dart-define=RENDER_SCREENSHOTS=true
//
// Output lands in screenshots/raw/{de,en}/{platform}/*.png (gitignored). Feed
// that into `tool/compose_store_screenshots.py` (stage 2) to get final,
// phone-framed, store-ready images in screenshots/store/{ios,android}/.
//
// Gotcha (why this is written the way it is): `RepaintBoundary.toImage()`
// and `Image.toByteData()` do real, native async work and hang forever if
// awaited under the fake async zone `tester.pump()`/`pumpAndSettle()` use -
// they must run inside `tester.runAsync()`. Everything else (pumping the
// widget tree, letting FutureProviders resolve) uses ordinary fake-async
// pumping exactly like the rest of this test suite; only the final
// image-capture step is wrapped in `runAsync`.
//
// Second gotcha, same root cause: decoding a real `Image.asset` (as
// opposed to the app's hand-painted `CustomPainter` icons, which paint
// synchronously) also does real async I/O and never resolves under fake
// async - the `Image` widget just silently stays unpainted, no error. See
// `_precacheBundledImages`, called after every `pumpAndSettle()` in
// `_renderAndSave`.
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:webtrees_mobile/api/webtrees_client.dart';
import 'package:webtrees_mobile/l10n/app_localizations.dart';
import 'package:webtrees_mobile/repositories/quick_note_store.dart';
import 'package:webtrees_mobile/screens/family_health/family_health_screen.dart';
import 'package:webtrees_mobile/screens/home/home_screen.dart';
import 'package:webtrees_mobile/screens/search/media_viewer_screen.dart';
import 'package:webtrees_mobile/screens/search/person_detail_screen.dart';
import 'package:webtrees_mobile/screens/search/search_screen.dart';
import 'package:webtrees_mobile/screens/tree_view/tree_view_screen.dart';
import 'package:webtrees_mobile/state/app_providers.dart';
import 'package:webtrees_mobile/state/tree_generations.dart';
import 'package:webtrees_mobile/theme/app_theme.dart' show AppColors, appFontFamily, buildAppTheme;
import 'package:webtrees_mobile/widgets/cropped_photo.dart' show networkImageLoaderProvider;

const bool _render = bool.fromEnvironment('RENDER_SCREENSHOTS');

class MockWebtreesClient extends Mock implements WebtreesClient {}

class MockQuickNoteStore extends Mock implements QuickNoteStore {}

/// The tree with its colours by surname switched on, as if set in the profile.
class _SurnameColorsOn extends TreeSurnameColorsNotifier {
  @override
  bool build() => true;
}

/// The photo for the photo screen: President Kennedy and his family at Hyannis Port, 1963,
/// by Cecil W. Stoughton (White House) - public domain, from Wikimedia Commons, cut to the family:
/// https://commons.wikimedia.org/wiki/File:Kennedy_Family_with_Dogs_During_a_Weekend_at_Hyannisport_1963-crop.png
const _photoPath = 'test/screenshots/kennedy_hyannisport_1963.jpg';
const _photoUrl = 'https://example.org/kennedy_hyannisport_1963.jpg';

/// Puts the photo into the image cache under its URL, so `Image.network` shows it without
/// a network - decoding is real async work, see the file-level comment.
Future<ui.Image> _cachePhoto(WidgetTester tester) async {
  final image = (await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(File(_photoPath).readAsBytesSync());
    return (await codec.getNextFrame()).image;
  }))!;
  PaintingBinding.instance.imageCache.putIfAbsent(
    const NetworkImage(_photoUrl, headers: <String, String>{}),
    () => OneFrameImageStreamCompleter(SynchronousFuture(ImageInfo(image: image.clone()))),
  );
  return image;
}

/// One store target: the exact physical pixel size to render at, and the
/// devicePixelRatio used to get there (physicalSize == logicalSize *
/// devicePixelRatio, so the render is pixel-exact, not a resize).
class _Target {
  const _Target(
    this.platformDir,
    this.physicalSize,
    this.devicePixelRatio, {
    this.safeAreaFraction = _kNotchSafeAreaFraction,
  });

  final String platformDir;
  final Size physicalSize;
  final double devicePixelRatio;

  /// Blank top inset reserved for stage 2's frame decoration, as a
  /// fraction of [physicalSize.width] - see [_kNotchSafeAreaFraction].
  /// Phones default to that constant (room for a notch/Dynamic-Island
  /// cutout); tablet targets override this to a much smaller value since
  /// stage 2 draws them with a small camera-dot instead of a notch.
  final double safeAreaFraction;
}

// iOS: 6.3" iPhone display (iPhone 16/17 Pro class). App Store Connect's upload screen
// (2026-10-21) asks for 6.1"/6.3" content and accepts 1179x2556, 2556x1179, 1206x2622
// or 2622x1206 - the old 6.5" 1284x2778 is refused there. Portrait 1206x2622 is
// 402x874 logical points at a 3.0 devicePixelRatio (the real device's ratio).
const _iosTarget = _Target('ios', Size(1206, 2622), 3.0);

// iOS: 6.9" iPhone display (iPhone 16 Pro Max class) - a separate,
// independently-required upload slot from the 6.5" one above, confirmed
// directly against Andreas's App Store Connect: it shows a greyed-out
// auto-scaled preview of the 6.5" set for the 6.7" slot but NOT for 6.9",
// which stayed empty and blocking - so 6.9" needs its own explicit
// screenshots, it isn't auto-derived from 6.5" the way 6.7" apparently is.
// 1320x2868 at a 3.0 devicePixelRatio (matches the real device's ratio) is
// 440x956 logical points.
const _iosTarget69 = _Target('ios-6.9', Size(1320, 2868), 3.0);

// iOS: 13" iPad display (iPad Pro 12.9"/13" class) - also verified against
// App Store Connect's own upload screen: that slot accepts 2064x2752,
// 2752x2064, 2048x2732 or 2732x2048. Landscape 2732x2048 (the
// higher-resolution landscape option) is used rather than portrait so
// this actually exercises PersonDetailScreen's tablet two-column layout,
// the same way the Android tablet targets below do - a portrait iPad
// render would just be a bigger single-column phone layout and wouldn't
// show off the redesign at all. At a 2.0 devicePixelRatio (matches a
// real iPad's ratio) that's 1366x1024 logical points, comfortably past
// `_useTwoColumnLayout`'s thresholds. No notch/Dynamic-Island cutout on
// this device class - see safeAreaFraction below, same treatment as the
// Android tablet targets.
const _ipadTarget = _Target(
  'ios-ipad13',
  Size(2732, 2048),
  2.0,
  safeAreaFraction: 0.025,
);

// Android: Google Play phone screenshots accept a flexible aspect ratio,
// but 1080x2400 is a clean, common, safely-in-range resolution (24-bit,
// no alpha channel needed for the store upload - alpha is flattened away
// in stage 2). Rendered at a 2.0 devicePixelRatio (540x1200 logical
// points) rather than a narrower 360dp profile - the Home screen's
// section headers overflow at a genuine 360-logical-width, an existing
// layout tightness on narrow phones that's out of scope to fix here (this
// file only adds screenshot tooling, no widget changes).
const _androidTarget = _Target('android', Size(1080, 2400), 2.0);

// Play Console's "7-inch tablet" / "10-inch tablet" screenshot slots -
// separate pixel ranges (320-3840 / 1080-7680) from the phone slot.
// Landscape, not portrait (Google Play explicitly supports landscape
// tablet screenshots - see
// support.google.com/googleplay/android-developer/answer/9866151,
// checked 2026-09-24) - these are simply the previous portrait targets'
// own dimensions rotated 90 degrees (same device class, same
// devicePixelRatio), so the logical viewport a real 7"/10" tablet would
// actually present in landscape is what gets exercised here, not an
// arbitrary new aspect ratio. That also happens to comfortably clear
// PersonDetailScreen's own two-column-layout viewport thresholds
// (`_useTwoColumnLayout` in person_detail_screen.dart: width >= 900 and
// shortestSide >= 600 at the logical size these produce, 960x600 and
// 1280x800), which is the whole point of rendering these in landscape -
// a portrait-shaped or narrower render would silently fall back to the
// single-column phone layout and defeat the purpose.
const _tablet7Target = _Target(
  'android-tablet7',
  Size(1920, 1200),
  2.0,
  safeAreaFraction: 0.025,
);
const _tablet10Target = _Target(
  'android-tablet10',
  Size(2560, 1600),
  2.0,
  safeAreaFraction: 0.025,
);

const _targets = [
  _iosTarget,
  _iosTarget69,
  _ipadTarget,
  _androidTarget,
  _tablet7Target,
  _tablet10Target,
];

/// Default (phone) blank top inset reserved on every render, as a fraction
/// of the target's physical width - matches (with headroom) the notch's
/// own footprint in `tool/compose_store_screenshots.py` (SAFE_AREA_FRAC
/// there), so the notch always lands on guaranteed-blank pixels instead of
/// overlapping whatever a given screen happens to draw at the very top.
/// Every one of the four screens here renders its body inside a
/// `SafeArea` (checked: HomeScreen, SearchScreen, PersonDetailScreen,
/// TreeViewScreen all do), so setting `tester.view.padding.top` reliably
/// pushes their content down by this amount, the same way a real notched
/// phone would - this isn't screen-specific, so it can't silently stop
/// working for a screen whose top content happens to sit lower (that's
/// what broke the first version of this: the notch overlapped
/// TreeViewScreen's centered "Stammbaum" title even though it happened to
/// clear HomeScreen's left-aligned one). The tablet targets override this
/// via `_Target.safeAreaFraction` - see there.
const _kNotchSafeAreaFraction = 0.09;

Directory get _rawDir => Directory('screenshots/raw');

/// Store screenshots are made per store language: the app's own texts follow
/// [_lang] (locale), the mocked server data via [_t].
const _languages = ['de', 'en', 'nl'];
var _lang = 'de';
String _t(String de, String en, String nl) => switch (_lang) {
  'en' => en,
  'nl' => nl,
  _ => de,
};

/// Every language x every target size.
final _allTargets = [
  for (final lang in _languages)
    for (final target in _targets) (lang, target),
];

/// `flutter test`'s headless environment has no fonts registered at all,
/// so text renders as solid placeholder boxes ("tofu") unless real glyph
/// data is loaded first - not useful for store screenshots.
///
/// Loads the app's own bundled Roboto (assets/fonts, the family the theme
/// uses) plus the Material icon font every Flutter SDK ships at
/// `$FLUTTER_ROOT/bin/cache/artifacts/material_fonts/`. Fully local and
/// reproducible: no download.
Future<void> _loadRealFonts() async {
  final roboto = FontLoader(appFontFamily);
  for (final file in Directory('assets/fonts').listSync().whereType<File>().where((f) => f.path.endsWith('.ttf'))) {
    roboto.addFont(file.readAsBytes().then((bytes) => ByteData.sublistView(bytes)));
  }
  await roboto.load();

  final root = Platform.environment['FLUTTER_ROOT'];
  if (root == null) {
    // ignore: avoid_print
    print('FLUTTER_ROOT not set - icons in screenshots will be placeholder boxes.');
    return;
  }
  // Every Icon widget paints a glyph from this font under this exact family name.
  final icons = File('$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
  if (icons.existsSync()) {
    final loader = FontLoader('MaterialIcons');
    loader.addFont(icons.readAsBytes().then((bytes) => ByteData.sublistView(bytes)));
    await loader.load();
  }
}

/// `flutter_tester`'s headless environment has no "platform default" font
/// at all (see dart:ui's own doc comment: "When no font family is provided
/// ... the platform default font will be used" - here that default is
/// empty). A `Text` widget still comes out fine because it merges with the
/// ambient `DefaultTextStyle`, which carries the app's theme font - but a
/// bare `RichText` (as `PersonCard` uses for the person name, so it can mix
/// styled spans) supplies its own `TextStyle` with no `fontFamily` at all,
/// bypassing that inheritance, and paints as a solid block instead of
/// glyphs. Not fixable from here without editing `lib/widgets/person_card
/// .dart`, which is out of scope for a screenshot-tooling-only change,
/// so instead this finds any such unstyled `RichText` after the first pump,
/// and overlays a second copy of the same spans with an explicit font
/// family (one of the ones `_loadRealFonts` registered) directly on top,
/// masking the solid block with the row's own background color first.
bool _hasUnresolvableFamily(InlineSpan span) {
  if (span is! TextSpan) return false;
  final style = span.style;
  final bare = style == null || (style.fontFamily == null && (style.fontFamilyFallback?.isEmpty ?? true));
  if (bare) return true;
  return span.children?.any(_hasUnresolvableFamily) ?? false;
}

InlineSpan _patchSpan(InlineSpan span) {
  if (span is! TextSpan) return span;
  final style = span.style;
  final bare = style == null || (style.fontFamily == null && (style.fontFamilyFallback?.isEmpty ?? true));
  return TextSpan(
    text: span.text,
    style: bare ? (style ?? const TextStyle()).copyWith(fontFamily: appFontFamily) : style,
    children: span.children?.map(_patchSpan).toList(),
  );
}

/// Scans the currently-pumped tree for `RichText`s with no resolvable
/// font family and returns a `Positioned` patch for each, in the tree's
/// global coordinate space (valid as long as the widget is re-pumped with
/// the exact same layout, e.g. wrapped one level deeper in a `Stack`).
List<Widget> _collectBareRichTextPatches() {
  final patches = <Widget>[];
  for (final element in find.byType(RichText).evaluate()) {
    final richText = element.widget as RichText;
    if (!_hasUnresolvableFamily(richText.text)) continue;

    final renderObject = element.renderObject;
    if (renderObject is! RenderBox || !renderObject.attached || !renderObject.hasSize) continue;
    final topLeft = renderObject.localToGlobal(Offset.zero);
    final size = renderObject.size;
    if (size.width <= 0 || size.height <= 0) continue;

    // A 1px pad on every side: the original (still-present, underneath)
    // unstyled RichText and this patch are laid out in two separate pump
    // passes, so their rasterized edges can round to different physical
    // pixels at high devicePixelRatio - padding the mask avoids a hairline
    // sliver of the original showing through at the boundary.
    patches.add(
      Positioned(
        left: topLeft.dx - 1,
        top: topLeft.dy - 1,
        width: size.width + 2,
        height: size.height + 2,
        child: Container(
          color: AppColors.surface,
          padding: const EdgeInsets.all(1),
          child: RichText(
            overflow: richText.overflow,
            maxLines: richText.maxLines,
            textAlign: richText.textAlign,
            text: _patchSpan(richText.text),
          ),
        ),
      ),
    );
  }
  return patches;
}

/// Pumps [screen] inside a keyed RepaintBoundary at [target]'s exact pixel
/// size, lets it settle (running [afterPump] too, e.g. to type a search
/// query), then captures and saves a PNG to
/// `screenshots/raw/{platform}/{name}.png`. If any bare `RichText` needs
/// patching (see above), re-pumps once more with the patches overlaid
/// before capturing.
Future<void> _renderAndSave(
  WidgetTester tester, {
  required ProviderContainer container,
  required Widget screen,
  required String name,
  required _Target target,
  Future<void> Function(WidgetTester tester)? afterPump,
}) async {
  // flutter_test paints elevation as a solid black outline instead of a
  // shadow (debugDisableShadows) - real shadows for the store images. Set
  // back before the test ends, which flutter_test checks.
  debugDisableShadows = false;
  tester.view.physicalSize = target.physicalSize;
  tester.view.devicePixelRatio = target.devicePixelRatio;
  // Reserve blank space at the very top for stage 2's notch/camera-dot -
  // see _Target.safeAreaFraction.
  tester.view.padding = FakeViewPadding(top: target.physicalSize.width * target.safeAreaFraction);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPadding);

  Widget buildApp() => UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale(_lang),
      home: screen,
    ),
  );

  var boundaryKey = GlobalKey();
  await tester.pumpWidget(RepaintBoundary(key: boundaryKey, child: buildApp()));
  await tester.pumpAndSettle();
  await _precacheBundledImages(tester, boundaryKey);
  if (afterPump != null) await afterPump(tester);

  final patches = _collectBareRichTextPatches();
  if (patches.isNotEmpty) {
    boundaryKey = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundaryKey,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Stack(children: [Positioned.fill(child: buildApp()), ...patches]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _precacheBundledImages(tester, boundaryKey);
    if (afterPump != null) await afterPump(tester);
  }

  // See the file-level comment: only the actual image capture needs
  // runAsync - the pump/pumpAndSettle above already ran under normal fake
  // async and must NOT be nested inside runAsync.
  await tester.runAsync(() async {
    final boundary = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: target.devicePixelRatio);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();

    final dir = Directory('${_rawDir.path}/$_lang/${target.platformDir}')..createSync(recursive: true);
    final file = File('${dir.path}/$name.png');
    file.writeAsBytesSync(byteData!.buffer.asUint8List(byteData.offsetInBytes, byteData.lengthInBytes));
  });
  debugDisableShadows = true;
}

/// Same gotcha as the image-capture step (see file-level comment): decoding
/// a real `Image.asset` (unlike the app's hand-painted `CustomPainter`
/// icons) does real async I/O via `instantiateImageCodec` and never
/// resolves under fake-async `pump()`/`pumpAndSettle()` - the `Image`
/// widget stays permanently un-painted, silently missing from the
/// screenshot, with no error or warning. Precaching every bundled image
/// under `runAsync` first, then a plain `pump()` to let the now-resolved
/// `ImageStream`s repaint, fixes that without switching the rest of the
/// pumping to real async (which the file-level comment warns against).
Future<void> _precacheBundledImages(WidgetTester tester, GlobalKey boundaryKey) async {
  await tester.runAsync(() async {
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    final context = boundaryKey.currentContext!;
    for (final path in manifest.listAssets()) {
      if (path.startsWith('assets/images/')) {
        await precacheImage(AssetImage(path), context);
      }
    }
  });
  await tester.pump();
}

void main() {
  setUpAll(() async {
    _rawDir.createSync(recursive: true);
    await _loadRealFonts();
  });

  group('store screenshots', () {
    late MockWebtreesClient client;

    setUp(() {
      client = MockWebtreesClient();
      when(() => client.usePrettyUrls).thenReturn(false);
      when(() => client.imageHeaders).thenReturn(<String, String>{});
    });

    testWidgets('HomeScreen', (tester) async {
      final noteStore = MockQuickNoteStore();
      when(() => noteStore.unsynced()).thenAnswer((_) async => <QuickNote>[]);

      when(() => client.info('Famtree')).thenAnswer(
        (_) async => {
          'user': {'realName': 'Elisabeth Bergmann'},
          'trees': [
            {
              'name': 'Famtree',
              'title': _t('Familie Bergmann', 'Bergmann Family', 'Familie Bergmann'),
              'individuals': 187,
              'userXref': 'I1',
              'defaultXref': 'I1',
              'startXref': 'I1',
            },
          ],
        },
      );
      when(() => client.individual('Famtree', 'I1')).thenAnswer(
        (_) async => {
          'person': {
            'xref': 'I1',
            'name': 'Elisabeth Bergmann',
            'sex': 'F',
            'isDead': false,
            'lifespan': '1985-',
          },
        },
      );
      when(() => client.anniversaries('Famtree', days: 7)).thenAnswer(
        (_) async => {
          'data': [
            {
              'tag': 'BIRT',
              'inDays': 2,
              'years': 41,
              'person': {'xref': 'I7', 'name': 'Thomas Bergmann', 'isDead': false},
            },
            {
              'tag': 'BIRT',
              'inDays': 5,
              'years': 8,
              'person': {'xref': 'I8', 'name': 'Mia Bergmann', 'isDead': false},
            },
          ],
        },
      );
      when(() => client.shareRequestUnreadCount('Famtree')).thenAnswer((_) async => 2);

      final container = ProviderContainer(
        overrides: [
          webtreesClientProvider.overrideWithValue(client),
          quickNoteStoreProvider.overrideWithValue(noteStore),
        ],
      );
      addTearDown(container.dispose);

      for (final (lang, target) in _allTargets) {
        _lang = lang;
        await _renderAndSave(
          tester,
          container: container,
          screen: const HomeScreen(),
          name: 'home',
          target: target,
        );
      }
    }, skip: !_render);

    testWidgets('SearchScreen with results', (tester) async {
      when(() => client.individuals('Famtree', query: 'Bergmann')).thenAnswer(
        (_) async => {
          'data': [
            {'xref': 'I1', 'name': 'Elisabeth Bergmann', 'sex': 'F', 'isDead': false},
            {'xref': 'I2', 'name': 'Thomas Bergmann', 'sex': 'M', 'isDead': false},
            {'xref': 'I3', 'name': 'Heinrich Bergmann', 'sex': 'M', 'isDead': true},
            {'xref': 'I4', 'name': 'Mia Bergmann', 'sex': 'F', 'isDead': false},
            {'xref': 'I5', 'name': 'Karolina Bergmann-Weiss', 'sex': 'F', 'isDead': false},
            {'xref': 'I6', 'name': 'Friedrich Bergmann', 'sex': 'M', 'isDead': true},
          ],
        },
      );

      final container = ProviderContainer(overrides: [webtreesClientProvider.overrideWithValue(client)]);
      addTearDown(container.dispose);

      // Type the query so the results (not the empty prompt) are on screen
      // for the screenshot.
      Future<void> typeQuery(WidgetTester tester) async {
        await tester.enterText(find.byType(TextField), 'Bergmann');
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump();
        await tester.pump();
      }

      for (final (lang, target) in _allTargets) {
        _lang = lang;
        await _renderAndSave(
          tester,
          container: container,
          screen: const SearchScreen(),
          name: 'search',
          target: target,
          afterPump: typeQuery,
        );
      }
    }, skip: !_render);

    testWidgets('PersonDetailScreen, filled out', (tester) async {
      Map<String, dynamic> personJson() => {
        'ok': true,
        'person': {
          'xref': 'I1',
          'name': 'Elisabeth Bergmann',
          'sex': 'F',
          'isDead': false,
          'lifespan': '* 1985',
        },
        'facts': [
          {
            'tag': 'BIRT',
            'label': _t('Geburt', 'Birth', 'Geboorte'),
            'value': '',
            'date': {'text': _t('14. März 1985', '14 March 1985', '14 maart 1985'), 'gedcom': '14 MAR 1985'},
            'place': {'short': _t('Graz, Steiermark, Österreich', 'Graz, Styria, Austria', 'Graz, Stiermarken, Oostenrijk')},
          },
          {'tag': 'SEX', 'label': _t('Geschlecht', 'Sex', 'Geslacht'), 'value': _t('Weiblich', 'Female', 'Vrouwelijk')},
          {
            'tag': 'OCCU',
            'label': _t('Beruf', 'Occupation', 'Beroep'),
            'value': _t('Kinderärztin', 'Paediatrician', 'Kinderarts'),
            'date': null,
            'place': null,
          },
          {
            'tag': 'RESI',
            'label': _t('Wohnort', 'Residence', 'Woonplaats'),
            'value': '',
            'date': {'text': _t('seit 2012', 'from 2012', 'sinds 2012'), 'gedcom': ''},
            'place': {'short': _t('Klagenfurt, Kärnten, Österreich', 'Klagenfurt, Carinthia, Austria', 'Klagenfurt, Karinthië, Oostenrijk')},
          },
          {'tag': 'TITL', 'label': _t('Titel', 'Title', 'Titel'), 'value': 'Dr.'},
          {'tag': 'REFN', 'label': _t('Referenz', 'Reference', 'Referentie'), 'value': 'BER-1985-04'},
        ],
        'parentFamilies': [
          {
            'husband': {'xref': 'I2', 'name': 'Friedrich Bergmann', 'sex': 'M', 'isDead': true},
            'wife': {'xref': 'I3', 'name': 'Karolina Bergmann', 'sex': 'F', 'isDead': false},
            'children': [
              {'xref': 'I1', 'name': 'Elisabeth Bergmann', 'sex': 'F', 'isDead': false},
              {'xref': 'I8', 'name': 'Heinrich Bergmann', 'sex': 'M', 'isDead': false},
              {'xref': 'I9', 'name': 'Anna Bergmann', 'sex': 'F', 'isDead': false},
            ],
          },
        ],
        'spouseFamilies': [
          {
            'spouse': {'xref': 'I4', 'name': 'Thomas Wagner', 'sex': 'M', 'isDead': false},
            'children': [
              {'xref': 'I5', 'name': 'Mia Wagner', 'sex': 'F', 'isDead': false},
              {'xref': 'I6', 'name': 'Paul Wagner', 'sex': 'M', 'isDead': false},
              {'xref': 'I7', 'name': 'Lena Wagner', 'sex': 'F', 'isDead': false},
            ],
          },
        ],
        'media': <dynamic>[],
        'canEdit': false,
      };
      when(() => client.individual('Famtree', 'I1')).thenAnswer((_) async => personJson());

      final container = ProviderContainer(overrides: [webtreesClientProvider.overrideWithValue(client)]);
      addTearDown(container.dispose);

      for (final (lang, target) in _allTargets) {
        _lang = lang;
        await _renderAndSave(
          tester,
          container: container,
          screen: const PersonDetailScreen(xref: 'I1'),
          name: 'person_detail',
          target: target,
        );
      }
    }, skip: !_render);

    testWidgets('TreeViewScreen, filled out', (tester) async {
      Map<String, dynamic> individualJson() => {
        'ok': true,
        'person': {
          'xref': 'I1',
          'name': 'Elisabeth Bergmann',
          'sortName': 'Bergmann,Elisabeth',
          'birth': {
            'date': {'year': 1985},
          },
        },
        // The Individual response has no top-level "birth" field of its
        // own (see TreePersonDetail.fromIndividualJson) - the full BIRT
        // fact, with display text/place, lives here instead, same as the
        // real API.
        'facts': [
          {
            'tag': 'BIRT',
            'date': {'text': _t('14. März 1985', '14 March 1985', '14 maart 1985')},
            'place': {'short': 'Graz'},
          },
          {'tag': 'OCCU', 'value': _t('Kinderärztin', 'Paediatrician', 'Kinderarts')},
        ],
        'parentFamilies': [
          {
            'husband': {
              'xref': 'I2',
              'name': 'Friedrich Bergmann',
              'sortName': 'Bergmann,Friedrich',
              'sex': 'M',
              'isDead': true,
              'birth': {'date': {'year': 1952}},
              // Exercises the ancestors (Y) and partner (rings +N) corner
              // badges, which the plain fixture below never triggers -
              // both were invisible to the screenshot pipeline until now.
              'hasParents': true,
              'partnersCount': 2,
            },
            'wife': {
              'xref': 'I3',
              'name': 'Karolina Bergmann',
              'sortName': 'Bergmann,Karolina',
              'sex': 'F',
              'isDead': false,
              'birth': {'date': {'year': 1955}},
            },
            // Every child of the primary parent family, including the
            // active person themself (I1) - siblings are derived by
            // filtering the person's own xref out of this list, same as
            // the real API (no dedicated "siblings" field any more).
            'children': [
              {'xref': 'I1', 'name': 'Elisabeth Bergmann', 'sortName': 'Bergmann,Elisabeth', 'sex': 'F', 'isDead': false, 'birth': {'date': {'year': 1985}}},
              {
                'xref': 'I8',
                'name': 'Heinrich Bergmann',
                'sortName': 'Bergmann,Heinrich',
                'sex': 'M',
                'isDead': false,
                'birth': {'date': {'year': 1982}},
                // Exercises the descendants (branch +N) corner badge on a
                // sibling card - also never triggered by the plain fixture.
                'childrenCount': 3,
              },
              {
                'xref': 'I9',
                'name': 'Anna Bergmann',
                'sortName': 'Bergmann,Anna',
                'sex': 'F',
                'isDead': false,
                'birth': {'date': {'year': 1988}},
              },
            ],
          },
        ],
        'spouseFamilies': [
          {
            'xref': 'F1',
            'facts': [
              {'tag': 'MARR'},
            ],
            'husband': {'xref': 'I4', 'isDead': false},
            'wife': {'xref': 'I1', 'isDead': false},
            'marriage': {'date': {'year': 2011}},
            'spouse': {
              'xref': 'I4',
              'name': 'Thomas Wagner',
              'sortName': 'Wagner,Thomas',
              'sex': 'M',
              'isDead': false,
              'birth': {'date': {'year': 1983}},
            },
            'children': [
              {
                'xref': 'I5',
                'name': 'Mia Wagner',
                'sortName': 'Wagner,Mia',
                'sex': 'F',
                'isDead': false,
                'birth': {'date': {'year': 2013}},
              },
              {
                'xref': 'I6',
                'name': 'Paul Wagner',
                'sortName': 'Wagner,Paul',
                'sex': 'M',
                'isDead': false,
                'birth': {'date': {'year': 2015}},
              },
              {
                'xref': 'I7',
                'name': 'Lena Wagner',
                'sortName': 'Wagner,Lena',
                'sex': 'F',
                'isDead': false,
                'birth': {'date': {'year': 2018}},
              },
            ],
          },
          // An earlier, ended relationship with its own child - Thomas's
          // (ongoing, so still the default-shown) family doesn't exercise
          // the "+N weitere Kinder" hint on its own; this does.
          {
            'xref': 'F2',
            'facts': [
              {'tag': 'MARR'},
              {'tag': 'DIV'},
            ],
            'husband': {'xref': 'I10', 'isDead': false},
            'wife': {'xref': 'I1', 'isDead': false},
            'marriage': {'date': {'year': 2005}},
            'spouse': {
              'xref': 'I10',
              'name': 'Klaus Berger',
              'sortName': 'Berger,Klaus',
              'sex': 'M',
              'isDead': false,
              'birth': {'date': {'year': 1980}},
            },
            'children': [
              {
                'xref': 'I11',
                'name': 'Noah Berger',
                'sortName': 'Berger,Noah',
                'sex': 'M',
                'isDead': false,
                'birth': {'date': {'year': 2006}},
              },
            ],
          },
        ],
        'stepFamilies': <dynamic>[],
      };
      when(() => client.individual('Famtree', 'I1')).thenAnswer((_) async => individualJson());

      final container = ProviderContainer(overrides: [webtreesClientProvider.overrideWithValue(client)]);
      addTearDown(container.dispose);

      for (final (lang, target) in _allTargets) {
        _lang = lang;
        await _renderAndSave(
          tester,
          container: container,
          screen: const TreeViewScreen(xref: 'I1'),
          name: 'tree_view',
          target: target,
        );
      }

      // The same tree, coloured by surname: who belongs to which family line - the mother
      // with her own surname, so three lines meet.
      when(() => client.individual('Famtree', 'I1')).thenAnswer((_) async {
        final json = individualJson();
        final parents = (json['parentFamilies'] as List<dynamic>).first as Map<String, dynamic>;
        parents['wife'] = {...parents['wife'] as Map<String, dynamic>, 'name': 'Karolina Huber', 'sortName': 'Huber,Karolina'};
        return json;
      });
      final coloured = ProviderContainer(
        overrides: [
          webtreesClientProvider.overrideWithValue(client),
          treeSurnameColorsProvider.overrideWith(_SurnameColorsOn.new),
        ],
      );
      addTearDown(coloured.dispose);

      for (final (lang, target) in _allTargets) {
        _lang = lang;
        await _renderAndSave(
          tester,
          container: coloured,
          screen: const TreeViewScreen(xref: 'I1'),
          name: 'tree_colours',
          target: target,
          // The legend open: which colour is which surname.
          afterPump: (tester) async {
            await tester.tap(find.text(_t('Nachnamen', 'Surnames', 'Achternamen')));
            await tester.pumpAndSettle();
          },
        );
      }
    }, skip: !_render);

    testWidgets('PhotoViewer, people marked', (tester) async {
      final image = await _cachePhoto(tester);
      // Frames in pixels of the photo (1152 x 1348).
      Map<String, dynamic> person(String xref, String name, int left, int top, int width, int height) => {
        'xref': xref,
        'name': name,
        'crop': {'top': top, 'left': left, 'height': height, 'width': width},
      };
      when(() => client.mediaObject('Famtree', 'M1')).thenAnswer(
        (_) async => {
          'xref': 'M1',
          'people': [
            person('I2', 'John F. Kennedy', 96, 120, 176, 176),
            person('I3', 'Jacqueline Kennedy', 488, 80, 176, 200),
            person('I1', 'Caroline Kennedy', 784, 472, 240, 224),
          ],
        },
      );

      final container = ProviderContainer(
        overrides: [
          webtreesClientProvider.overrideWithValue(client),
          apiLevelProvider.overrideWith((ref) async => photoRotateApiLevel),
          networkImageLoaderProvider.overrideWithValue((_, _) async => image),
        ],
      );
      addTearDown(container.dispose);

      for (final (lang, target) in _allTargets) {
        _lang = lang;
        await _renderAndSave(
          tester,
          container: container,
          screen: const MediaViewerScreen(
            personXref: 'I1',
            personName: 'Caroline Kennedy',
            photos: [
              {'xref': 'M1', 'isImage': true, 'file': _photoUrl, 'thumb': _photoUrl, 'primary': true},
            ],
            canEdit: true,
          ),
          name: 'photos',
          target: target,
          // Marking: every frame with its name.
          afterPump: (tester) async {
            await tester.tap(find.byKey(const Key('markPeopleButton')));
            await tester.pumpAndSettle();
          },
        );
      }
    }, skip: !_render);

    testWidgets('FamilyHealthScreen, filled out', (tester) async {
      when(() => client.familyHealthCatalog('Famtree')).thenAnswer(
        (_) async => {
          'categories': [
            {'id': 'cardiovascular', 'name': _t('Herz und Kreislauf', 'Heart and circulation', 'Hart en bloedvaten')},
            {'id': 'cancer', 'name': _t('Krebs', 'Cancer', 'Kanker')},
            {'id': 'metabolic', 'name': _t('Diabetes und Stoffwechsel', 'Diabetes and metabolism', 'Diabetes en stofwisseling')},
            {'id': 'neurological', 'name': _t('Nervensystem und Demenz', 'Nervous system and dementia', 'Zenuwstelsel en dementie')},
          ],
        },
      );
      Map<String, dynamic> illness(
        String xref,
        String name,
        String relationship,
        int degree,
        String illness,
        String category,
        String icd,
        String dateText,
        int age, {
        bool isEarly = false,
      }) => {
        'xref': xref,
        'name': name,
        'relationship': relationship,
        'degree': degree,
        'illness': illness,
        'category': category,
        'icd': icd,
        'date': '',
        'dateText': dateText,
        'age': age,
        'isEarly': isEarly,
      };
      when(() => client.familyHistory('Famtree')).thenAnswer(
        (_) async => {
          'subjects': [
            {'xref': 'I1', 'name': 'Elisabeth Bergmann'},
            {'xref': 'I4', 'name': 'Mia Bergmann'},
          ],
          'xref': 'I1',
          'earlyAge': 50,
          'illnesses': [
            illness('I2', 'Thomas Bergmann', _t('Vater', 'Father', 'Vader'), 1,
                _t('Bluthochdruck', 'High blood pressure', 'Hoge bloeddruk'), 'cardiovascular', 'I10', '2004', 52),
            illness('I3', 'Heinrich Bergmann', _t('Großvater', 'Grandfather', 'Grootvader'), 2,
                _t('Herzinfarkt', 'Heart attack', 'Hartinfarct'), 'cardiovascular', 'I21', _t('um 1975', 'about 1975', 'omstreeks 1975'), 47,
                isEarly: true),
            illness('I5', 'Karolina Bergmann-Weiss', _t('Tante', 'Aunt', 'Tante'), 2,
                _t('Brustkrebs', 'Breast cancer', 'Borstkanker'), 'cancer', 'C50', '1998', 44, isEarly: true),
            illness('I6', 'Friedrich Bergmann', _t('Urgroßvater', 'Great-grandfather', 'Overgrootvader'), 3,
                _t('Darmkrebs', 'Colon cancer', 'Darmkanker'), 'cancer', 'C18', _t('um 1950', 'about 1950', 'omstreeks 1950'), 71),
            illness('I2', 'Thomas Bergmann', _t('Vater', 'Father', 'Vader'), 1,
                _t('Diabetes Typ 2', 'Type 2 diabetes', 'Diabetes type 2'), 'metabolic', 'E11', '2011', 59),
            illness('I7', 'Anna Bergmann', _t('Großmutter', 'Grandmother', 'Grootmoeder'), 2,
                _t('Alzheimer', 'Alzheimer\'s disease', 'Alzheimer'), 'neurological', 'G30', '1989', 78),
          ],
        },
      );

      final container = ProviderContainer(overrides: [webtreesClientProvider.overrideWithValue(client)]);
      addTearDown(container.dispose);

      for (final (lang, target) in _allTargets) {
        _lang = lang;
        await _renderAndSave(
          tester,
          container: container,
          screen: const FamilyHealthScreen(),
          name: 'family_health',
          target: target,
        );
      }
    }, skip: !_render);
  });
}
