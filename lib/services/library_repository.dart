import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:manga_reader/models/manga_models.dart';
import 'package:manga_reader/services/app_logger.dart';
import 'package:manga_reader/services/local_database.dart';
import 'package:manga_reader/services/source_resolver.dart';
import 'package:manga_reader/widgets/common.dart';

/// Repository managing local bookmarks, custom categories, persisted chapter lists,
/// cached updates feed, and cloud library synchronization (#1, #3, #4, #11, #32, #35, #38)
class LibraryRepository extends ChangeNotifier {
  static const int maxCachedMangaChapters = 300;
  static const int maxCachedChaptersPerManga = 2500;
  static const int maxLocalUpdates = 150;

  final Map<String, MangaItem> _localLibrary = {};
  final Map<String, MangaItem> _knownManga = {};
  final List<CategoryItem> _userCategories = [];
  final Map<String, List<String>> _mangaCategories = {};
  final Set<String> _deletedMangaIds = {};
  final Set<String> _deletedCategoryIds = {};
  final Set<String> _dirtyCategoryIds = {};
  bool _hasDirtyCategoryMutations = false;

  /// Bounded LRU map of persisted chapter lists per mangaId for instant offline loading.
  final LinkedHashMap<String, List<ChapterItem>> _localChapters =
      LinkedHashMap<String, List<ChapterItem>>();

  /// Epoch ms timestamps of when chapters were last fetched from source per mangaId.
  final Map<String, int> _chapterFetchedAt = {};

  /// Cached updates payload for instant offline Updates screen rendering.
  Map<String, dynamic> _cachedUpdatesPayload = {
    'groups': {'Today': [], 'Yesterday': [], 'Earlier': []},
    'items': [],
    'total': 0,
  };

  SharedPreferences? _cachedPrefs;

  Map<String, MangaItem> get localLibrary => Map.unmodifiable(_localLibrary);
  Map<String, MangaItem> get knownManga => Map.unmodifiable(_knownManga);
  List<CategoryItem> get userCategories => List.unmodifiable(_userCategories);
  Map<String, List<String>> get mangaCategories => Map.unmodifiable(_mangaCategories);
  Map<String, List<ChapterItem>> get localChapters => Map.unmodifiable(_localChapters);
  bool get hasDirtyCategoryMutations => _hasDirtyCategoryMutations || _dirtyCategoryIds.isNotEmpty;

  DateTime? getChaptersLastFetchedAt(String mangaId) {
    final ms = _chapterFetchedAt[mangaId];
    if (ms == null || ms <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(ms);
  }

  bool areChaptersFresh(
    String mangaId, {
    Duration maxAge = const Duration(hours: 6),
  }) {
    if (mangaId.isEmpty) return false;
    final cached = _localChapters[mangaId];
    if (cached == null || cached.isEmpty) return false;
    final last = getChaptersLastFetchedAt(mangaId);
    if (last == null) return false;
    return DateTime.now().difference(last) < maxAge;
  }

  static MangaItem _mergeRicherManga(MangaItem primary, MangaItem fallback) {
    bool isGoodTitle(String t, String id) =>
        t.isNotEmpty && t != 'Untitled' && !t.startsWith('ext:') && t != id;
    return MangaItem(
      id: primary.id.isNotEmpty ? primary.id : fallback.id,
      title: isGoodTitle(primary.title, primary.id)
          ? primary.title
          : (isGoodTitle(fallback.title, fallback.id)
              ? fallback.title
              : primary.displayTitle),
      description: primary.description.isNotEmpty
          ? primary.description
          : fallback.description,
      cover: primary.cover.isNotEmpty ? primary.cover : fallback.cover,
      authors: primary.authors.isNotEmpty ? primary.authors : fallback.authors,
      status: primary.status.isNotEmpty ? primary.status : fallback.status,
      type: primary.type.isNotEmpty ? primary.type : fallback.type,
      tags: primary.tags.isNotEmpty ? primary.tags : fallback.tags,
      year: primary.year ?? fallback.year,
      lastChapter: (primary.lastChapter != null && primary.lastChapter!.isNotEmpty)
          ? primary.lastChapter
          : fallback.lastChapter,
      source: primary.source.isNotEmpty ? primary.source : fallback.source,
    );
  }

  bool isInLibrary(String mangaId) => _localLibrary.containsKey(mangaId);

  void cacheKnownManga(MangaItem manga) {
    if (manga.id.isNotEmpty) {
      final existing = _knownManga[manga.id];
      if (existing != null) {
        _knownManga[manga.id] = MangaItem(
          id: manga.id,
          title: (manga.title.isNotEmpty && manga.title != 'Untitled' && !manga.title.startsWith('ext:'))
              ? manga.title
              : existing.title,
          description: manga.description.isNotEmpty ? manga.description : existing.description,
          cover: manga.cover.isNotEmpty ? manga.cover : existing.cover,
          authors: manga.authors.isNotEmpty ? manga.authors : existing.authors,
          status: manga.status.isNotEmpty ? manga.status : existing.status,
          type: manga.type.isNotEmpty ? manga.type : existing.type,
          tags: manga.tags.isNotEmpty ? manga.tags : existing.tags,
          year: manga.year ?? existing.year,
          lastChapter: (manga.lastChapter != null && manga.lastChapter!.isNotEmpty)
              ? manga.lastChapter
              : existing.lastChapter,
          source: manga.source.isNotEmpty ? manga.source : existing.source,
        );
      } else {
        _knownManga[manga.id] = manga;
      }
    }
  }

  Future<void> init(SharedPreferences prefs) async {
    _cachedPrefs = prefs;
    _localLibrary.clear();
    _userCategories.clear();
    _mangaCategories.clear();
    _dirtyCategoryIds.clear();
    _hasDirtyCategoryMutations = false;

    // 1. Local Library
    final localLibJson = prefs.getString('shiori_local_library');
    if (localLibJson != null && localLibJson.isNotEmpty) {
      try {
        final list = jsonDecode(localLibJson) as List<dynamic>;
        for (final item in list) {
          if (item is Map) {
            final m = MangaItem.fromJson(Map<String, dynamic>.from(item));
            if (m.id.isNotEmpty) {
              _localLibrary[m.id] = m;
              _knownManga[m.id] = m;
            }
          }
        }
      } catch (e) {
        AppLogger.warn('Failed to parse shiori_local_library', e);
      }
    }

    // 2. User Categories
    final catsJson = prefs.getString('shiori_user_categories');
    if (catsJson != null && catsJson.isNotEmpty) {
      try {
        final list = jsonDecode(catsJson) as List<dynamic>;
        _userCategories.clear();
        for (final item in list) {
          if (item is Map) {
            _userCategories.add(CategoryItem.fromJson(Map<String, dynamic>.from(item)));
          }
        }
      } catch (e) {
        AppLogger.warn('Failed to parse shiori_user_categories', e);
      }
    }
    final catsInitialized = prefs.getBool('shiori_categories_initialized') ?? false;
    if (!catsInitialized && _userCategories.isEmpty && catsJson == null) {
      _userCategories.addAll(const [
        CategoryItem(id: 'reading', name: 'Reading', order: 0),
        CategoryItem(id: 'completed', name: 'Completed', order: 1),
        CategoryItem(id: 'plan_to_read', name: 'Plan to Read', order: 2),
        CategoryItem(id: 'favorites', name: 'Favorites', order: 3),
      ]);
      unawaited(prefs.setBool('shiori_categories_initialized', true));
      unawaited(_persistUserCategories());
    }

    // 3. Manga Category Assignments
    final mangaCatsJson = prefs.getString('shiori_manga_categories');
    if (mangaCatsJson != null && mangaCatsJson.isNotEmpty) {
      try {
        final Map<String, dynamic> map = jsonDecode(mangaCatsJson);
        map.forEach((k, v) {
          if (v is List) {
            _mangaCategories[k] = v.map((e) => e.toString()).toList();
          }
        });
      } catch (e) {
        AppLogger.warn('Failed to parse shiori_manga_categories', e);
      }
    }

    // 4. Deleted Manga IDs (Tombstones preventing cloud sync resurrection)
    final deletedJson = prefs.getString('shiori_deleted_manga_ids');
    if (deletedJson != null && deletedJson.isNotEmpty) {
      try {
        final list = jsonDecode(deletedJson) as List<dynamic>;
        _deletedMangaIds.clear();
        _deletedMangaIds.addAll(list.map((e) => e.toString()));
      } catch (e) {
        AppLogger.warn('Failed to parse shiori_deleted_manga_ids', e);
      }
    }

    // 5. Deleted Category IDs (Tombstones preventing cloud sync resurrection)
    final deletedCatsJson = prefs.getString('shiori_deleted_category_ids');
    if (deletedCatsJson != null && deletedCatsJson.isNotEmpty) {
      try {
        final list = jsonDecode(deletedCatsJson) as List<dynamic>;
        _deletedCategoryIds.clear();
        _deletedCategoryIds.addAll(list.map((e) => e.toString()));
      } catch (e) {
        AppLogger.warn('Failed to parse shiori_deleted_category_ids', e);
      }
    }

    // 6. Persisted Local Chapter Lists per Manga (SQLite-backed on device, SharedPreferences fallback in tests)
    _localChapters.clear();
    _chapterFetchedAt.clear();
    final fetchedAtJson = prefs.getString('shiori_chapter_fetched_at_v2');
    if (fetchedAtJson != null && fetchedAtJson.isNotEmpty) {
      try {
        final Map<String, dynamic> map = jsonDecode(fetchedAtJson);
        map.forEach((k, v) {
          if (k.isNotEmpty && v is num) {
            _chapterFetchedAt[k] = v.toInt();
          }
        });
      } catch (e) {
        AppLogger.warn('Failed to parse shiori_chapter_fetched_at_v2', e);
      }
    }

    final dbReady = await LocalDatabase.instance.init();
    if (dbReady) {
      final dbManga = await LocalDatabase.instance.loadLibraryManga();
      final dbById = <String, MangaItem>{for (final m in dbManga) m.id: m};
      final toSyncToDb = <MangaItem>[];

      // Merge SQLite and SharedPreferences without letting stale SQLite rows clobber richer cached metadata.
      for (final m in dbManga) {
        if (_deletedMangaIds.contains(m.id)) {
          unawaited(LocalDatabase.instance.deleteLibraryManga(m.id));
          continue;
        }
        final prefItem = _localLibrary[m.id];
        final merged = prefItem != null ? _mergeRicherManga(prefItem, m) : m;
        _localLibrary[m.id] = merged;
        _knownManga[m.id] = merged;
        if (prefItem != null &&
            (merged.cover != m.cover ||
                merged.description != m.description ||
                merged.status != m.status ||
                merged.lastChapter != m.lastChapter ||
                merged.title != m.title ||
                merged.authors.length != m.authors.length ||
                merged.tags.length != m.tags.length)) {
          toSyncToDb.add(merged);
        }
      }
      // Backfill any SharedPreferences-only library items (e.g. from cloud sync or one-time migration) into SQLite.
      for (final m in _localLibrary.values) {
        if (!dbById.containsKey(m.id)) {
          toSyncToDb.add(m);
        }
      }
      if (toSyncToDb.isNotEmpty) {
        unawaited(LocalDatabase.instance.upsertMangas(toSyncToDb));
      }

      final dbChapters = await LocalDatabase.instance.loadAllCachedChapters(
        maxMangas: maxCachedMangaChapters,
      );
      if (dbChapters.isNotEmpty) {
        _localChapters.addAll(dbChapters);
      }
    }

    final localChapsJson = prefs.getString('shiori_local_chapters_v1');
    if (localChapsJson != null && localChapsJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(localChapsJson) as Map<String, dynamic>;
        decoded.forEach((mangaId, listRaw) {
          if (mangaId.isNotEmpty && listRaw is List) {
            final parsed = <ChapterItem>[];
            for (final item in listRaw) {
              if (item is Map) {
                final ch = ChapterItem.fromJson(Map<String, dynamic>.from(item));
                if (ch.id.isNotEmpty) parsed.add(ch);
              }
            }
            if (parsed.isNotEmpty &&
                !_localChapters.containsKey(mangaId) &&
                _localChapters.length < maxCachedMangaChapters) {
              _localChapters[mangaId] = parsed;
            }
          }
        });
        // Migrate legacy giant XML blob into SQLite and scrub it from SharedPreferences
        if (dbReady && _localChapters.isNotEmpty) {
          for (final entry in _localChapters.entries) {
            await LocalDatabase.instance.replaceChaptersForManga(entry.key, entry.value);
          }
          await prefs.remove('shiori_local_chapters_v1');
        }
      } catch (e) {
        AppLogger.warn('Failed to parse shiori_local_chapters_v1', e);
      }
    }

    // 7. Persisted Local Updates Feed
    final updatesJson = prefs.getString('shiori_local_updates_v1');
    if (updatesJson != null && updatesJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(updatesJson) as Map<String, dynamic>;
        if (decoded['groups'] is Map) {
          _cachedUpdatesPayload = decoded;
        }
      } catch (e) {
        AppLogger.warn('Failed to parse shiori_local_updates_v1', e);
      }
    }
  }

  /// Returns locally persisted chapters for [mangaId] in 0ms (empty if none cached).
  List<ChapterItem> getCachedChapters(String mangaId) {
    if (mangaId.isEmpty) return const [];
    final existing = _localChapters.remove(mangaId);
    if (existing != null) {
      _localChapters[mangaId] = existing;
      return List<ChapterItem>.unmodifiable(existing);
    }
    return const [];
  }

  /// Loads cached chapters for [mangaId] from SQLite if evicted from the in-memory LRU cache.
  Future<List<ChapterItem>> loadChaptersFromDbIfNeeded(String mangaId) async {
    if (mangaId.isEmpty) return const [];
    final inMem = getCachedChapters(mangaId);
    if (inMem.isNotEmpty) return inMem;
    if (!LocalDatabase.instance.isAvailable) return const [];
    final fromDb = await LocalDatabase.instance.loadChaptersForManga(mangaId);
    if (fromDb.isNotEmpty) {
      _localChapters[mangaId] = fromDb;
    }
    return fromDb;
  }

  /// Persists [chapters] locally for [mangaId] with bounded LRU capacity.
  Future<void> cacheChapters(
    String mangaId,
    List<ChapterItem> chapters, {
    bool markFetchedNow = true,
  }) async {
    assert(mangaId.isNotEmpty, 'mangaId must not be empty when caching chapters');
    if (mangaId.isEmpty || chapters.isEmpty) return;

    final boundedChapters = chapters.length > maxCachedChaptersPerManga
        ? chapters.sublist(0, maxCachedChaptersPerManga)
        : List<ChapterItem>.from(chapters);

    if (_localChapters.containsKey(mangaId)) {
      _localChapters.remove(mangaId);
    } else if (_localChapters.length >= maxCachedMangaChapters) {
      String? keyToEvict;
      for (final k in _localChapters.keys) {
        if (!_localLibrary.containsKey(k)) {
          keyToEvict = k;
          break;
        }
      }
      keyToEvict ??= _localChapters.keys.first;
      _localChapters.remove(keyToEvict);
    }

    _localChapters[mangaId] = boundedChapters;
    assert(_localChapters.length <= maxCachedMangaChapters);

    if (markFetchedNow) {
      _chapterFetchedAt[mangaId] = DateTime.now().millisecondsSinceEpoch;
      unawaited(_persistChapterFetchedAt());
    }

    final libItem = _localLibrary[mangaId];
    if (libItem != null && (libItem.lastChapter == null || libItem.lastChapter!.isEmpty)) {
      final firstNum = boundedChapters.first.number;
      if (firstNum != null && firstNum.isNotEmpty) {
        final updatedLib = libItem.copyWith(lastChapter: firstNum);
        _localLibrary[mangaId] = updatedLib;
        _knownManga[mangaId] = updatedLib;
        if (LocalDatabase.instance.isAvailable) {
          unawaited(LocalDatabase.instance.upsertManga(updatedLib));
        }
        unawaited(_persistLocalLibrary());
      }
    }

    if (LocalDatabase.instance.isAvailable) {
      await LocalDatabase.instance.replaceChaptersForManga(mangaId, boundedChapters);
    } else {
      await _persistLocalChapters();
    }
  }

  Future<void> _persistChapterFetchedAt() async {
    try {
      final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
      await prefs.setString(
        'shiori_chapter_fetched_at_v2',
        jsonEncode(_chapterFetchedAt),
      );
    } catch (e) {
      AppLogger.warn('Failed to persist chapter fetch timestamps', e);
    }
  }

  Future<void> _persistLocalChapters() async {
    try {
      final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
      final map = <String, List<Map<String, dynamic>>>{
        for (final entry in _localChapters.entries)
          entry.key: entry.value.map((c) => c.toJson()).toList(),
      };
      await prefs.setString('shiori_local_chapters_v1', jsonEncode(map));
    } catch (e) {
      AppLogger.warn('Failed to persist local chapters', e);
    }
  }

  Map<String, dynamic> getCachedUpdatesPayload() => _cachedUpdatesPayload;

  Future<void> cacheUpdatesPayload(Map<String, dynamic> payload) async {
    final items = payload['items'];
    if (items is! List || items.isEmpty) return;
    final boundedItems = items.length > maxLocalUpdates
        ? items.sublist(0, maxLocalUpdates)
        : items;
    _cachedUpdatesPayload = {
      'groups': payload['groups'] ?? {'Today': [], 'Yesterday': [], 'Earlier': []},
      'items': boundedItems,
      'total': boundedItems.length,
    };
    try {
      final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
      await prefs.setString('shiori_local_updates_v1', jsonEncode(_cachedUpdatesPayload));
    } catch (e) {
      AppLogger.warn('Failed to persist local updates', e);
    }
  }

  Future<void> _persistDeletedMangaIds() async {
    try {
      final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
      await prefs.setString('shiori_deleted_manga_ids', jsonEncode(_deletedMangaIds.toList()));
    } catch (e) {
      AppLogger.warn('Failed to persist deleted manga ids', e);
    }
  }

  Future<void> _persistDeletedCategoryIds() async {
    try {
      final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
      await prefs.setString('shiori_deleted_category_ids', jsonEncode(_deletedCategoryIds.toList()));
    } catch (e) {
      AppLogger.warn('Failed to persist deleted category ids', e);
    }
  }

  Future<void> _persistLocalLibrary() async {
    try {
      final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
      final list = _localLibrary.values.map((e) => e.toJson()).toList();
      await prefs.setString('shiori_local_library', jsonEncode(list));
    } catch (e) {
      AppLogger.warn('Failed to persist local library', e);
    }
  }

  Future<void> _persistUserCategories() async {
    try {
      final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
      final list = _userCategories.map((e) => e.toJson()).toList();
      await prefs.setString('shiori_user_categories', jsonEncode(list));
    } catch (e) {
      AppLogger.warn('Failed to persist user categories', e);
    }
  }

  Future<void> _persistMangaCategories() async {
    try {
      final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
      await prefs.setString('shiori_manga_categories', jsonEncode(_mangaCategories));
    } catch (e) {
      AppLogger.warn('Failed to persist manga categories', e);
    }
  }

  List<MangaItem> getLibraryItems({String? type}) {
    var items = _localLibrary.values.toList();
    if (type != null && type.isNotEmpty && type != 'all') {
      items = items.where((m) => m.type == type).toList();
    }
    return items;
  }

  Future<void> addToLibrary(
    MangaItem manga, {
    http.Client? client,
    String? baseUrl,
    Map<String, String>? headers,
  }) async {
    final existing = _localLibrary[manga.id] ?? _knownManga[manga.id];
    final effective = existing != null
        ? MangaItem(
            id: manga.id,
            title: (manga.title.isNotEmpty && manga.title != 'Untitled' && !manga.title.startsWith('ext:'))
                ? manga.title
                : existing.title,
            description: manga.description.isNotEmpty ? manga.description : existing.description,
            cover: manga.cover.isNotEmpty ? manga.cover : existing.cover,
            authors: manga.authors.isNotEmpty ? manga.authors : existing.authors,
            status: manga.status.isNotEmpty ? manga.status : existing.status,
            type: manga.type.isNotEmpty ? manga.type : existing.type,
            tags: manga.tags.isNotEmpty ? manga.tags : existing.tags,
            year: manga.year ?? existing.year,
            lastChapter: (manga.lastChapter != null && manga.lastChapter!.isNotEmpty)
                ? manga.lastChapter
                : existing.lastChapter,
            source: manga.source.isNotEmpty ? manga.source : existing.source,
          )
        : manga;

    _localLibrary[manga.id] = effective;
    _knownManga[manga.id] = effective;
    _deletedMangaIds.remove(manga.id);
    if (LocalDatabase.instance.isAvailable) {
      unawaited(LocalDatabase.instance.upsertManga(effective));
    }
    await _persistLocalLibrary();
    await _persistDeletedMangaIds();
    notifyListeners();

    if (client != null && baseUrl != null && headers != null) {
      try {
        final cats = _mangaCategories[effective.id];
        await client
            .post(
              Uri.parse('$baseUrl/library'),
              headers: headers,
              body: jsonEncode({
                'mangaId': effective.id,
                'title': effective.title,
                'cover': effective.cover,
                'type': effective.type,
                'status': effective.status,
                'source': effective.source,
                'latestChapter': effective.lastChapter ?? '',
                if (cats != null && cats.isNotEmpty) 'categories': cats,
              }),
            )
            .timeout(const Duration(seconds: 8));
      } catch (e) {
        AppLogger.warn('Cloud addToLibrary failed for ${effective.id}', e);
      }
    }
  }

  Future<void> removeFromLibrary(
    String mangaId, {
    http.Client? client,
    String? baseUrl,
    Map<String, String>? headers,
  }) async {
    _localLibrary.remove(mangaId);
    _mangaCategories.remove(mangaId);
    _deletedMangaIds.add(mangaId);
    if (LocalDatabase.instance.isAvailable) {
      unawaited(LocalDatabase.instance.deleteLibraryManga(mangaId));
    }
    await _persistLocalLibrary();
    await _persistMangaCategories();
    await _persistDeletedMangaIds();
    notifyListeners();

    if (client != null && baseUrl != null && headers != null) {
      try {
        unawaited(
          client
              .post(
                Uri.parse('$baseUrl/library/remove'),
                headers: headers,
                body: jsonEncode({'mangaId': mangaId}),
              )
              .timeout(const Duration(seconds: 8)),
        );
        unawaited(
          client
              .delete(
                Uri.parse('$baseUrl/library/${Uri.encodeComponent(mangaId)}'),
                headers: headers,
              )
              .timeout(const Duration(seconds: 8)),
        );
      } catch (e) {
        AppLogger.warn('Cloud removeFromLibrary failed for $mangaId', e);
      }
    }
  }

  Future<void> updateCachedMangaMetadata(MangaItem updated) async {
    cacheKnownManga(updated);
    bool changed = false;
    final libExisting = _localLibrary[updated.id];
    if (libExisting != null) {
      final merged = MangaItem(
        id: updated.id,
        title: (updated.title.isNotEmpty && updated.title != 'Untitled' && !updated.title.startsWith('ext:'))
            ? updated.title
            : (libExisting.title.isNotEmpty && !libExisting.title.startsWith('ext:') && libExisting.title != 'Untitled'
                ? libExisting.title
                : MangaItem.cleanTitleFromIdOrSlug(updated.id)),
        description: updated.description.isNotEmpty ? updated.description : libExisting.description,
        cover: updated.cover.isNotEmpty ? updated.cover : libExisting.cover,
        authors: updated.authors.isNotEmpty ? updated.authors : libExisting.authors,
        status: updated.status.isNotEmpty ? updated.status : libExisting.status,
        type: updated.type.isNotEmpty ? updated.type : libExisting.type,
        year: updated.year ?? libExisting.year,
        lastChapter: (updated.lastChapter != null && updated.lastChapter!.isNotEmpty)
            ? updated.lastChapter
            : libExisting.lastChapter,
        tags: updated.tags.isNotEmpty ? updated.tags : libExisting.tags,
        source: updated.source.isNotEmpty ? updated.source : libExisting.source,
      );
      _knownManga[updated.id] = merged;
      if (merged.cover != libExisting.cover ||
          merged.status != libExisting.status ||
          merged.lastChapter != libExisting.lastChapter ||
          merged.title != libExisting.title ||
          merged.description != libExisting.description ||
          merged.year != libExisting.year ||
          !listEquals(merged.authors, libExisting.authors) ||
          !listEquals(merged.tags, libExisting.tags)) {
        _localLibrary[updated.id] = merged;
        if (LocalDatabase.instance.isAvailable) {
          unawaited(LocalDatabase.instance.upsertManga(merged));
        }
        await _persistLocalLibrary();
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  // ---- Custom Categories Management (#35) ----

  void _syncCategoriesToCloudSilent(http.Client? client, String? baseUrl, Map<String, String>? headers) {
    _hasDirtyCategoryMutations = true;
    if (client == null || baseUrl == null || headers == null) {
      return;
    }
    unawaited(
      client
          .put(
            Uri.parse('$baseUrl/library/categories'),
            headers: headers,
            body: jsonEncode({
              'categories': _userCategories.map((c) => c.toJson()).toList(),
              'mangaCategories': _mangaCategories,
            }),
          )
          .timeout(const Duration(seconds: 6))
          .then((res) {
            if (res.statusCode == 200 || res.statusCode == 201) {
              _hasDirtyCategoryMutations = false;
              _dirtyCategoryIds.clear();
            }
          })
          .catchError((_) {}),
    );
  }

  List<CategoryItem> getCategories() {
    return List<CategoryItem>.from(_userCategories);
  }

  Future<CategoryItem> createCategory(
    String name, {
    http.Client? client,
    String? baseUrl,
    Map<String, String>? headers,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw Exception('Category name cannot be empty');
    final id = 'cat_${DateTime.now().millisecondsSinceEpoch}';
    final newCat = CategoryItem(id: id, name: trimmed, order: _userCategories.length);
    _deletedCategoryIds.remove(id);
    _dirtyCategoryIds.add(id);
    unawaited(_persistDeletedCategoryIds());
    _userCategories.add(newCat);
    await _persistUserCategories();
    notifyListeners();
    _syncCategoriesToCloudSilent(client, baseUrl, headers);
    return newCat;
  }

  Future<void> renameCategory(
    String id,
    String newName, {
    http.Client? client,
    String? baseUrl,
    Map<String, String>? headers,
  }) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) throw Exception('Category name cannot be empty');
    final idx = _userCategories.indexWhere((c) => c.id == id);
    if (idx != -1) {
      _userCategories[idx] = CategoryItem(id: id, name: trimmed, order: _userCategories[idx].order);
      await _persistUserCategories();
      notifyListeners();
      _syncCategoriesToCloudSilent(client, baseUrl, headers);
    }
  }

  Future<void> deleteCategory(
    String id, {
    http.Client? client,
    String? baseUrl,
    Map<String, String>? headers,
  }) async {
    _deletedCategoryIds.add(id);
    _dirtyCategoryIds.remove(id);
    await _persistDeletedCategoryIds();
    _userCategories.removeWhere((c) => c.id == id);
    for (final key in _mangaCategories.keys.toList()) {
      _mangaCategories[key]?.remove(id);
      if (_mangaCategories[key]?.isEmpty ?? false) {
        _mangaCategories.remove(key);
      }
    }
    await _persistUserCategories();
    await _persistMangaCategories();
    notifyListeners();
    _syncCategoriesToCloudSilent(client, baseUrl, headers);
  }

  List<String> getMangaCategoryIds(String mangaId) {
    final validIds = _userCategories.map((c) => c.id).toSet();
    final list = _mangaCategories[mangaId];
    if (list == null || list.isEmpty) return const <String>[];
    final valid = list.where(validIds.contains).toList();
    if (valid.length != list.length) {
      if (valid.isEmpty) {
        _mangaCategories.remove(mangaId);
      } else {
        _mangaCategories[mangaId] = valid;
      }
      unawaited(_persistMangaCategories());
    }
    return valid;
  }

  Future<void> ensureInLibraryWhenCategorizing(String mangaId, {MangaItem? manga}) async {
    if (_localLibrary.containsKey(mangaId)) {
      if (manga != null) {
        await updateCachedMangaMetadata(manga);
      }
      return;
    }
    final resolved = manga ??
        _knownManga[mangaId] ??
        MangaItem(
          id: mangaId,
          title: MangaItem.cleanTitleFromIdOrSlug(mangaId),
          source: SourceResolver.resolve(mangaId),
        );
    await addToLibrary(resolved);
  }

  Future<void> setMangaCategories(
    String mangaId,
    List<String> categoryIds, {
    MangaItem? manga,
    http.Client? client,
    String? baseUrl,
    Map<String, String>? headers,
  }) async {
    final nextIds = List<String>.from(categoryIds);
    if (nextIds.isNotEmpty) {
      await ensureInLibraryWhenCategorizing(mangaId, manga: manga);
    }
    _mangaCategories[mangaId] = nextIds;
    await _persistMangaCategories();
    notifyListeners();
    _syncCategoriesToCloudSilent(client, baseUrl, headers);
  }

  Future<void> toggleMangaCategory(
    String mangaId,
    String categoryId, {
    MangaItem? manga,
    http.Client? client,
    String? baseUrl,
    Map<String, String>? headers,
  }) async {
    final list = _mangaCategories.putIfAbsent(mangaId, () => <String>[]);
    if (list.contains(categoryId)) {
      list.remove(categoryId);
    } else {
      await ensureInLibraryWhenCategorizing(mangaId, manga: manga);
      if (!list.contains(categoryId)) {
        list.add(categoryId);
      }
    }
    await _persistMangaCategories();
    notifyListeners();
    _syncCategoriesToCloudSilent(client, baseUrl, headers);
  }

  // ---- Fast Parallel Batch Cloud Sync (#11, #32, #35) ----

  Future<void> uploadLibraryBookmarks(
    http.Client client,
    String baseUrl,
    Map<String, String> headers,
  ) async {
    final items = _localLibrary.values.toList();
    if (items.isEmpty) return;

    String sanitizeCover(MangaItem m) {
      if (m.cover.isNotEmpty && !m.cover.startsWith('file://') && !m.cover.startsWith('/')) {
        return m.cover;
      }
      final known = _knownManga[m.id]?.cover;
      if (known != null && known.isNotEmpty && !known.startsWith('file://') && !known.startsWith('/')) {
        return known;
      }
      final resolved = ImageReferers.getResolvedCover(m.id);
      if (resolved != null && resolved.isNotEmpty && !resolved.startsWith('file://') && !resolved.startsWith('/')) {
        return resolved;
      }
      return '';
    }

    try {
      final batchPayload = {
        'items': items
            .map((m) => {
                  'mangaId': m.id,
                  'title': m.title,
                  'cover': sanitizeCover(m),
                  'type': m.type,
                  'status': m.status,
                  'source': m.source,
                  'latestChapter': m.lastChapter ?? '',
                  'categories': _mangaCategories[m.id] ?? <String>[],
                })
            .toList(),
      };
      final batchRes = await client
          .post(
            Uri.parse('$baseUrl/library/batch'),
            headers: headers,
            body: jsonEncode(batchPayload),
          )
          .timeout(const Duration(seconds: 10));

      if (batchRes.statusCode == 200 || batchRes.statusCode == 201) {
        return;
      }
    } catch (_) {
      // Fallback to chunked parallel uploads with concurrency limiter
    }

    const chunkSize = 6;
    for (var i = 0; i < items.length; i += chunkSize) {
      final chunk = items.sublist(i, (i + chunkSize > items.length) ? items.length : i + chunkSize);
      await Future.wait(chunk.map((manga) async {
        try {
          await client
              .post(
                Uri.parse('$baseUrl/library'),
                headers: headers,
                body: jsonEncode({
                  'mangaId': manga.id,
                  'title': manga.title,
                  'cover': sanitizeCover(manga),
                  'type': manga.type,
                  'status': manga.status,
                  'source': manga.source,
                  'latestChapter': manga.lastChapter ?? '',
                  'categories': _mangaCategories[manga.id] ?? <String>[],
                }),
              )
              .timeout(const Duration(seconds: 4));
        } catch (_) {}
      }));
    }
  }

  Future<void> syncCategoriesWithCloud(
    http.Client client,
    String baseUrl,
    Map<String, String> headers,
  ) async {
    try {
      final offlineCreatedCats = _userCategories
          .where((c) => _dirtyCategoryIds.contains(c.id) && !_deletedCategoryIds.contains(c.id))
          .toList();
      final offlineMangaCats = _hasDirtyCategoryMutations
          ? Map<String, List<String>>.from(_mangaCategories)
          : const <String, List<String>>{};

      // 1. Download existing cloud categories (cloud is the single source of truth)
      final res = await client
          .get(Uri.parse('$baseUrl/library/categories'), headers: headers)
          .timeout(const Duration(seconds: 6));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final cloudCats = data['categories'] as List<dynamic>?;
        if (cloudCats != null) {
          _userCategories.clear();
          final seenIds = <String>{};
          for (final c in cloudCats) {
            if (c is Map) {
              final cat = CategoryItem.fromJson(Map<String, dynamic>.from(c));
              if (!_deletedCategoryIds.contains(cat.id) && seenIds.add(cat.id)) {
                _userCategories.add(cat);
              }
            }
          }
          for (final localCat in offlineCreatedCats) {
            if (seenIds.add(localCat.id)) {
              _userCategories.add(localCat);
            }
          }
          final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
          await prefs.setBool('shiori_categories_initialized', true);
          await _persistUserCategories();
        }

        final cloudMangaCats = data['mangaCategories'] as Map<String, dynamic>?;
        if (cloudMangaCats != null) {
          final validCatIds = _userCategories.map((c) => c.id).toSet();
          _mangaCategories.clear();
          cloudMangaCats.forEach((mangaId, cats) {
            if (cats is List) {
              if (_deletedMangaIds.contains(mangaId)) return;
              final catList = cats.map((e) => e.toString()).where(validCatIds.contains).toList();
              if (catList.isNotEmpty) {
                _mangaCategories[mangaId] = catList;
              }
            }
          });
          offlineMangaCats.forEach((mangaId, cats) {
            if (_deletedMangaIds.contains(mangaId)) return;
            final validLocal = cats.where(validCatIds.contains).toList();
            if (validLocal.isNotEmpty) {
              final merged = {...?_mangaCategories[mangaId], ...validLocal}.toList();
              _mangaCategories[mangaId] = merged;
            }
          });
          await _persistMangaCategories();
        }
        notifyListeners();
      }

      // 2. Upload current categories and manga mappings to ensure cloud is in sync (#35)
      await client
          .put(
            Uri.parse('$baseUrl/library/categories'),
            headers: headers,
            body: jsonEncode({
              'categories': _userCategories.map((c) => c.toJson()).toList(),
              'mangaCategories': _mangaCategories,
            }),
          )
          .timeout(const Duration(seconds: 6));
      _dirtyCategoryIds.clear();
      _hasDirtyCategoryMutations = false;
    } catch (e) {
      AppLogger.warn('syncCategoriesWithCloud failed', e);
    }
  }

  Future<void> downloadLibraryBookmarks(
    http.Client client,
    String baseUrl,
    Map<String, String> headers, {
    String? Function(String mangaId)? coverFallback,
  }) async {
    try {
      final res = await client
          .get(Uri.parse('$baseUrl/library'), headers: headers)
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final list = (data['items'] as List<dynamic>?) ?? [];
        final itemsToResolveCovers = <String>[];

        for (final e in list) {
          final id = e['mangaId']?.toString() ?? e['id']?.toString() ?? '';
          if (id.isEmpty) continue;
          if (_deletedMangaIds.contains(id)) {
            unawaited(
              client
                  .post(
                    Uri.parse('$baseUrl/library/remove'),
                    headers: headers,
                    body: jsonEncode({'mangaId': id}),
                  )
                  .timeout(const Duration(seconds: 4)),
            );
            continue;
          }
          final source = SourceResolver.resolve(id, e['source']?.toString());
          final cloudCover = e['cover']?.toString() ?? e['coverUrl']?.toString() ?? '';
          final existing = _localLibrary[id] ?? _knownManga[id];
          final fallback = coverFallback?.call(id) ?? '';

          var effectiveCover = (cloudCover.isNotEmpty && !cloudCover.startsWith('file://') && !cloudCover.startsWith('/'))
              ? cloudCover
              : ((existing != null && existing.cover.isNotEmpty && !existing.cover.startsWith('file://') && !existing.cover.startsWith('/'))
                  ? existing.cover
                  : ((fallback.isNotEmpty && !fallback.startsWith('file://') && !fallback.startsWith('/'))
                      ? fallback
                      : (ImageReferers.getResolvedCover(id) ?? '')));
          if (effectiveCover.contains('uploads.mangadex.org/covers/') && !effectiveCover.contains('.512.jpg') && !effectiveCover.contains('.256.jpg')) {
            effectiveCover = '$effectiveCover.512.jpg';
          }

          final cloudDesc = e['description']?.toString() ?? '';
          final cloudStatus = e['status']?.toString() ?? '';
          final cloudType = e['type']?.toString() ?? '';
          final cloudLastCh = e['latestChapter']?.toString() ?? e['lastChapter']?.toString() ?? '';
          final cloudAuthors = (e['authors'] as List<dynamic>?)?.map((a) => a.toString()).toList() ?? const <String>[];
          final cloudTags = (e['tags'] as List<dynamic>?)?.map((t) => t.toString()).toList() ?? const <String>[];
          final cloudYear = e['year']?.toString();

          final m = MangaItem(
            id: id,
            title: () {
              final rawT = e['title']?.toString() ?? '';
              if (rawT.isNotEmpty && rawT != 'Untitled' && !rawT.startsWith('ext:') && rawT != id) {
                return rawT;
              }
              if (existing != null && existing.displayTitle.isNotEmpty && existing.displayTitle != 'Untitled') {
                return existing.displayTitle;
              }
              return MangaItem.cleanTitleFromIdOrSlug(id.isNotEmpty ? id : rawT);
            }(),
            description: cloudDesc.isNotEmpty ? cloudDesc : (existing?.description ?? ''),
            cover: effectiveCover,
            authors: cloudAuthors.isNotEmpty ? cloudAuthors : (existing?.authors ?? const []),
            type: cloudType.isNotEmpty ? cloudType : (existing?.type ?? 'manga'),
            status: cloudStatus.isNotEmpty ? cloudStatus : (existing?.status ?? ''),
            tags: cloudTags.isNotEmpty ? cloudTags : (existing?.tags ?? const []),
            year: cloudYear ?? existing?.year,
            lastChapter: cloudLastCh.isNotEmpty ? cloudLastCh : (existing?.lastChapter ?? ''),
            source: source,
          );
          _localLibrary[m.id] = m;
          _knownManga[m.id] = m;

          if (effectiveCover.isEmpty) {
            itemsToResolveCovers.add(m.id);
          } else {
            ImageReferers.rememberResolvedCover(m.id, effectiveCover);
          }

          if (e['categories'] is List) {
            final validCatIds = _userCategories.map((c) => c.id).toSet();
            final cats = (e['categories'] as List)
                .map((c) => c.toString())
                .where(validCatIds.contains)
                .toList();
            if (cats.isNotEmpty) {
              final existingCats = _mangaCategories[m.id] ?? <String>[];
              final mergedCats = {...existingCats, ...cats}.where(validCatIds.contains).toList();
              if (mergedCats.isNotEmpty) {
                _mangaCategories[m.id] = mergedCats;
              }
            }
          }
        }
        if (LocalDatabase.instance.isAvailable && _localLibrary.isNotEmpty) {
          unawaited(LocalDatabase.instance.upsertMangas(_localLibrary.values));
        }
        await _persistLocalLibrary();
        await _persistMangaCategories();
        notifyListeners();

        if (itemsToResolveCovers.isNotEmpty) {
          unawaited(_backfillMissingCovers(itemsToResolveCovers, client: client, baseUrl: baseUrl, headers: headers));
        }
      }
    } catch (e) {
      AppLogger.warn('downloadLibraryBookmarks failed', e);
    }
  }

  Future<void> _backfillMissingCovers(
    List<String> mangaIds, {
    http.Client? client,
    String? baseUrl,
    Map<String, String>? headers,
  }) async {
    const chunkSize = 4;
    for (var i = 0; i < mangaIds.length; i += chunkSize) {
      final chunk = mangaIds.sublist(
        i,
        (i + chunkSize > mangaIds.length) ? mangaIds.length : i + chunkSize,
      );
      bool chunkUpdated = false;

      await Future.wait(
        chunk.map((id) async {
          try {
            final resolved = await ImageReferers.resolveCoverForManga(id);
            if (resolved != null && resolved.isNotEmpty) {
              final existing = _localLibrary[id];
              if (existing != null) {
                final refreshed = existing.copyWith(cover: resolved);
                _localLibrary[id] = refreshed;
                _knownManga[id] = refreshed;
                chunkUpdated = true;
                if (client != null && baseUrl != null && headers != null) {
                  unawaited(
                    client
                        .post(
                          Uri.parse('$baseUrl/library'),
                          headers: headers,
                          body: jsonEncode({
                            'mangaId': id,
                            'cover': resolved,
                          }),
                        )
                        .timeout(const Duration(seconds: 4))
                        .catchError((_) => http.Response('', 500)),
                  );
                }
              }
            }
          } catch (_) {}
        }),
      );

      if (chunkUpdated) {
        if (LocalDatabase.instance.isAvailable) {
          unawaited(
            LocalDatabase.instance.upsertMangas(
              chunk.map((id) => _localLibrary[id]).whereType<MangaItem>(),
            ),
          );
        }
        await _persistLocalLibrary();
        notifyListeners();
      }
    }
  }

  /// Wipes all local library bookmarks and custom categories from this device (#38)
  Future<void> clearLocalData() async {
    _localLibrary.clear();
    _userCategories.clear();
    _mangaCategories.clear();
    _deletedMangaIds.clear();
    _deletedCategoryIds.clear();
    _dirtyCategoryIds.clear();
    _hasDirtyCategoryMutations = false;
    _localChapters.clear();
    _chapterFetchedAt.clear();
    _cachedUpdatesPayload = {
      'groups': {'Today': [], 'Yesterday': [], 'Earlier': []},
      'items': [],
      'total': 0,
    };
    if (LocalDatabase.instance.isAvailable) {
      await LocalDatabase.instance.clearLibraryTables();
    }
    final prefs = _cachedPrefs ?? await SharedPreferences.getInstance();
    await prefs.remove('shiori_local_library');
    await prefs.remove('shiori_user_categories');
    await prefs.remove('shiori_manga_categories');
    await prefs.remove('shiori_deleted_manga_ids');
    await prefs.remove('shiori_deleted_category_ids');
    await prefs.remove('shiori_categories_initialized');
    await prefs.remove('shiori_local_chapters_v1');
    await prefs.remove('shiori_chapter_fetched_at_v1');
    await prefs.remove('shiori_chapter_fetched_at_v2');
    await prefs.remove('shiori_local_updates_v1');
    _userCategories.addAll(const [
      CategoryItem(id: 'reading', name: 'Reading', order: 0),
      CategoryItem(id: 'completed', name: 'Completed', order: 1),
      CategoryItem(id: 'plan_to_read', name: 'Plan to Read', order: 2),
      CategoryItem(id: 'favorites', name: 'Favorites', order: 3),
    ]);
    notifyListeners();
  }
}
