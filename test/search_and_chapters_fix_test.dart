import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:manga_reader/services/api_service.dart';
import 'package:manga_reader/services/extension_bridge.dart';
import 'package:manga_reader/services/extension_service.dart';
import 'package:manga_reader/services/scrapers/web_extension_scraper.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const extensionsChannel = MethodChannel('com.example.manga_reader/extensions');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ExtensionBridge.instance.clearCachesForTesting();
    ExtensionBridge.instance.forceAndroidForTesting = true;
    ExtensionService.instance.setDeviceExtensionsForTesting(const []);
    ExtensionService.instance.setRepoExtensionsForTesting(const []);
    await ApiService.instance.init();
  });

  tearDown(() {
    ExtensionBridge.instance.forceAndroidForTesting = false;
    ApiService.instance.setHttpClient(null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(extensionsChannel, null);
  });

  MangaExtension makeWeebExt() => MangaExtension(
        id: 'eu.kanade.tachiyomi.extension.en.weebcentral',
        name: 'Weeb Central',
        pkg: 'eu.kanade.tachiyomi.extension.en.weebcentral',
        version: '1.6.27',
        versionCode: 27,
        libVersion: '1.6',
        apkUrl: '',
        iconUrl: '',
        lang: 'EN',
        isNsfw: false,
        sourceNames: const ['Weeb Central'],
        homeUrl: 'https://weebcentral.com',
        isInstalled: true,
      );

  test(
    'Empty native extension search does NOT fall back to WebExtensionScraper homepage scraping',
    () async {
      var httpRequests = 0;
      ApiService.instance.setHttpClient(
        http_testing.MockClient((req) async {
          httpRequests++;
          return http.Response(
            '''
            <html><body>
              <a href="/series/01AAA/unrelated-manga">
                <img src="https://weebcentral.com/cover.jpg" alt="Totally Unrelated Manga" />
              </a>
            </body></html>
            ''',
            200,
          );
        }),
      );

      final ext = makeWeebExt();
      ExtensionService.instance.setDeviceExtensionsForTesting([ext]);
      ExtensionService.instance.setRepoExtensionsForTesting([ext]);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(extensionsChannel, (call) async {
        if (call.method == 'searchManga') {
          // Native extension genuinely found 0 matches for this query
          return <dynamic>[];
        }
        return null;
      });

      final results = await ApiService.instance.searchManga(
        query: 'nonexistent book xyz',
        source: ext.pkg,
      );

      expect(results, isEmpty);
      expect(
        httpRequests,
        0,
        reason: 'Must not fall back to web scraping when native search succeeded with 0 matches',
      );
    },
  );

  test(
    'Failed installed Android extension search does NOT return unrelated homepage results',
    () async {
      var httpRequests = 0;
      ApiService.instance.setHttpClient(
        http_testing.MockClient((req) async {
          httpRequests++;
          return http.Response(
            '''
            <html><body>
              <a href="/series/01AAA/unrelated-popular">
                <img src="https://weebcentral.com/cover.jpg" alt="Unrelated Popular Title" />
              </a>
            </body></html>
            ''',
            200,
          );
        }),
      );

      final ext = makeWeebExt();
      ExtensionService.instance.setDeviceExtensionsForTesting([ext]);
      ExtensionService.instance.setRepoExtensionsForTesting([ext]);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(extensionsChannel, (call) async {
        if (call.method == 'searchManga') {
          throw PlatformException(code: 'SEARCH_ERROR', message: 'HTTP error 403');
        }
        return null;
      });

      final results = await ApiService.instance.searchManga(
        query: 'bungo unreal',
        source: ext.pkg,
      );

      expect(results, isEmpty);
      expect(httpRequests, 0);
    },
  );

  test(
    'WebExtensionScraper.search skips homepage ignoring ?s= and finds matching title on /search/data',
    () async {
      final mockClient = http_testing.MockClient((req) async {
        final url = req.url.toString();
        if (url.contains('/search/data')) {
          return http.Response(
            '''
            <article>
              <a href="https://weebcentral.com/series/01K88J10P6VAM8ZMZ2BZMD1EA8/bungo-unreal" title="Bungo -unreal-">
                <img src="https://temp.compsci88.com/cover/normal/01K88J10P6VAM8ZMZ2BZMD1EA8.webp" alt="Bungo -unreal-" />
              </a>
            </article>
            ''',
            200,
          );
        }
        // Simulate site ignoring WordPress ?s=... and returning unrelated homepage cards
        return http.Response(
          '''
          <html><body>
            <a href="/series/01AAA/one-piece" title="One Piece">
              <img src="https://weebcentral.com/op.jpg" alt="One Piece" />
            </a>
            <a href="/series/01BBB/solo-leveling" title="Solo Leveling">
              <img src="https://weebcentral.com/sl.jpg" alt="Solo Leveling" />
            </a>
          </body></html>
          ''',
          200,
        );
      });

      final scraper = WebExtensionScraper(clientProvider: () => mockClient);
      final results = await scraper.search(makeWeebExt(), query: 'bungo unreal');

      expect(results.length, 1);
      expect(results.first.title, 'Bungo -unreal-');
      expect(results.any((m) => m.title == 'One Piece'), isFalse);
      expect(results.any((m) => m.title == 'Solo Leveling'), isFalse);
    },
  );

  test(
    'WebExtensionScraper.getChapters follows WeebCentral hx-get full-chapter-list instead of returning truncated preview chapters',
    () async {
      final mockClient = http_testing.MockClient((req) async {
        if (req.url.path.endsWith('/full-chapter-list')) {
          final links = List.generate(
            35,
            (i) => '<a href="/chapters/01CH${35 - i}"><span>Chapter ${35 - i}</span></a>',
          ).join('\n');
          return http.Response('<div id="chapter-list">$links</div>', 200);
        }
        // Series page only renders 9 preview chapters (35..30 and 3..1) + Show All Chapters HTMX button
        return http.Response(
          '''
          <html><body>
            <a href="/chapters/01CH35"><span>Chapter 35</span></a>
            <a href="/chapters/01CH34"><span>Chapter 34</span></a>
            <a href="/chapters/01CH33"><span>Chapter 33</span></a>
            <button hx-get="https://weebcentral.com/series/01K88J10P6VAM8ZMZ2BZMD1EA8/full-chapter-list">Show All Chapters</button>
            <a href="/chapters/01CH3"><span>Chapter 3</span></a>
            <a href="/chapters/01CH2"><span>Chapter 2</span></a>
            <a href="/chapters/01CH1"><span>Chapter 1</span></a>
          </body></html>
          ''',
          200,
        );
      });

      final scraper = WebExtensionScraper(clientProvider: () => mockClient);
      final chapters = await scraper.getChapters(
        'eu.kanade.tachiyomi.extension.en.weebcentral',
        Uri.encodeComponent('https://weebcentral.com/series/01K88J10P6VAM8ZMZ2BZMD1EA8/bungo-unreal'),
        ext: makeWeebExt(),
      );

      expect(chapters.length, 35);
      expect(chapters.first.number, '35');
      expect(chapters.last.number, '1');
    },
  );

  test(
    'ExtensionBridge extracts accurate chapter numbers when extension leaves chapter_number = -1',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(extensionsChannel, (call) async {
        if (call.method == 'fetchChapterList') {
          return [
            {'url': '/chapters/a', 'name': 'Chapter 35', 'chapter_number': -1.0},
            {'url': '/chapters/b', 'name': 'Vol. 2 Ch. 14.5 - Extra', 'chapter_number': -1.0},
            {'url': '/chapters/c', 'name': 'Vol. 3 #22', 'chapter_number': -1.0},
            {'url': '/chapters/d', 'name': 'Season 1 Episode 7', 'chapter_number': -1.0},
          ];
        }
        return null;
      });

      final chapters = await ExtensionBridge.instance.fetchChapterList(
        pkg: 'eu.kanade.tachiyomi.extension.en.weebcentral',
        url: '/series/01K88J10P6VAM8ZMZ2BZMD1EA8/bungo-unreal',
      );

      expect(chapters.map((c) => c.number).toList(), ['35', '14.5', '22', '7']);
    },
  );
}
