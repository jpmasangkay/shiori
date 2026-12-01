import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:manga_reader/models/manga_models.dart';
import 'package:manga_reader/services/extension_service.dart';
import 'package:manga_reader/services/http_cache.dart';
import 'package:manga_reader/services/scrapers/html_scraper_utils.dart';
import 'package:manga_reader/widgets/common.dart';

class WebExtensionScraper {
  final http.Client Function() _clientProvider;
  final LruHttpCache? _cache;

  WebExtensionScraper({required this._clientProvider, this._cache});

  http.Client get _client => _clientProvider();

  Future<http.Response> _getCached(
    Uri uri, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final key = uri.toString();
    if (_cache != null) {
      return _cache.deduplicate(key, () async {
        return await _client.get(uri, headers: headers).timeout(timeout);
      });
    }
    return await _client.get(uri, headers: headers).timeout(timeout);
  }

  Future<List<MangaItem>> search(
    MangaExtension ext, {
    String? sourcePkg,
    String? query,
    String? type,
    String order = 'popular',
    int page = 1,
    int limit = 24,
  }) async {
    final effectivePkg = (sourcePkg != null && sourcePkg.isNotEmpty)
        ? sourcePkg
        : ext.pkg;
    String home = ext.homeUrl;
    if (effectivePkg.contains('@') && ext.subSources.isNotEmpty) {
      final sel = effectivePkg.split('@').sublist(1).join('@').toUpperCase();
      final matchSub = ext.subSources
          .where(
            (s) =>
                (s['id'] ?? '').toUpperCase() == sel ||
                (s['lang'] ?? '').toUpperCase() == sel ||
                (s['name'] ?? '').toUpperCase() == sel,
          )
          .firstOrNull;
      if (matchSub != null && (matchSub['baseUrl'] ?? '').startsWith('http')) {
        home = matchSub['baseUrl']!;
      }
    }
    if (home.isEmpty) return [];

    try {
      final base = home.endsWith('/')
          ? home.substring(0, home.length - 1)
          : home;
      final referer = '$base/';
      final candidateUrls = <String>[];
      if (query != null && query.trim().isNotEmpty) {
        final q = Uri.encodeComponent(query.trim());
        final cleanQ = Uri.encodeComponent(
          query.trim().replaceAll(RegExp(r'[:"!?,\-_]'), ' ').replaceAll("'", ' ').replaceAll(RegExp(r'\s+'), ' ').trim(),
        );
        candidateUrls.addAll([
          if (page > 1)
            '$base/page/$page/?s=$q&post_type=wp-manga'
          else
            '$base/?s=$q&post_type=wp-manga',
          if (page > 1) '$base/page/$page/?s=$q' else '$base/?s=$q',
          '$base/search/data?limit=$limit&offset=${(page - 1) * limit}&text=$q&sort=Best%20Match&order=Descending&display_mode=Full%20Display',
          '$base/manga/?s=$q&page=$page',
          '$base/search?q=$q',
          '$base/search?query=$q',
          '$base/search?keyword=$q',
          '$base/search?word=$q',
          '$base/search?key=$q',
          '$base/series/?search=$q',
          '$base/manga/?title=$q',
          '$base/comics?search=$q',
          '$base/browse?search=$q',
          if (cleanQ != q && cleanQ.isNotEmpty) ...[
            '$base/?s=$cleanQ',
            '$base/search/data?limit=$limit&offset=${(page - 1) * limit}&text=$cleanQ&sort=Best%20Match&order=Descending&display_mode=Full%20Display',
            '$base/search?q=$cleanQ',
            '$base/search?keyword=$cleanQ',
          ],
        ]);
      } else if (order == 'latest') {
        candidateUrls.addAll([
          if (type != null && type.isNotEmpty && type != 'all') ...[
            '$base/genres/$type/page/$page/?m_orderby=latest',
            '$base/genre/$type/page/$page/?m_orderby=latest',
          ],
          '$base/manga/?page=$page&order=update',
          if (page > 1)
            '$base/page/$page/?s=&post_type=wp-manga&m_orderby=latest'
          else
            '$base/?s=&post_type=wp-manga&m_orderby=latest',
          if (page > 1) '$base/page/$page/' else base,
        ]);
      } else {
        candidateUrls.addAll([
          if (type != null && type.isNotEmpty && type != 'all') ...[
            '$base/genres/$type/page/$page/?m_orderby=views',
            '$base/genre/$type/page/$page/?m_orderby=views',
          ],
          '$base/manga/?page=$page&order=popular',
          if (page > 1)
            '$base/page/$page/?s=&post_type=wp-manga&m_orderby=views'
          else
            '$base/?s=&post_type=wp-manga&m_orderby=views',
          if (page > 1) '$base/page/$page/' else base,
        ]);
      }

      const invalidTitles = {
        'home',
        'about',
        'privacy',
        'privacy policy',
        'contact',
        'contact us',
        'dmca',
        'terms',
        'terms of service',
        'login',
        'sign in',
        'register',
        'sign up',
        'discord',
        'telegram',
        'twitter',
        'facebook',
        'donate',
        'bookmark',
        'history',
        'popular',
        'latest',
        'search',
        'manga list',
        'all manga',
        'genre',
        'genres',
        'tags',
        'news',
        'read more',
        'next',
        'prev',
      };

      final trimmedQuery = query?.trim() ?? '';
      for (final url in candidateUrls) {
        http.Response res;
        try {
          res = await _getCached(
            Uri.parse(url),
            headers: {
              'User-Agent':
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
              'Accept':
                  'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
              'Referer': referer,
              if (url.contains('/search/data')) 'HX-Request': 'true',
            },
            timeout: const Duration(seconds: 10),
          );
        } catch (_) {
          continue;
        }
        if (res.statusCode != 200) continue;

        final html = res.body;
        final items = <MangaItem>[];
        final seenUrls = <String>{};

        void tryAddItem(String rawHref, String titleHint, String coverHint) {
          var itemUrl = rawHref.trim();
          if (itemUrl.isEmpty ||
              itemUrl == '#' ||
              itemUrl == base ||
              itemUrl == '$base/') {
            return;
          }
          if (itemUrl.startsWith('javascript:') ||
              itemUrl.startsWith('mailto:')) {
            return;
          }
          final lowerHref = itemUrl.toLowerCase();
          if (lowerHref.contains('/wp-login') ||
              lowerHref.contains('/genre/') ||
              lowerHref.contains('/tag/') ||
              lowerHref.contains('/author/') ||
              lowerHref.contains('discord.gg') ||
              lowerHref.contains('discord.com') ||
              lowerHref.contains('/invite/') ||
              lowerHref.contains('twitter.com') ||
              lowerHref.contains('x.com') ||
              lowerHref.contains('t.me/') ||
              lowerHref.contains('telegram.me') ||
              lowerHref.contains('patreon.com') ||
              lowerHref.contains('ko-fi.com') ||
              lowerHref.contains('facebook.com') ||
              lowerHref.contains('reddit.com') ||
              lowerHref.contains('instagram.com') ||
              lowerHref.contains('tiktok.com') ||
              lowerHref.contains('youtube.com') ||
              RegExp(
                r'(?:chapter|ch-|episode|ep-)\d',
                caseSensitive: false,
              ).hasMatch(lowerHref)) {
            return;
          }
          if (titleHint.trim().isEmpty && coverHint.trim().isEmpty) {
            return;
          }
          if (!itemUrl.startsWith('http')) {
            itemUrl = itemUrl.startsWith('/')
                ? '$base$itemUrl'
                : '$base/$itemUrl';
          }
          if (!seenUrls.add(itemUrl)) return;

          var title = HtmlScraperUtils.unescapeHtml(
            titleHint
                .replaceAll(RegExp(r'<[^>]*>'), ' ')
                .replaceAll(RegExp(r'\s+'), ' ')
                .trim(),
          );
          if (title.isEmpty) {
            final slug =
                Uri.tryParse(
                  itemUrl,
                )?.pathSegments.where((s) => s.isNotEmpty).lastOrNull ??
                '';
            title = slug.replaceAll('-', ' ').replaceAll('_', ' ');
          }
          final lowerTitle = title.toLowerCase().trim();
          if (title.isEmpty || invalidTitles.contains(lowerTitle)) return;

          final combined = '$lowerTitle $itemUrl ${effectivePkg.toLowerCase()}';
          String itemType = 'manga';
          if (combined.contains('manhwa') ||
              combined.contains('manwha') ||
              combined.contains('webtoon') ||
              combined.contains('korean') ||
              effectivePkg.contains('asura') ||
              effectivePkg.contains('flame') ||
              effectivePkg.contains('reaper') ||
              effectivePkg.contains('void') ||
              effectivePkg.contains('cosmic')) {
            itemType = 'manhwa';
          } else if (combined.contains('manhua') ||
              combined.contains('chinese') ||
              effectivePkg.contains('colamanga') ||
              effectivePkg.contains('bilibili') ||
              effectivePkg.contains('baozimh')) {
            itemType = 'manhua';
          } else if (type != null && type != 'all') {
            itemType = type;
          }

          items.add(
            MangaItem(
              id: 'ext:$effectivePkg:${Uri.encodeComponent(itemUrl)}',
              title: title,
              cover: coverHint,
              type: itemType,
              source: effectivePkg,
            ),
          );
        }

        final linkBlockRegex = RegExp(
          r'''<a\s+[^>]*href=["']([^"']+)["']([^>]*)>((?:(?!</a>)[\s\S])*?)</a>''',
          caseSensitive: false,
        );
        for (final m in linkBlockRegex.allMatches(html)) {
          final href = m.group(1) ?? '';
          final aAttrs = m.group(2) ?? '';
          final innerHtml = m.group(3) ?? '';

          String coverUrl = '';
          final imgTagMatch = RegExp(
            r'<img\b[^>]*>',
            caseSensitive: false,
          ).firstMatch(innerHtml);
          if (imgTagMatch != null) {
            coverUrl = HtmlScraperUtils.extractImgFromTag(
              imgTagMatch.group(0)!,
              baseUrl: base,
              referer: referer,
            );
          }
          if (coverUrl.isEmpty) {
            final bgMatch = RegExp(
              r'''url\(["']?([^"')]+)["']?\)''',
              caseSensitive: false,
            ).firstMatch('$aAttrs $innerHtml');
            if (bgMatch != null) {
              coverUrl = HtmlScraperUtils.normalizeImgUrl(
                bgMatch.group(1),
                baseUrl: base,
                referer: referer,
              );
            }
          }
          if (coverUrl.isEmpty) continue;
          final lowerCover = coverUrl.toLowerCase();
          if (lowerCover.contains('logo') ||
              lowerCover.contains('avatar') ||
              lowerCover.contains('favicon') ||
              lowerCover.contains('banner')) {
            continue;
          }

          final titleAttrMatch =
              RegExp(
                r'''title=["']([^"']+)["']''',
                caseSensitive: false,
              ).firstMatch(aAttrs) ??
              (imgTagMatch != null
                  ? (RegExp(
                          r'''alt=["']([^"']+)["']''',
                          caseSensitive: false,
                        ).firstMatch(imgTagMatch.group(0)!) ??
                        RegExp(
                          r'''title=["']([^"']+)["']''',
                          caseSensitive: false,
                        ).firstMatch(imgTagMatch.group(0)!))
                  : null);
          final titleHint = titleAttrMatch?.group(1) ?? innerHtml;
          tryAddItem(href, titleHint, coverUrl);
          if (items.length >= limit) break;
        }

        if (items.isEmpty) {
          final cardRegex = RegExp(
            r'''<div[^>]*class=["'][^"']*(?:page-item-detail|c-tabs-item__content|bsx|utao|manga-item|serie-card|story-item|list-story-item|book-item|thumb-item-w|item-comic|manga-box|box-comic|unit|flexbox3|listupd)[^"']*["'][^>]*>([\s\S]*?)</div>\s*</div>''',
            caseSensitive: false,
          );
          for (final cm in cardRegex.allMatches(html)) {
            final block = cm.group(1) ?? '';
            final hrefMatch = RegExp(
              r'''<a\s+[^>]*href=["']([^"']+)["']([^>]*)>([\s\S]*?)</a>''',
              caseSensitive: false,
            ).firstMatch(block);
            if (hrefMatch == null) continue;
            final imgMatch = RegExp(
              r'<img\b[^>]*>',
              caseSensitive: false,
            ).firstMatch(block);
            var coverUrl = imgMatch != null
                ? HtmlScraperUtils.extractImgFromTag(
                    imgMatch.group(0)!,
                    baseUrl: base,
                    referer: referer,
                  )
                : '';
            if (coverUrl.isEmpty) {
              final bgMatch = RegExp(
                r'''url\(["']?([^"')]+)["']?\)''',
                caseSensitive: false,
              ).firstMatch(block);
              coverUrl = HtmlScraperUtils.normalizeImgUrl(
                bgMatch?.group(1),
                baseUrl: base,
                referer: referer,
              );
            }
            final titleMatch =
                RegExp(
                  r'''<(?:h3|h4|h5|div)[^>]*class=["'][^"']*(?:post-title|tt|title)[^"']*["'][^>]*>([\s\S]*?)</(?:h3|h4|h5|div)>''',
                  caseSensitive: false,
                ).firstMatch(block) ??
                RegExp(
                  r'''title=["']([^"']+)["']''',
                  caseSensitive: false,
                ).firstMatch(hrefMatch.group(2) ?? '');
            tryAddItem(
              hrefMatch.group(1) ?? '',
              titleMatch?.group(1) ?? hrefMatch.group(3) ?? '',
              coverUrl,
            );
            if (items.length >= limit) break;
          }
        }

        if (items.isNotEmpty) {
          var finalItems = items;
          if (trimmedQuery.isNotEmpty) {
            final scored = <({MangaItem item, int score})>[];
            for (final item in items) {
              final score = _searchRelevanceScore(trimmedQuery, item.title, item.id);
              if (score > 0) {
                scored.add((item: item, score: score));
              }
            }
            // If none of the scraped cards match the query at all, this URL likely ignored
            // the search parameter and returned an unrelated homepage — skip to next candidate!
            if (scored.isEmpty) continue;
            scored.sort((a, b) => b.score.compareTo(a.score));
            finalItems = scored.map((e) => e.item).take(limit).toList();
          }

          final missingIndices = <int>[
            for (var i = 0; i < finalItems.length; i++)
              if (finalItems[i].cover.isEmpty) i,
          ];
          if (missingIndices.isNotEmpty) {
            await Future.wait(
              missingIndices.take(6).map((idx) async {
                try {
                  final m = finalItems[idx];
                  final actual = m.id.split(':').sublist(2).join(':');
                  final detailed = await getManga(
                    effectivePkg,
                    actual,
                    ext: ext,
                  );
                  if (detailed.cover.isNotEmpty) {
                    finalItems[idx] = MangaItem(
                      id: m.id,
                      title: m.title,
                      cover: detailed.cover,
                      type: m.type,
                      source: m.source,
                    );
                  }
                } catch (_) {}
              }),
            );
          }
          return finalItems;
        }
      }
    } catch (e) {
      debugPrint('WebExtension search error for $effectivePkg: $e');
    }
    return [];
  }

  static const Set<String> _stopWords = {
    'the',
    'of',
    'and',
    'in',
    'to',
    'a',
    'an',
    'is',
    'on',
    'at',
    'by',
    'for',
    'no',
    'wa',
    'ga',
    'wo',
    'ni',
  };

  static int _searchRelevanceScore(String query, String title, String idOrUrl) {
    String norm(String s) => s
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\u3040-\u30ff\u4e00-\u9fff\uac00-\ud7af]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    final normQuery = norm(query);
    if (normQuery.isEmpty) return 1;

    final normTitle = norm(title);
    String decodedUrl = idOrUrl;
    try {
      decodedUrl = Uri.decodeComponent(idOrUrl);
    } catch (_) {}
    final normUrl = norm(decodedUrl.split('/').last);
    final combined = '$normTitle $normUrl';

    if (normTitle == normQuery) return 120;
    if (normTitle.contains(normQuery)) return 100;
    if (normUrl.contains(normQuery)) return 90;

    final allTokens = normQuery.split(' ').where((t) => t.isNotEmpty).toList();
    if (allTokens.isEmpty) return 0;

    final significant = allTokens.where((t) => t.length >= 2 && !_stopWords.contains(t)).toList();
    final tokens = significant.isNotEmpty ? significant : allTokens;

    int matchedTitle = 0;
    int matchedAny = 0;
    bool hasDistinctiveMatch = false;
    final allShort = tokens.every((t) => t.length < 3);

    for (final token in tokens) {
      if (normTitle.contains(token)) {
        matchedTitle++;
        matchedAny++;
        if (allShort || token.length >= 3) hasDistinctiveMatch = true;
      } else if (combined.contains(token)) {
        matchedAny++;
        if (allShort || token.length >= 3) hasDistinctiveMatch = true;
      }
    }

    if (matchedAny == 0 || !hasDistinctiveMatch) return 0;
    if (matchedAny == tokens.length) return 75 + matchedTitle * 5;

    final minRequired = tokens.length <= 2 ? 1 : (tokens.length + 1) ~/ 2;
    if (matchedAny < minRequired) return 0;

    return 20 + matchedTitle * 15 + matchedAny * 10;
  }

  Future<MangaItem> getManga(
    String pkg,
    String actualId, {
    MangaExtension? ext,
  }) async {
    final seriesUrl = Uri.decodeComponent(actualId);
    final normSeriesUrl = (!seriesUrl.startsWith('http') && !seriesUrl.startsWith('/'))
        ? '/$seriesUrl'
        : seriesUrl;
    final parsedUri = Uri.tryParse(normSeriesUrl);
    final origin =
        (parsedUri != null && parsedUri.hasScheme && parsedUri.host.isNotEmpty)
        ? '${parsedUri.scheme}://${parsedUri.host}'
        : (ext?.homeUrl ?? '');
    final targetUrl = (normSeriesUrl.startsWith('/') && origin.isNotEmpty)
        ? (origin.endsWith('/')
            ? '${origin.substring(0, origin.length - 1)}$normSeriesUrl'
            : '$origin$normSeriesUrl')
        : normSeriesUrl;
    final referer = origin.isNotEmpty
        ? (origin.endsWith('/') ? origin : '$origin/')
        : null;

    try {
      final res = await _getCached(
        Uri.parse(targetUrl),
        headers: {
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
          'Accept':
              'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'Referer': ?referer,
        },
        timeout: const Duration(seconds: 10),
      );

      if (res.statusCode == 200) {
        final html = res.body;

        final h1Match = RegExp(
          r'<h1[^>]*>([\s\S]*?)</h1>',
          caseSensitive: false,
        ).firstMatch(html);
        final rawTitle =
            h1Match?.group(1)?.replaceAll(RegExp(r'<[^>]*>'), '').trim() ?? '';
        final title = HtmlScraperUtils.unescapeHtml(
          rawTitle.isNotEmpty ? rawTitle : (ext?.name ?? 'Series'),
        );

        final descMatch =
            RegExp(
              r'''<div[^>]*class=["'][^"']*(?:description|synopsis|summary|entry-content)[^"']*["'][^>]*>([\s\S]*?)</div>''',
              caseSensitive: false,
            ).firstMatch(html) ??
            RegExp(
              r'''<p[^>]*class=["'][^"']*(?:description|synopsis|summary)[^"']*["'][^>]*>([\s\S]*?)</p>''',
              caseSensitive: false,
            ).firstMatch(html) ??
            RegExp(
              r'''<meta[^>]+(?:property=["']og:description["']|name=["']description["'])[^>]+content=["']([^"']+)["']''',
              caseSensitive: false,
            ).firstMatch(html);
        final desc = HtmlScraperUtils.unescapeHtml(
          descMatch?.group(1)?.replaceAll(RegExp(r'<[^>]*>'), '').trim() ?? '',
        );

        String coverUrl = '';
        final coverContainerMatch = RegExp(
          r'''<(?:div|figure)[^>]*class=["'][^"']*(?:summary_image|thumb|cover|poster|seriestucon)[^"']*["'][^>]*>[\s\S]*?(<img\b[^>]*>)''',
          caseSensitive: false,
        ).firstMatch(html);
        if (coverContainerMatch != null) {
          coverUrl = HtmlScraperUtils.extractImgFromTag(
            coverContainerMatch.group(1)!,
            baseUrl: origin,
            referer: referer,
          );
        }
        if (coverUrl.isEmpty) {
          final coverImgMatch = RegExp(
            r'''<img\b[^>]*class=["'][^"']*(?:thumb|cover|poster|wp-post-image)[^"']*["'][^>]*>''',
            caseSensitive: false,
          ).firstMatch(html);
          if (coverImgMatch != null) {
            coverUrl = HtmlScraperUtils.extractImgFromTag(
              coverImgMatch.group(0)!,
              baseUrl: origin,
              referer: referer,
            );
          }
        }
        if (coverUrl.isEmpty) {
          final ogMatch =
              RegExp(
                r'''<meta[^>]+(?:property=["']og:image["']|name=["']twitter:image["'])[^>]+content=["']([^"']+)["']''',
                caseSensitive: false,
              ).firstMatch(html) ??
              RegExp(
                r'''<meta[^>]+content=["']([^"']+)["'][^>]+(?:property=["']og:image["']|name=["']twitter:image["'])''',
                caseSensitive: false,
              ).firstMatch(html);
          coverUrl = HtmlScraperUtils.normalizeImgUrl(
            ogMatch?.group(1),
            baseUrl: origin,
            referer: referer,
          );
        }

        final mangaId = 'ext:$pkg:$actualId';
        if (coverUrl.isNotEmpty) {
          ImageReferers.rememberResolvedCover(mangaId, coverUrl);
        }

        return MangaItem(
          id: mangaId,
          title: title,
          description: desc,
          cover: coverUrl,
          source: pkg,
        );
      }
    } catch (e) {
      debugPrint('WebExtension getManga error: $e');
    }

    return MangaItem(
      id: 'ext:$pkg:$actualId',
      title: ext?.name ?? 'Series',
      source: pkg,
    );
  }

  Future<List<ChapterItem>> getChapters(
    String pkg,
    String actualId, {
    MangaExtension? ext,
  }) async {
    final seriesUrl = Uri.decodeComponent(actualId);
    final normSeriesUrl = (!seriesUrl.startsWith('http') && !seriesUrl.startsWith('/'))
        ? '/$seriesUrl'
        : seriesUrl;
    final parsedUri = Uri.tryParse(normSeriesUrl);
    final origin =
        (parsedUri != null && parsedUri.hasScheme && parsedUri.host.isNotEmpty)
        ? '${parsedUri.scheme}://${parsedUri.host}'
        : (ext?.homeUrl ?? '');
    final targetUrl = (normSeriesUrl.startsWith('/') && origin.isNotEmpty)
        ? (origin.endsWith('/')
            ? '${origin.substring(0, origin.length - 1)}$normSeriesUrl'
            : '$origin$normSeriesUrl')
        : normSeriesUrl;
    final targetUri = Uri.tryParse(targetUrl);
    final referer = origin.isNotEmpty
        ? (origin.endsWith('/') ? origin : '$origin/')
        : null;

    List<ChapterItem> parseHtmlChapters(String html) {
      final chapterRegex = RegExp(
        r'''<a\s+[^>]*href=["']([^"']*(?:chapter|ch-|episode|ep-|chap-)[^"']*)["'][^>]*>((?:(?!</a>)[\s\S])*?)</a>''',
        caseSensitive: false,
      );
      final list = <ChapterItem>[];
      final seen = <String>{};
      for (final m in chapterRegex.allMatches(html)) {
        var chUrl = (m.group(1) ?? '').trim();
        final rawText = HtmlScraperUtils.unescapeHtml(
          (m.group(2) ?? '')
              .replaceAll(RegExp(r'<[^>]*>'), ' ')
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim(),
        );
        if (chUrl.isEmpty ||
            chUrl.startsWith('#') ||
            chUrl.startsWith('javascript:')) {
          continue;
        }
        if (!chUrl.startsWith('http')) {
          final effectiveHost = targetUri != null &&
                  targetUri.hasScheme &&
                  targetUri.host.isNotEmpty
              ? '${targetUri.scheme}://${targetUri.host}'
              : origin;
          chUrl = chUrl.startsWith('/')
              ? '$effectiveHost$chUrl'
              : '$effectiveHost/$chUrl';
        }
        if (!seen.add(chUrl)) continue;
        final numMatch =
            RegExp(
              r'(?:chapter|episode|ch\.?|ep\.?|chap\.?)\s*([\d\.]+)',
              caseSensitive: false,
            ).firstMatch(rawText) ??
            RegExp(
              r'(?:chapter|ch|ep)[-_]([\d\.]+)',
              caseSensitive: false,
            ).firstMatch(chUrl);
        final chNum = numMatch?.group(1);
        list.add(
          ChapterItem(
            id: 'ext:$pkg:${Uri.encodeComponent(chUrl)}',
            number: chNum,
            title: rawText.isNotEmpty
                ? rawText
                : (chNum != null ? 'Chapter $chNum' : 'Chapter'),
            group: ext?.name ?? 'Web',
            source: pkg,
          ),
        );
      }
      return list;
    }

    try {
      final res = await _getCached(
        Uri.parse(targetUrl),
        headers: {
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
          'Accept':
              'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'Referer': ?referer,
        },
        timeout: const Duration(seconds: 10),
      );

      if (res.statusCode == 200) {
        final directList = parseHtmlChapters(res.body);

        // Check for HTMX / deferred full chapter list endpoints (e.g. WeebCentral's
        // "Show All Chapters" hx-get=".../series/<id>/full-chapter-list"), which hide
        // middle chapters from the initial series page HTML.
        String? fullChapterListUrl;
        final hxFullMatch = RegExp(
          r'''(?:hx-get|href)=["']([^"']*full-chapter-list[^"']*)["']''',
          caseSensitive: false,
        ).firstMatch(res.body);
        if (hxFullMatch != null) {
          final rawFull = hxFullMatch.group(1)!.trim();
          if (rawFull.startsWith('http://') || rawFull.startsWith('https://')) {
            fullChapterListUrl = rawFull;
          } else if (origin.isNotEmpty) {
            fullChapterListUrl = rawFull.startsWith('/')
                ? '$origin$rawFull'
                : '$origin/$rawFull';
          }
        } else if (directList.isEmpty ||
            res.body.toLowerCase().contains('show all chapters')) {
          if (targetUri != null &&
              targetUri.pathSegments.length >= 2 &&
              targetUri.pathSegments[0].toLowerCase() == 'series' &&
              origin.isNotEmpty) {
            fullChapterListUrl =
                '$origin/series/${targetUri.pathSegments[1]}/full-chapter-list';
          } else if (directList.isEmpty) {
            fullChapterListUrl =
                '${targetUrl.endsWith('/') ? targetUrl : '$targetUrl/'}full-chapter-list';
          }
        }

        if (fullChapterListUrl != null && fullChapterListUrl.isNotEmpty) {
          try {
            final fRes = await _getCached(
              Uri.parse(fullChapterListUrl),
              headers: {
                'User-Agent':
                    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
                'Accept':
                    'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
                'HX-Request': 'true',
                'Referer': targetUrl,
              },
              timeout: const Duration(seconds: 10),
            );
            if (fRes.statusCode == 200) {
              final fList = parseHtmlChapters(fRes.body);
              if (fList.length > directList.length) return fList;
            }
          } catch (_) {}
        }

        if (directList.isNotEmpty) return directList;

        final ajaxUrl =
            '${targetUrl.endsWith('/') ? targetUrl : '$targetUrl/'}ajax/chapters/';
        try {
          final ajaxRes = await _client
              .post(
                Uri.parse(ajaxUrl),
                headers: {
                  'User-Agent':
                      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
                  'X-Requested-With': 'XMLHttpRequest',
                  'Referer': targetUrl,
                },
              )
              .timeout(const Duration(seconds: 8));
          if (ajaxRes.statusCode == 200 && ajaxRes.body.isNotEmpty) {
            final ajaxList = parseHtmlChapters(ajaxRes.body);
            if (ajaxList.isNotEmpty) return ajaxList;
          }
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('WebExtension getChapters error: $e');
    }
    return [];
  }

  Future<ChapterPages> getChapterPages(
    String pkg,
    String actualChapterId, {
    MangaExtension? ext,
  }) async {
    final chapterUrl = Uri.decodeComponent(actualChapterId);
    final normChapterUrl = (!chapterUrl.startsWith('http') && !chapterUrl.startsWith('/'))
        ? '/$chapterUrl'
        : chapterUrl;
    final parsedUri = Uri.tryParse(normChapterUrl);
    final origin =
        (parsedUri != null && parsedUri.hasScheme && parsedUri.host.isNotEmpty)
        ? '${parsedUri.scheme}://${parsedUri.host}'
        : (ext?.homeUrl ?? '');
    final targetChapterUrl = (normChapterUrl.startsWith('/') && origin.isNotEmpty)
        ? (origin.endsWith('/')
            ? '${origin.substring(0, origin.length - 1)}$normChapterUrl'
            : '$origin$normChapterUrl')
        : normChapterUrl;
    final referer = origin.isNotEmpty
        ? (origin.endsWith('/') ? origin : '$origin/')
        : null;

    try {
      final res = await _client
          .get(
            Uri.parse(targetChapterUrl),
            headers: {
              'User-Agent':
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
              'Accept':
                  'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
              'Referer': ?referer,
            },
          )
          .timeout(const Duration(seconds: 12));

      if (res.statusCode == 200) {
        final html = res.body;
        final pagesList = <String>[];
        final seen = <String>{};

        final tsReaderMatch = RegExp(
          r'ts_reader\.run\((\{[\s\S]*?\})\)\s*;?',
          caseSensitive: false,
        ).firstMatch(html);
        if (tsReaderMatch != null) {
          final jsonBlock = tsReaderMatch.group(1)!;
          final imagesArrMatch = RegExp(
            r'"images"\s*:\s*\[([\s\S]*?)\]',
          ).firstMatch(jsonBlock);
          if (imagesArrMatch != null) {
            for (final um in RegExp(
              r'"([^"]+)"',
            ).allMatches(imagesArrMatch.group(1)!)) {
              final rawImg = um.group(1)!.replaceAll(r'\/', '/');
              final u = HtmlScraperUtils.normalizeImgUrl(
                rawImg,
                baseUrl: origin,
                referer: referer,
              );
              if (u.isNotEmpty && seen.add(u)) pagesList.add(u);
            }
          }
        }

        if (pagesList.isEmpty) {
          final preloadMatch = RegExp(
            r'(?:chapter_preloaded_images|var\s+thzq)\s*=\s*\[([\s\S]*?)\]',
            caseSensitive: false,
          ).firstMatch(html);
          if (preloadMatch != null) {
            for (final um in RegExp(
              r'''["']([^"']+)["']''',
            ).allMatches(preloadMatch.group(1)!)) {
              final rawImg = um.group(1)!.replaceAll(r'\/', '/');
              final u = HtmlScraperUtils.normalizeImgUrl(
                rawImg,
                baseUrl: origin,
                referer: referer,
              );
              if (u.isNotEmpty && seen.add(u)) pagesList.add(u);
            }
          }
        }

        if (pagesList.isEmpty) {
          final readerSectionMatch = RegExp(
            r'''<div[^>]*(?:id=["']readerarea["']|class=["'][^"']*(?:reading-content|chapter-content|vung-doc|container-chapter-reader)[^"']*["'])[^>]*>([\s\S]*?)</div>\s*</div>''',
            caseSensitive: false,
          ).firstMatch(html);
          final targetHtml = readerSectionMatch?.group(1) ?? html;
          final imgTags = RegExp(
            r'<img\b[^>]*>',
            caseSensitive: false,
          ).allMatches(targetHtml);
          for (final m in imgTags) {
            final u = HtmlScraperUtils.extractImgFromTag(
              m.group(0)!,
              baseUrl: origin,
              referer: referer,
            );
            if (u.isEmpty) continue;
            final lower = u.toLowerCase();
            if (lower.contains('logo') ||
                lower.contains('banner') ||
                lower.contains('avatar') ||
                lower.contains('favicon') ||
                lower.contains('icon') ||
                lower.contains('gravatar')) {
              continue;
            }
            if (seen.add(u)) {
              pagesList.add(u);
            }
          }
        }

        if (pagesList.isNotEmpty) {
          return ChapterPages(
            chapterId: 'ext:$pkg:$actualChapterId',
            pages: pagesList,
            dataSaver: pagesList,
          );
        }
      }
    } catch (e) {
      debugPrint('WebExtension getChapterPages error: $e');
    }
    throw Exception('Failed to load chapter pages from $pkg');
  }
}
