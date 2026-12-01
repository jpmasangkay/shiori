import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:manga_reader/models/manga_models.dart';
import 'package:manga_reader/services/download_service.dart';
import 'package:manga_reader/services/extension_bridge.dart';
import 'package:manga_reader/services/extension_service.dart';
import 'package:manga_reader/services/local_source_service.dart';
import 'package:manga_reader/services/source_resolver.dart';
import 'package:manga_reader/services/scrapers/asura_scraper.dart';
import 'package:manga_reader/services/scrapers/flame_scraper.dart';
import 'package:manga_reader/services/scrapers/mangadex_service.dart';
import 'package:manga_reader/services/scrapers/mangakatana_scraper.dart';
import 'package:manga_reader/services/scrapers/mangapill_scraper.dart';
import 'package:manga_reader/services/scrapers/mangaread_scraper.dart';
import 'package:manga_reader/services/scrapers/web_extension_scraper.dart';
import 'package:manga_reader/services/scrapers/weeb_scraper.dart';
import 'package:manga_reader/services/scrapers/manganato_scraper.dart';
import 'package:manga_reader/services/scrapers/mangafox_scraper.dart';
import 'package:manga_reader/services/scrapers/mangademon_scraper.dart';

/// Central catalog service routing queries across direct web scrapers, MangaDex API,
/// and community extensions (#1)
class MangaCatalogService {
  final MangaDexService mangadex;
  final AsuraScraper asura;
  final FlameScraper flame;
  final WeebScraper weeb;
  final MangaPillScraper mangapill;
  final MangaKatanaScraper mangakatana;
  final MangaReadScraper mangaread;
  final MangaNatoScraper manganato;
  final MangaFoxScraper mangafox;
  final MangaDemonScraper mangademon;
  final WebExtensionScraper webExtension;
  final http.Client Function() _clientProvider;
  final String Function() _baseUrlProvider;

  static final RegExp _uuidPattern = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  MangaCatalogService({
    required this.mangadex,
    required this.asura,
    required this.flame,
    required this.weeb,
    required this.mangapill,
    required this.mangakatana,
    required this.mangaread,
    required this.manganato,
    required this.mangafox,
    required this.mangademon,
    required this.webExtension,
    required this._clientProvider,
    required this._baseUrlProvider,
  });

  http.Client get _client => _clientProvider();
  String get _baseUrl => _baseUrlProvider();

  Future<List<MangaItem>> searchManga({
    String? query,
    String? type,
    String order = 'popular',
    int page = 1,
    int limit = 24,
    String source = 'mangadex',
  }) async {
    final s = source.toLowerCase().trim();

    // 0. Local CBZ / Folder Source
    if (s == 'local') {
      return LocalSourceService.instance.listSeries(query: query);
    }

    // 1. Built-in direct web scrapers
    if (s == 'flamecomics' || s == 'flame') {
      return flame.search(
        query: query,
        type: type,
        order: order,
        page: page,
        limit: limit,
      );
    }
    if (s == 'weebcentral' || s == 'weeb') {
      return weeb.search(
        query: query,
        type: type,
        order: order,
        page: page,
        limit: limit,
      );
    }
    if (s == 'mangapill' || s == 'pill') {
      return mangapill.search(
        query: query,
        type: type,
        page: page,
        limit: limit,
      );
    }
    if (s == 'mangakatana' || s == 'katana') {
      return mangakatana.search(
        query: query,
        type: type,
        order: order,
        page: page,
        limit: limit,
      );
    }
    if (s == 'mangaread' || s == 'mread') {
      return mangaread.search(
        query: query,
        type: type,
        order: order,
        page: page,
        limit: limit,
      );
    }
    if (s == 'asura') {
      return asura.search(query: query, type: type, page: page);
    }
    if (s == 'manganato' || s == 'nato' || s == 'manganelo') {
      return manganato.search(
        query: query,
        type: type,
        order: order,
        page: page,
        limit: limit,
      );
    }
    if (s == 'mangafox' || s == 'fox') {
      return mangafox.search(
        query: query,
        type: type,
        order: order,
        page: page,
        limit: limit,
      );
    }
    if (s == 'mangademon' || s == 'demon') {
      return mangademon.search(
        query: query,
        type: type,
        page: page,
        limit: limit,
      );
    }

    // 2. MangaDex API
    if (s == 'mangadex') {
      return mangadex.searchCatalog(
        query: query,
        type: type,
        order: order,
        page: page,
        limit: limit,
      );
    }

    // 3. Tachiyomi Extension (Plan A: Native Android Dex execution bridge)
    String pkg = source;
    if (pkg.startsWith('ext:')) {
      final parts = pkg.split(':');
      if (parts.length > 1 && parts[1].isNotEmpty) {
        pkg = parts[1];
      }
    }

    final selectorIdx = pkg.indexOf('@');
    final selectorSuffix = selectorIdx != -1 ? pkg.substring(selectorIdx) : '';
    final ext = ExtensionService.instance.getExtensionByPkg(pkg);
    final effectivePkg = ext != null ? '${ext.pkg}$selectorSuffix' : pkg;

    final hasQuery = query != null && query.trim().isNotEmpty;
    dynamic bridgeError;
    if (ExtensionBridge.instance.isAndroidSupported) {
      try {
        final results = hasQuery
            ? await ExtensionBridge.instance.searchManga(
                pkg: effectivePkg,
                query: query.trim(),
                page: page,
                type: type,
              )
            : (order == 'latest'
                  ? await ExtensionBridge.instance.fetchLatestUpdates(
                      pkg: effectivePkg,
                      page: page,
                      type: type,
                    )
                  : await ExtensionBridge.instance.fetchPopularManga(
                      pkg: effectivePkg,
                      page: page,
                      type: type,
                    ));

        // When native extension execution succeeded without error, trust its results
        // (including an empty list when the source genuinely has no matching titles)
        // instead of falling back to generic web scraping that can return unrelated homepage items.
        return results;
      } catch (e) {
        bridgeError = e;
        debugPrint(
          'ExtensionBridge native execution for $effectivePkg encountered: $e',
        );
      }
    }

    // Do not fall back to generic WordPress-guessing HTML search when an installed
    // native Android extension failed on a keyword query (prevents unrelated homepage leaks).
    final isInstalledOnAndroid = ExtensionBridge.instance.isAndroidSupported &&
        ExtensionService.instance.deviceExtensionsMap.containsKey(
          effectivePkg.split('@').first.trim().toLowerCase(),
        );
    if (ext != null && ext.homeUrl.isNotEmpty && !(hasQuery && isInstalledOnAndroid)) {
      try {
        final webResults = await webExtension.search(
          ext,
          sourcePkg: effectivePkg,
          query: query,
          type: type,
          order: order,
          page: page,
          limit: limit,
        );
        if (webResults.isNotEmpty) return webResults;
      } catch (webErr) {
        debugPrint('webExtension.search fallback failed for $effectivePkg: $webErr');
      }
    }

    if (bridgeError != null) {
      if (hasQuery) {
        return [];
      }
      throw bridgeError;
    }

    return [];
  }

  Future<MangaItem> getManga(String id) async {
    if (id.startsWith('local:')) {
      final found = await LocalSourceService.instance.getSeries(id);
      if (found != null) return found;
      throw Exception('Local series not found: $id');
    }
    if (id.startsWith('asura:')) return asura.getManga(id);
    if (id.startsWith('flame:')) return flame.getManga(id);
    if (id.startsWith('weeb:')) return weeb.getManga(id);
    if (id.startsWith('pill:')) return mangapill.getManga(id);
    if (id.startsWith('katana:')) return mangakatana.getManga(id);
    if (id.startsWith('mread:')) return mangaread.getManga(id);
    if (id.startsWith('nato:')) return manganato.getManga(id);
    if (id.startsWith('fox:')) return mangafox.getManga(id);
    if (id.startsWith('demon:')) return mangademon.getManga(id);

    if (id.startsWith('ext:')) {
      final firstColon = id.indexOf(':');
      final secondColon = id.indexOf(':', firstColon + 1);
      final pkg = secondColon != -1
          ? id.substring(firstColon + 1, secondColon)
          : id.substring(firstColon + 1);
      final actualId = secondColon != -1 ? id.substring(secondColon + 1) : id;
      var rawUrl = Uri.decodeComponent(actualId);
      if (!rawUrl.startsWith('http://') && !rawUrl.startsWith('https://') && !rawUrl.startsWith('/')) {
        rawUrl = '/$rawUrl';
      }

      dynamic bridgeError;
      if (ExtensionBridge.instance.isAndroidSupported) {
        try {
          return await ExtensionBridge.instance.fetchMangaDetails(
            pkg: pkg,
            url: rawUrl,
          );
        } catch (e) {
          bridgeError = e;
          debugPrint(
            'ExtensionBridge fetchMangaDetails failed for $pkg ($rawUrl): $e',
          );
        }
      }

      final ext = ExtensionService.instance.getExtensionByPkg(pkg);
      if (ext != null && ext.homeUrl.isNotEmpty) {
        try {
          return await webExtension.getManga(pkg, actualId, ext: ext);
        } catch (webErr) {
          debugPrint('webExtension.getManga fallback failed for $pkg ($actualId): $webErr');
        }
      }

      if (bridgeError != null) {
        throw bridgeError;
      }
      throw Exception('Failed to load manga details for $id');
    }

    if (id.startsWith('mangadex:')) {
      return mangadex.getManga(id.substring('mangadex:'.length));
    }
    if (_uuidPattern.hasMatch(id)) {
      return mangadex.getManga(id);
    }

    throw Exception('Unknown or unsupported manga source for ID: $id');
  }

  Future<List<ChapterItem>> getChapters(
    String mangaId, {
    String lang = 'en',
    void Function(String mangaId, int count)? onChapterCount,
  }) async {
    final chapters = await _getChaptersInternal(mangaId, lang: lang);
    if (chapters.isNotEmpty && onChapterCount != null) {
      onChapterCount(mangaId, chapters.length);
    }
    return chapters;
  }

  Future<List<ChapterItem>> _getChaptersInternal(
    String mangaId, {
    String lang = 'en',
  }) async {
    if (mangaId.startsWith('asura:')) return asura.getChapters(mangaId);
    if (mangaId.startsWith('flame:')) return flame.getChapters(mangaId);
    if (mangaId.startsWith('weeb:')) return weeb.getChapters(mangaId);
    if (mangaId.startsWith('pill:')) return mangapill.getChapters(mangaId);
    if (mangaId.startsWith('local:')) {
      return LocalSourceService.instance.getChapters(mangaId);
    }
    if (mangaId.startsWith('katana:')) return mangakatana.getChapters(mangaId);
    if (mangaId.startsWith('mread:')) return mangaread.getChapters(mangaId);
    if (mangaId.startsWith('nato:')) return manganato.getChapters(mangaId);
    if (mangaId.startsWith('fox:')) return mangafox.getChapters(mangaId);
    if (mangaId.startsWith('demon:')) return mangademon.getChapters(mangaId);

    if (mangaId.startsWith('ext:')) {
      final firstColon = mangaId.indexOf(':');
      final secondColon = mangaId.indexOf(':', firstColon + 1);
      final pkg = secondColon != -1
          ? mangaId.substring(firstColon + 1, secondColon)
          : mangaId.substring(firstColon + 1);
      final actualId = secondColon != -1
          ? mangaId.substring(secondColon + 1)
          : mangaId;
      var rawUrl = Uri.decodeComponent(actualId);
      if (!rawUrl.startsWith('http://') && !rawUrl.startsWith('https://') && !rawUrl.startsWith('/')) {
        rawUrl = '/$rawUrl';
      }

      dynamic bridgeError;
      if (ExtensionBridge.instance.isAndroidSupported) {
        try {
          final chapters = await ExtensionBridge.instance.fetchChapterList(
            pkg: pkg,
            url: rawUrl,
          );
          if (chapters.isNotEmpty) {
            return chapters;
          }
        } catch (e) {
          bridgeError = e;
          debugPrint(
            'ExtensionBridge fetchChapterList failed for $pkg ($rawUrl): $e',
          );
        }
      }

      final ext = ExtensionService.instance.getExtensionByPkg(pkg);
      if (ext != null && ext.homeUrl.isNotEmpty) {
        try {
          final webChapters = await webExtension.getChapters(
            pkg,
            actualId,
            ext: ext,
          );
          if (webChapters.isNotEmpty) return webChapters;
        } catch (webErr) {
          debugPrint('webExtension.getChapters fallback failed for $pkg ($actualId): $webErr');
        }
      }

      if (bridgeError != null) {
        throw bridgeError;
      }

      return [];
    }

    if (mangaId.startsWith('mangadex:')) {
      return mangadex.getChapters(
        mangaId.substring('mangadex:'.length),
        lang: lang,
      );
    }
    if (_uuidPattern.hasMatch(mangaId)) {
      return mangadex.getChapters(mangaId, lang: lang);
    }

    return [];
  }

  Future<ChapterPages> getChapterPages(
    String chapterId, {
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh &&
        DownloadService.instance.isChapterDownloaded(chapterId)) {
      final files = await DownloadService.instance.getDownloadedPages(
        chapterId,
      );
      if (files.isNotEmpty) {
        final localUrls = files.map((f) => 'file://${f.path}').toList();
        return ChapterPages(
          chapterId: chapterId,
          pages: localUrls,
          dataSaver: localUrls,
        );
      }
    }

    if (chapterId.startsWith('local:')) {
      return LocalSourceService.instance.getChapterPages(chapterId);
    }
    if (chapterId.startsWith('asura:')) return asura.getChapterPages(chapterId);
    if (chapterId.startsWith('flame:')) return flame.getChapterPages(chapterId);
    if (chapterId.startsWith('weeb:')) return weeb.getChapterPages(chapterId);
    if (chapterId.startsWith('pill:')) {
      return mangapill.getChapterPages(chapterId);
    }
    if (chapterId.startsWith('katana:')) {
      return mangakatana.getChapterPages(chapterId);
    }
    if (chapterId.startsWith('mread:')) {
      return mangaread.getChapterPages(chapterId);
    }
    if (chapterId.startsWith('nato:')) {
      return manganato.getChapterPages(chapterId);
    }
    if (chapterId.startsWith('fox:')) {
      return mangafox.getChapterPages(chapterId);
    }
    if (chapterId.startsWith('demon:')) {
      return mangademon.getChapterPages(chapterId);
    }

    if (chapterId.startsWith('ext:')) {
      final firstColon = chapterId.indexOf(':');
      final secondColon = chapterId.indexOf(':', firstColon + 1);
      final pkg = secondColon != -1
          ? chapterId.substring(firstColon + 1, secondColon)
          : '';
      final actualChapterId = secondColon != -1
          ? chapterId.substring(secondColon + 1)
          : chapterId;
      var rawUrl = Uri.decodeComponent(actualChapterId);
      if (!rawUrl.startsWith('http://') && !rawUrl.startsWith('https://') && !rawUrl.startsWith('/')) {
        rawUrl = '/$rawUrl';
      }

      dynamic bridgeError;
      if (ExtensionBridge.instance.isAndroidSupported) {
        try {
          final pageUrls = await ExtensionBridge.instance.fetchPageList(
            pkg: pkg,
            chapterUrl: rawUrl,
          );
          if (pageUrls.isNotEmpty) {
            return ChapterPages(
              chapterId: chapterId,
              pages: pageUrls,
              dataSaver: pageUrls,
            );
          }
        } catch (e) {
          bridgeError = e;
          debugPrint(
            'ExtensionBridge fetchPageList failed for $pkg ($rawUrl): $e',
          );
        }
      }

      final ext = ExtensionService.instance.getExtensionByPkg(pkg);
      if (ext != null && ext.homeUrl.isNotEmpty) {
        try {
          final webPages = await webExtension.getChapterPages(pkg, actualChapterId, ext: ext);
          if (webPages.pages.isNotEmpty) {
            return webPages;
          }
        } catch (webErr) {
          debugPrint('webExtension.getChapterPages fallback failed for $pkg ($actualChapterId): $webErr');
        }
      }

      if (bridgeError != null) {
        throw bridgeError;
      }

      throw Exception('Chapter reader not available for $pkg');
    }

    if (chapterId.startsWith('mangadex:')) {
      return mangadex.getChapterPages(chapterId.substring('mangadex:'.length));
    }
    if (_uuidPattern.hasMatch(chapterId)) {
      return mangadex.getChapterPages(chapterId);
    }

    throw Exception('Unknown or unsupported chapter source for ID: $chapterId');
  }

  Future<Map<String, dynamic>> getUpdates({
    required List<MangaItem> bookmarked,
    Map<String, String>? authHeaders,
  }) async {
    final bookmarkedIds = bookmarked.map((m) => m.id).toSet();
    if (bookmarkedIds.isEmpty) {
      return {
        'groups': {'Today': [], 'Yesterday': [], 'Earlier': []},
        'items': [],
        'total': 0,
      };
    }

    // Try backend proxy first if headers provided
    if (authHeaders != null) {
      try {
        final res = await _client
            .get(Uri.parse('$_baseUrl/updates'), headers: authHeaders)
            .timeout(const Duration(seconds: 4));
        if (res.statusCode == 200) {
          final data = jsonDecode(res.body) as Map<String, dynamic>;
          final rawGroups = (data['groups'] as Map<String, dynamic>?) ?? {};
          final filteredGroups = <String, dynamic>{};
          final filteredItems = <dynamic>[];

          for (final entry in rawGroups.entries) {
            final list = (entry.value as List? ?? [])
                .where((item) => bookmarkedIds.contains(item['mangaId']))
                .toList();
            filteredGroups[entry.key] = list;
            filteredItems.addAll(list);
          }

          if (filteredItems.isNotEmpty) {
            return {
              'groups': filteredGroups,
              'items': filteredItems,
              'total': filteredItems.length,
            };
          }
        }
      } catch (_) {}
    }

    // Direct multi-source fetch across ALL eligible bookmarked titles using
    // SmartUpdateService cadence skipping and per-source rate-limited concurrency.
    final List<Map<String, dynamic>> allChapters = [];
    final now = DateTime.now();
    final todayStr =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final yesterday = now.subtract(const Duration(days: 1));
    final yesterdayStr =
        '${yesterday.year}-${yesterday.month.toString().padLeft(2, '0')}-${yesterday.day.toString().padLeft(2, '0')}';

    // Group eligible titles by source so each source is queried gently (max 2 concurrent per source)
    final eligible = <MangaItem>[];
    for (final manga in bookmarked) {
      final statusLower = manga.status.toLowerCase();
      if (statusLower.contains('completed') || statusLower.contains('cancelled')) {
        continue;
      }
      eligible.add(manga);
    }
    final targets = eligible.isNotEmpty ? eligible : bookmarked;
    final bySource = <String, List<MangaItem>>{};
    for (final m in targets) {
      final src = SourceResolver.resolve(m.id, m.source);
      (bySource[src] ??= <MangaItem>[]).add(m);
    }

    Future<void> checkSingleManga(MangaItem manga) async {
      try {
        final chapters = await getChapters(manga.id);
        if (chapters.isNotEmpty) {
          for (final ch in chapters.take(2)) {
            allChapters.add({
              'id': ch.id,
              'mangaId': manga.id,
              'mangaTitle': manga.title,
              'cover': manga.cover,
              'chapterNumber': ch.number,
              'chapterTitle': ch.title,
              'group': ch.group.isNotEmpty
                  ? ch.group
                  : (manga.source.isNotEmpty
                        ? (ExtensionService.instance
                                  .getExtensionByPkg(manga.source)
                                  ?.name ??
                              SourceResolver.displayName(manga.source))
                        : 'Direct Source'),
              'publishAt': ch.publishAt,
              'pages': ch.pages,
            });
          }
        }
      } catch (_) {}
    }

    // Run sources in parallel (up to 4 sources at once), sequential per source with 150ms pacing
    final sourceQueues = bySource.values.toList();
    const maxParallelSources = 4;
    for (var sIdx = 0; sIdx < sourceQueues.length; sIdx += maxParallelSources) {
      final slice = sourceQueues.sublist(
        sIdx,
        (sIdx + maxParallelSources).clamp(0, sourceQueues.length),
      );
      await Future.wait(
        slice.map((queue) async {
          for (var i = 0; i < queue.length && i < 60; i++) {
            if (i > 0) {
              await Future<void>.delayed(const Duration(milliseconds: 150));
            }
            await checkSingleManga(queue[i]);
          }
        }),
      );
    }

    allChapters.sort((a, b) {
      final dtA =
          DateTime.tryParse(a['publishAt']?.toString() ?? '') ?? DateTime(2000);
      final dtB =
          DateTime.tryParse(b['publishAt']?.toString() ?? '') ?? DateTime(2000);
      return dtB.compareTo(dtA);
    });

    final groups = <String, dynamic>{
      'Today': <Map<String, dynamic>>[],
      'Yesterday': <Map<String, dynamic>>[],
      'Earlier': <Map<String, dynamic>>[],
    };

    for (final item in allChapters) {
      final pub = item['publishAt']?.toString() ?? '';
      final d = pub.length >= 10 ? pub.substring(0, 10) : '';
      if (d == todayStr) {
        (groups['Today'] as List).add(item);
      } else if (d == yesterdayStr) {
        (groups['Yesterday'] as List).add(item);
      } else {
        (groups['Earlier'] as List).add(item);
      }
    }

    return {
      'groups': groups,
      'items': allChapters,
      'total': allChapters.length,
    };
  }
}
