import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

import 'atomic_file.dart';
import 'companion_assets.dart';
import 'companion_assets_mirror.dart';
import 'library_changes_notes.dart';
import 'semantic_search_assets.dart';

/// נכס של release. [path] יחסי לשורש המראה (`mirror/`), עם `/`; `null` בנכס
/// היסטורי — מטא-נתונים בלבד, שהכונן אינו מחזיק ואינו עונה עליו.
class MirrorApiAsset {
  const MirrorApiAsset({
    required this.name,
    required this.size,
    required this.path,
    this.sha256,
    this.id,
    this.updatedAt,
  });

  final String name;
  final int size;
  final String? path;
  final String? sha256;
  final int? id;
  final String? updatedAt;
}

class MirrorApiRelease {
  const MirrorApiRelease({
    required this.tag,
    required this.prerelease,
    required this.publishedAt,
    required this.assets,
  });

  final String tag;
  final bool prerelease;
  final String? publishedAt;
  final List<MirrorApiAsset> assets;
}

/// טביעה של הקובץ שממנו נגזר מאגר; נרשמת תחת `source.<key>` באינדקס.
class MirrorApiSource {
  const MirrorApiSource({
    required this.key,
    required this.size,
    required this.sha256,
  });

  final String key;
  final int size;
  final String sha256;
}

/// קובץ שהמראה עונה עליו לפי כתובתו בלבד, בלי להיות נכס של release.
class MirrorApiFile {
  const MirrorApiFile({
    required this.url,
    required this.path,
    required this.size,
    this.sha256,
  });

  final String url;
  final String path;
  final int size;
  final String? sha256;
}

/// release וקטורים, ותג release הספרייה שהוא מצטרף אליו.
typedef MirrorApiVectors = ({String libraryTag, MirrorApiRelease release});

/// מה שנגזר מקובץ אחד בכונן: מאגרים, קבצים חופשיים וטביעות המקורות.
class MirrorApiDerived {
  const MirrorApiDerived({
    this.repositories = const [],
    this.vectors = const [],
    this.files = const [],
    this.sources = const [],
  });

  final List<MirrorApiRepository> repositories;
  final List<MirrorApiVectors> vectors;
  final List<MirrorApiFile> files;
  final List<MirrorApiSource> sources;
}

/// מאגר GitHub שהמראה עונה במקומו. [releases] בסדר שייכתב.
class MirrorApiRepository {
  const MirrorApiRepository({
    required this.slug,
    required this.releases,
    this.latest,
    this.source,
  });

  final String slug;
  final List<MirrorApiRelease> releases;
  final String? latest;
  final MirrorApiSource? source;
}

/// כותב את התיאור הסטטי, בצורת GitHub API, שאוצריא קוראת מהכונן
/// (`otzaria://library/update-from-mirror`): `otzaria-mirror-api.json`
/// ו-`api/<owner>/<repo>/releases.json` בשורש המראה.
class MirrorApiIndexWriter {
  const MirrorApiIndexWriter({
    required this.mirrorRoot,
    this.onLog,
    @visibleForTesting this.deleteFile,
  });

  /// תיקיית `mirror/` — האב של `library/`.
  final String mirrorRoot;
  final void Function(String message)? onLog;
  final Future<void> Function(File file)? deleteFile;

  static const String indexFileName = 'otzaria-mirror-api.json';
  static const String libraryRepositorySlug = 'Otzaria/SeforimLibrary';
  static const String librarySourceKey = 'libraryReleases';
  static const String companionsSourceKey = 'companionsManifest';
  static const String changesSourceKey = 'changesNotes';
  static const String semanticSourceKey = 'semanticManifest';
  static const String semanticFolder = 'semantic';
  static const String keyedSourceKey = 'keyedVectors';
  static const String talmudRepositorySlug = 'Otzaria/otzaria-library';
  static const String catalogRepositorySlug = 'Otzaria/otzar-HB_catalog';
  static const String dictionaryRepositorySlug = 'Otzaria/SeforimMagicIndexer';
  static const String biographiesRepositorySlug =
      'Otzaria/toldot-gedolei-yisrael';
  static const String authorLinksUrl =
      'https://raw.githubusercontent.com/Otzaria/otzaria-library/main/'
      '${CompanionAssetsMirror.biographyLinksFileName}';
  static const int formatVersion = 1;
  static const int _maxUnsizedJsonBytes = 1024 * 1024;
  static const int _maxJsonBytes = 16 * 1024 * 1024;
  static const int _maxVectorsManifestBytes = 16 * 1024 * 1024;

  static final RegExp _slug = RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$');
  static final RegExp _sha256 = RegExp(r'^[0-9a-f]{64}$');

  // Otzaria joins these names into its download path and reads a single
  // segment straight from the drive.
  static final RegExp _plainName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._+-]*$');

  String get _indexPath => p.join(mirrorRoot, indexFileName);

  static String releasesPathOf(String slug) => 'api/$slug/releases.json';

  static String _librarySourcePath(String mirrorRoot) => p.join(
    mirrorRoot,
    'library',
    LocalMirrorLibraryReleaseClient.manifestFileName,
  );

  static String _companionsSourcePath(String mirrorRoot) =>
      p.join(mirrorRoot, 'companions', CompanionMirrorManifest.fileName);

  static String _semanticSourcePath(String mirrorRoot) =>
      p.join(mirrorRoot, semanticFolder, SemanticSearchAssets.manifestFileName);

  static File _keyedSourceFile(String mirrorRoot) => File(
    p.join(
      mirrorRoot,
      KeyedMirrorRecord.folderName,
      KeyedMirrorRecord.fileName,
    ),
  );

  static Future<List<int>?> _keyedSource(String root) => _optionalSource(
    root,
    _keyedSourceFile(root),
    validate: KeyedMirrorRecord.fromJson,
  );

  static MirrorApiSource _fingerprint(String key, List<int> bytes) =>
      MirrorApiSource(
        key: key,
        size: bytes.length,
        sha256: sha256.convert(bytes).toString(),
      );

  /// `true` רק אם האינדקס נגזר ממה שבכונן עכשיו (ספרייה, נלווים, חיפוש חכם
  /// והערות). [mirrorRoot] היא `mirror/`; קורא קבצים בלבד ואינו זורק.
  static Future<bool> isCurrent(String mirrorRoot) async {
    try {
      final index = jsonDecode(
        utf8.decode(
          await _readJson(mirrorRoot, File(p.join(mirrorRoot, indexFileName))),
        ),
      );
      if (index case {
        'formatVersion': MirrorApiIndexWriter.formatVersion,
        'source': final Map<String, dynamic> recorded,
      }) {
        final current = {
          librarySourceKey: _fingerprint(
            librarySourceKey,
            await _readJson(mirrorRoot, File(_librarySourcePath(mirrorRoot))),
          ),
          if (await _companionsSource(mirrorRoot) case final bytes?)
            companionsSourceKey: _fingerprint(companionsSourceKey, bytes),
          if (await _optionalSource(
                mirrorRoot,
                File(_semanticSourcePath(mirrorRoot)),
              )
              case final bytes?)
            semanticSourceKey: _fingerprint(semanticSourceKey, bytes),
          if (await _keyedSource(mirrorRoot) case final bytes?)
            keyedSourceKey: _fingerprint(keyedSourceKey, bytes),
          ...await _changesSource(mirrorRoot),
        };
        if (recorded.length != current.length) return false;
        for (final MapEntry(:key, :value) in current.entries) {
          if (recorded[key] case {
            'size': final int size,
            'sha256': final String hash,
          } when size == value.size && hash == value.sha256) {
            continue;
          }
          return false;
        }
        return await _listedFilesExist(
          mirrorRoot,
          index['files'],
          index['repositories'],
        );
      }
      return false;
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  // Match the reader's list shape so a corrupt generated file is rebuilt.
  static bool _isReleasesList(List<int> bytes) {
    try {
      final json = jsonDecode(utf8.decode(bytes));
      return json is List && json.every((r) => r is Map<String, dynamic>);
    } on FormatException {
      return false;
    }
  }

  /// A listed file that is gone, cut or a link makes the index stale even when
  /// the JSON it came from is unchanged.
  static Future<bool> _listedFilesExist(
    String root,
    Object? files,
    Object? repositories,
  ) async {
    if (files is! Map || repositories is! Map) return false;
    for (final repo in repositories.values) {
      if (repo case {'releases': final String path}) {
        final file = File(p.joinAll([root, ...path.split('/')]));
        try {
          if (!_isReleasesList(await _readJson(root, file))) return false;
        } on FileSystemException {
          return false;
        }
      } else {
        return false;
      }
    }
    for (final entry in files.values) {
      if (entry case {'path': final String path, 'size': final int size}) {
        final file = File(p.joinAll([root, ...path.split('/')]));
        try {
          if (await _regularLength(root, file) != size) return false;
        } on FileSystemException {
          return false;
        }
      } else {
        return false;
      }
    }
    return true;
  }

  /// מוחק את האינדקס, לפני כל שינוי בנכסי המראה.
  static final Map<String, Future<void>> _turns = {};

  /// Every write of the index in this process takes its turn, so a sweep or a
  /// delete never meets another run's file in flight.
  Future<T> _exclusive<T>(Future<T> Function() body) {
    final key = p.normalize(p.absolute(mirrorRoot));
    final run = (_turns[key] ?? Future<void>.value()).then((_) => body());
    final tail = run.then<void>((_) {}, onError: (Object _) {});
    _turns[key] = tail;
    tail.whenComplete(() {
      if (identical(_turns[key], tail)) _turns.remove(key);
    });
    return run;
  }

  Future<void> invalidate() => _exclusive(_invalidate);

  Future<void> _invalidate() async {
    final index = File(_indexPath);
    if (!await index.exists() && !await Directory(_indexPath).exists()) return;
    try {
      await (deleteFile ?? (f) => f.delete())(index);
    } on FileSystemException {
      // Removed by a concurrent run is fine. Not removable: an index that
      // describes nothing is as good; a drive that takes neither stops the run.
      if (await FileSystemEntity.type(_indexPath) ==
          FileSystemEntityType.notFound) {
        return;
      }
      await writeStringAtomically(_indexPath, '{}');
    }
  }

  /// Temporary files a crash left beside the index and the releases files.
  Future<void> _sweepTemps() async {
    const targets = [indexFileName, 'releases.json', 'version.txt'];
    final dirs = [Directory(mirrorRoot), Directory(p.join(mirrorRoot, 'api'))];
    for (final dir in dirs) {
      try {
        if (await FileSystemEntity.type(dir.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          continue;
        }
        await for (final e in dir.list(
          recursive: dir.path != mirrorRoot,
          followLinks: false,
        )) {
          final name = p.basename(e.path);
          if (e is File && targets.any((t) => isAtomicTempNameOf(name, t))) {
            await _deleteQuietly(e);
          }
        }
      } on FileSystemException {
        continue;
      }
    }
  }

  /// גוזר את כל המאגרים וכותב; בכשל הספרייה או הכתיבה האינדקס נמחק ונזרק.
  /// נלווים או וקטורים פגומים נשמטים ונרשמים ביומן בלבד.
  Future<void> writeAll() => _exclusive(_writeAll);

  Future<void> _writeAll() async {
    try {
      await _invalidate();
      await _sweepTemps();
      final library = await libraryRepository();
      final companions = await companionsDerived();
      final notes = await _changesDerived();
      final semantic = await semanticDerived();
      final keyed = await keyedDerived();
      await _write(
        [
          _withVectors(library, [...semantic.vectors, ...keyed.vectors]),
          ...companions.repositories,
        ],
        files: [
          ...companions.files,
          ...notes.files,
          ...semantic.files,
          ...keyed.files,
        ],
        sources: [
          ...companions.sources,
          ...notes.sources,
          ...semantic.sources,
          ...keyed.sources,
        ],
      );
    } catch (_) {
      await _deleteQuietly(File(_indexPath));
      rethrow;
    }
  }

  /// האינדקס נמחק ראשון ונכתב אחרון (אטומית). מאגר בלי releases נשמט; בלי אף
  /// מאגר אין אינדקס. [files] נענים לפי כתובת בלבד.
  Future<void> write(
    List<MirrorApiRepository> repositories, {
    List<MirrorApiFile> files = const [],
    List<MirrorApiSource> sources = const [],
  }) => _exclusive(() => _write(repositories, files: files, sources: sources));

  Future<void> _write(
    List<MirrorApiRepository> repositories, {
    List<MirrorApiFile> files = const [],
    List<MirrorApiSource> sources = const [],
  }) async {
    if (!await Directory(mirrorRoot).exists()) return;
    await _invalidate();
    final fileEntries = <String, Map<String, Object?>>{};
    final repoEntries = <String, Object?>{};
    final sourceEntries = <String, Object?>{
      for (final s in sources) s.key: {'size': s.size, 'sha256': s.sha256},
    };
    for (final repo in repositories) {
      if (!_slug.hasMatch(repo.slug) ||
          !repo.slug.split('/').every(_isSafeSegment) ||
          repoEntries.containsKey(repo.slug)) {
        throw ArgumentError.value(repo.slug, 'slug');
      }
      final releasesFile = File(
        p.joinAll([mirrorRoot, ...releasesPathOf(repo.slug).split('/')]),
      );
      final releases = repo.releases
          .where((r) => r.tag.isNotEmpty)
          .toList(growable: false);
      if (releases.isEmpty) {
        await _deleteQuietly(releasesFile);
        continue;
      }
      final json = [
        for (final release in releases)
          _releaseJson(repo.slug, release, fileEntries),
      ];
      await _prepareOutput(releasesFile, create: true);
      await writeStringAtomically(
        releasesFile.path,
        const JsonEncoder.withIndent('  ').convert(json),
      );
      final latest = repo.latest;
      repoEntries[repo.slug] = {
        'releases': releasesPathOf(repo.slug),
        if (latest != null && releases.any((r) => r.tag == latest))
          'latest': latest,
      };
      if (repo.source case final source?) {
        sourceEntries[source.key] = {
          'size': source.size,
          'sha256': source.sha256,
        };
      }
    }

    for (final file in files) {
      fileEntries.putIfAbsent(
        file.url,
        () => {
          'path': file.path,
          'size': file.size,
          if (file.sha256 != null) 'sha256': file.sha256,
        },
      );
    }
    if (repoEntries.isEmpty) return;
    await writeStringAtomically(
      _indexPath,
      const JsonEncoder.withIndent('  ').convert({
        'formatVersion': formatVersion,
        'repositories': repoEntries,
        if (sourceEntries.isNotEmpty) 'source': sourceEntries,
        'files': fileEntries,
      }),
    );
  }

  Map<String, Object?> _releaseJson(
    String slug,
    MirrorApiRelease release,
    Map<String, Map<String, Object?>> files,
  ) {
    final assets = <Map<String, Object?>>[];
    final names = <String>{};
    for (final asset in release.assets) {
      // Windows keeps one of two names that differ only in case.
      if (!names.add(asset.name.toLowerCase())) {
        _drop(release.tag, asset.name, 'name repeated in another case');
        continue;
      }
      final url =
          'https://github.com/$slug/releases/download/'
          '${Uri.encodeComponent(release.tag)}/'
          '${Uri.encodeComponent(asset.name)}';
      // Otzaria finds an asset by this URL, so a history-only one keeps it;
      // not being in `files` is what makes the drive answer 404 for it.
      final path = asset.path;
      if (path != null) {
        if (files.containsKey(url)) continue;
        files[url] = {
          'path': path,
          'size': asset.size,
          if (asset.sha256 != null) 'sha256': asset.sha256,
        };
      }
      assets.add({
        if (asset.id != null) 'id': asset.id,
        'name': asset.name,
        'state': LibraryRelease.uploadedAssetState,
        'content_type': _contentType(asset.name),
        'size': asset.size,
        if (asset.sha256 != null) 'digest': 'sha256:${asset.sha256}',
        if (asset.updatedAt != null) 'updated_at': asset.updatedAt,
        'browser_download_url': url,
      });
    }
    final date = release.publishedAt;
    return {
      'tag_name': release.tag,
      'name': release.tag,
      'draft': false,
      'prerelease': release.prerelease,
      if (date != null) 'created_at': date,
      if (date != null) 'published_at': date,
      'assets': assets,
    };
  }

  static String _contentType(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.json')) return 'application/json';
    if (lower.endsWith('.zst')) return 'application/zstd';
    return 'application/octet-stream';
  }

  /// המאגר של הספרייה מתוך `library/releases.json`: רק נכסים שקובצם שלם
  /// בכונן, מהגרסה החדשה לישנה. פגום — נזרק.
  Future<MirrorApiRepository> libraryRepository() async {
    final manifest = File(_librarySourcePath(mirrorRoot));
    if (!await manifest.exists()) {
      return const MirrorApiRepository(
        slug: libraryRepositorySlug,
        releases: [],
      );
    }
    final bytes = await _readJson(mirrorRoot, manifest);
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic> || decoded['releases'] is! List) {
      throw FormatException('unexpected shape of ${manifest.path}');
    }
    final tags = <String>{};
    final kept = <(MirrorApiRelease, int)>[];
    for (final raw
        in (decoded['releases'] as List).whereType<Map<String, dynamic>>()) {
      final release = LibraryRelease.fromMirrorJson(raw);
      if (release.isDraft || release.tag.isEmpty) continue;
      if (!tags.add(release.tag)) {
        _drop(release.tag, '*', 'the tag is listed twice');
        continue;
      }
      final assets = await _usableAssets(release);
      kept.add((
        MirrorApiRelease(
          tag: release.tag,
          prerelease: release.isPrerelease,
          publishedAt: release.publishedAt?.toUtc().toIso8601String(),
          assets: assets,
        ),
        _versionAsPublished(release, assets),
      ));
    }
    // Stable: equal versions keep the order of releases.json.
    final ordered = [for (final (i, e) in kept.indexed) (i, e.$1, e.$2)]
      ..sort((a, b) => b.$3 != a.$3 ? b.$3.compareTo(a.$3) : a.$1 - b.$1);
    final releases = [for (final e in ordered) e.$2];
    return MirrorApiRepository(
      slug: libraryRepositorySlug,
      releases: releases,
      latest: releases
          .where((r) => !r.prerelease && r.assets.isNotEmpty)
          .firstOrNull
          ?.tag,
      source: MirrorApiSource(
        key: librarySourceKey,
        size: bytes.length,
        sha256: sha256.convert(bytes).toString(),
      ),
    );
  }

  static String get _catalogVersionPath =>
      'api/$catalogRepositorySlug/${CompanionAssetsMirror.catalogVersionFileName}';

  /// מאגרי הנלווים מתוך `companions.json`, רק קבצים שלמים. מניפסט חסר או פגום
  /// משמיט את כולם (האינדקס נחשב מיושן) ואינו נוגע בספרייה.
  Future<MirrorApiDerived> companionsDerived() async {
    const slugs = [
      talmudRepositorySlug,
      catalogRepositorySlug,
      dictionaryRepositorySlug,
      biographiesRepositorySlug,
    ];
    final file = File(_companionsSourcePath(mirrorRoot));
    final bytes = await _companionsSource(mirrorRoot);
    if (bytes == null) {
      if (await file.exists()) {
        onLog?.call('mirror API index: companions.json left out');
      }
      return _noCompanions(slugs);
    }
    final manifest = CompanionMirrorManifest.fromJson(
      jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
    );

    MirrorApiRepository repository(
      String slug,
      String? tag,
      List<MirrorApiAsset> assets, {
      CompanionMirrorEntry? entry,
    }) => MirrorApiRepository(
      slug: slug,
      latest: tag,
      releases: [
        if (tag != null && tag.isNotEmpty && assets.isNotEmpty)
          ..._withHistory(
            MirrorApiRelease(
              tag: tag,
              prerelease: false,
              publishedAt: _publishedAt(entry),
              assets: assets,
            ),
            entry?.history ?? const [],
          ),
      ],
    );

    final talmud = manifest.entries[CompanionAsset.talmud];
    final dictionary = manifest.entries[CompanionAsset.dictionary];
    final biographies = manifest.entries[CompanionAsset.biographies];
    final catalog = manifest.entries[CompanionAsset.catalog];
    final catalogVersion = catalog?.version;
    final catalogAsset = await _companionAsset(catalog);
    // Otzaria reads the catalog version from a version.txt asset; the drive
    // keeps only the number, so the file is derived here.
    final versionAsset = catalogAsset != null && catalogVersion != null
        ? await _writeCatalogVersion(catalogVersion)
        : null;
    if (versionAsset == null) await _deleteQuietly(_catalogVersionFile);

    final authorLinks = await _companionAsset(
      manifest.entries[CompanionAsset.biographyLinks],
    );
    return MirrorApiDerived(
      repositories: [
        repository(talmudRepositorySlug, talmud?.tag, [
          ?await _companionAsset(
            talmud,
            name: CompanionAssetsMirror.talmudArchiveFileName,
          ),
        ]),
        repository(
          catalogRepositorySlug,
          catalogVersion == null ? null : 'v$catalogVersion',
          [
            if (versionAsset != null) ...[catalogAsset!, versionAsset],
          ],
        ),
        repository(dictionaryRepositorySlug, dictionary?.tag, [
          ?await _companionAsset(
            dictionary,
            name: switch (dictionary?.assetName) {
              final String name
                  when CompanionAssetsMirror.dictionaryAssetNames.contains(
                    name,
                  ) =>
                name,
              _ => CompanionAssetsMirror.dictionaryFileName,
            },
          ),
        ], entry: dictionary),
        repository(biographiesRepositorySlug, biographies?.tag, [
          ?await _companionAsset(
            biographies,
            name: CompanionAssetsMirror.biographiesFileName,
          ),
        ], entry: biographies),
      ],
      files: [
        if (authorLinks != null)
          MirrorApiFile(
            url: authorLinksUrl,
            path: authorLinks.path!,
            size: authorLinks.size,
            sha256: authorLinks.sha256,
          ),
      ],
      sources: [_fingerprint(companionsSourceKey, bytes)],
    );
  }

  /// [current] ואחריו ההיסטוריה, מהחדש לישן לפי תאריך; נכס שאינו בכונן הוא
  /// מטא-נתונים בלבד, וכך גם ב-release של [current].
  static List<MirrorApiRelease> _withHistory(
    MirrorApiRelease current,
    List<CompanionReleaseRecord> history,
  ) {
    List<MirrorApiAsset> listed(
      CompanionReleaseRecord record, {
      Set<String> except = const {},
    }) => [
      for (final a in record.assets)
        if (_isSafeSegment(a.name) && !except.contains(a.name))
          MirrorApiAsset(
            name: a.name,
            size: a.size,
            path: null,
            sha256: a.sha256 != null && _sha256.hasMatch(a.sha256!)
                ? a.sha256
                : null,
          ),
    ];

    final seen = <String>{};
    final releases = <MirrorApiRelease>[];
    for (final record in history) {
      if (!seen.add(record.tag)) continue;
      if (record.tag == current.tag) {
        releases.add(
          MirrorApiRelease(
            tag: current.tag,
            prerelease: current.prerelease,
            publishedAt: current.publishedAt ?? record.publishedAt,
            assets: [
              ...current.assets,
              ...listed(
                record,
                except: {for (final a in current.assets) a.name},
              ),
            ],
          ),
        );
      } else {
        releases.add(
          MirrorApiRelease(
            tag: record.tag,
            prerelease: record.prerelease,
            publishedAt: DateTime.tryParse(
              record.publishedAt ?? '',
            )?.toUtc().toIso8601String(),
            assets: listed(record),
          ),
        );
      }
    }
    if (seen.add(current.tag)) releases.insert(0, current);
    final dates = [
      for (final r in releases) DateTime.tryParse(r.publishedAt ?? ''),
    ];
    if (dates.contains(null)) return releases;
    final order = [for (final i in List.generate(releases.length, (i) => i)) i]
      ..sort((a, b) {
        final byDate = dates[b]!.compareTo(dates[a]!);
        return byDate != 0 ? byDate : a - b;
      });
    return [for (final i in order) releases[i]];
  }

  static String? _publishedAt(CompanionMirrorEntry? entry) =>
      DateTime.tryParse(entry?.publishedAt ?? '')?.toUtc().toIso8601String();

  Future<MirrorApiDerived> _noCompanions(List<String> slugs) async {
    await _deleteQuietly(_catalogVersionFile);
    return MirrorApiDerived(
      repositories: [
        for (final slug in slugs) MirrorApiRepository(slug: slug, releases: []),
      ],
    );
  }

  File get _catalogVersionFile =>
      File(p.joinAll([mirrorRoot, ..._catalogVersionPath.split('/')]));

  Future<MirrorApiAsset?> _writeCatalogVersion(int version) async {
    final bytes = utf8.encode('$version\n');
    try {
      final file = _catalogVersionFile;
      await _prepareOutput(file, create: true);
      await writeBytesAtomically(file.path, bytes);
    } on FileSystemException catch (e) {
      return _drop(
        'companions',
        CompanionAssetsMirror.catalogVersionFileName,
        e.message,
      );
    }
    return MirrorApiAsset(
      name: CompanionAssetsMirror.catalogVersionFileName,
      size: bytes.length,
      path: _catalogVersionPath,
      sha256: sha256.convert(bytes).toString(),
    );
  }

  /// קובץ נלווה שלם בכונן, תחת [name] אם ניתן (שם הנכס ב-release).
  Future<MirrorApiAsset?> _companionAsset(
    CompanionMirrorEntry? entry, {
    String? name,
  }) async {
    if (entry == null) return null;
    final fileName = entry.fileName;
    if (!_isSafeSegment(fileName)) {
      return _drop('companions', fileName, 'unsafe file name');
    }
    final int size;
    try {
      size = await _regularLength(
        mirrorRoot,
        File(p.join(mirrorRoot, 'companions', fileName)),
      );
    } on FileSystemException {
      return _drop('companions', fileName, 'not on the drive');
    }
    if (entry.size > 0 ? size != entry.size : size <= 0) {
      return _drop(
        'companions',
        fileName,
        '$size bytes, ${entry.size} recorded',
      );
    }
    final recorded = entry.sha256?.toLowerCase();
    // An asset is never published without a digest.
    final hex = recorded != null && _sha256.hasMatch(recorded)
        ? recorded
        : (await sha256
                  .bind(
                    File(p.join(mirrorRoot, 'companions', fileName)).openRead(),
                  )
                  .first)
              .toString();
    return MirrorApiAsset(
      name: name ?? fileName,
      size: size,
      path: 'companions/$fileName',
      sha256: hex,
    );
  }

  /// ה-base מ-`semantic.json` כ-release של הספרייה; סט פגום נשמט כולו. המודל
  /// אינו נכנס: אוצריא מעדכנת רק התקנה קיימת.
  Future<MirrorApiDerived> semanticDerived() async {
    final file = File(_semanticSourcePath(mirrorRoot));
    final bytes = await _optionalSource(mirrorRoot, file);
    if (bytes == null) {
      if (await file.exists()) {
        onLog?.call('mirror API index: semantic.json left out');
      }
      return const MirrorApiDerived();
    }
    final assets = SemanticSearchAssets();
    SemanticMirrorBase? base;
    MirrorApiRelease? release;
    try {
      final dir = p.join(mirrorRoot, semanticFolder);
      base = await assets.mirroredBase(dir);
      if (base == null) {
        onLog?.call('mirror API index: semantic.json names no usable base');
      } else {
        release = await _vectorsRelease(base, assets, dir);
      }
    } on FileSystemException catch (e) {
      onLog?.call('mirror API index: vectors left out: $e');
    } catch (e) {
      onLog?.call('mirror API index: semantic.json left out: $e');
      release = null;
    } finally {
      assets.dispose();
    }
    return MirrorApiDerived(
      vectors: [
        if (release != null) (libraryTag: base!.libraryTag, release: release),
      ],
      sources: [_fingerprint(semanticSourceKey, bytes)],
    );
  }

  /// ה-release של [base]: המניפסט (נבדק מול ה-SHA-256 שב-`semantic.json`)
  /// והקבצים שהוא מונה, כל אחד עם digest.
  Future<MirrorApiRelease?> _vectorsRelease(
    SemanticMirrorBase base,
    SemanticSearchAssets assets,
    String semanticDir,
  ) async {
    final tag = base.releaseTag;
    final manifest = base.manifest;
    if (!_isSafeSegment(base.libraryTag) ||
        !_isSafeSegment(base.vectorsFolder) ||
        !_plainName.hasMatch(manifest.name)) {
      return _drop(tag, manifest.name, 'unsafe file name');
    }
    final dir = '$semanticFolder/${base.libraryTag}/${base.vectorsFolder}';
    final List<int> bytes;
    try {
      final file = _mirrorFile('$dir/${manifest.name}');
      if (await _regularLength(mirrorRoot, file) > _maxVectorsManifestBytes) {
        return _drop(tag, manifest.name, 'too large');
      }
      bytes = await file.readAsBytes();
    } on FileSystemException {
      return _drop(tag, manifest.name, 'not on the drive');
    }
    if (bytes.length != manifest.size ||
        sha256.convert(bytes).toString() != manifest.sha256) {
      return _drop(tag, manifest.name, 'does not match semantic.json');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return _drop(tag, manifest.name, 'not valid JSON');
    }
    final problem = assets.mirroredManifestProblem(semanticDir, base, decoded);
    if (problem != null) return _drop(tag, manifest.name, problem);
    final listed = decoded is Map ? decoded['files'] : null;
    if (listed is! List || listed.isEmpty) {
      return _drop(tag, manifest.name, 'no files listed');
    }
    final out = [
      MirrorApiAsset(
        name: manifest.name,
        size: manifest.size,
        path: '$dir/${manifest.name}',
        sha256: manifest.sha256,
      ),
    ];
    for (final entry in listed) {
      final (name, size, hash) = switch (entry) {
        {
          'file': final String name,
          'size': final int size,
          'sha256': final String hash,
        } =>
          (name, size, hash.toLowerCase()),
        _ => (null, 0, ''),
      };
      if (name == null ||
          !_plainName.hasMatch(name) ||
          !_isSafeSegment(name) ||
          size <= 0 ||
          !_sha256.hasMatch(hash) ||
          out.any((a) => a.name.toLowerCase() == name.toLowerCase())) {
        return _drop(tag, '$name', 'unusable manifest entry');
      }
      final path = '$dir/$name';
      if (!await _hasSize(path, size)) {
        return _drop(tag, name, 'missing or not $size bytes');
      }
      out.add(MirrorApiAsset(name: name, size: size, path: path, sha256: hash));
    }
    return MirrorApiRelease(
      tag: tag,
      prerelease: false,
      publishedAt: null,
      assets: out,
    );
  }

  /// The vectors a new Otzaria installs by itself: each release whole or not
  /// at all, and the catalogue and model by address, for a first install.
  Future<MirrorApiDerived> keyedDerived() async {
    final bytes = await _keyedSource(mirrorRoot);
    if (bytes == null) {
      if (await _keyedSourceFile(mirrorRoot).exists()) {
        onLog?.call('mirror API index: semantic-keyed.json left out');
      }
      return const MirrorApiDerived();
    }
    final record = KeyedMirrorRecord.fromJson(
      jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
    );
    const folder = KeyedMirrorRecord.folderName;
    final files = <MirrorApiFile>[];
    for (final file in record.files) {
      final path = '$folder/${file.path}';
      if (!path.split('/').every(_isSafeSegment) ||
          !await _hasSize(path, file.size)) {
        _drop('vectors', file.path, 'missing or not ${file.size} bytes');
        continue;
      }
      files.add(
        MirrorApiFile(
          url: file.url,
          path: path,
          size: file.size,
          sha256: file.sha256,
        ),
      );
    }
    return MirrorApiDerived(
      vectors: [
        for (final release in record.releases)
          if (await _keyedRelease(release) case final made?)
            (libraryTag: release.libraryTag, release: made),
      ],
      files: files,
      sources: [_fingerprint(keyedSourceKey, bytes)],
    );
  }

  Future<MirrorApiRelease?> _keyedRelease(KeyedMirrorRelease release) async {
    final dir = '${KeyedMirrorRecord.folderName}/${release.folder}';
    for (final asset in release.assets) {
      if (!_isSafeSegment(release.folder) || !_isSafeSegment(asset.name)) {
        return _drop(release.tag, asset.name, 'unsafe file name');
      }
      if (!await _hasSize('$dir/${asset.name}', asset.size)) {
        return _drop(
          release.tag,
          asset.name,
          'missing or not ${asset.size} bytes',
        );
      }
    }
    final manifest = release.assets.first;
    if (manifest.size > _maxVectorsManifestBytes ||
        sha256
                .convert(
                  await _mirrorFile('$dir/${manifest.name}').readAsBytes(),
                )
                .toString() !=
            manifest.sha256) {
      return _drop(release.tag, manifest.name, 'does not match the record');
    }
    return MirrorApiRelease(
      tag: release.tag,
      prerelease: false,
      publishedAt: null,
      assets: [
        for (final asset in release.assets)
          MirrorApiAsset(
            name: asset.name,
            size: asset.size,
            path: '$dir/${asset.name}',
            sha256: asset.sha256,
          ),
      ],
    );
  }

  /// כל release וקטורים אחרי release הספרייה שלו ובאותו prerelease, כדי ש-latest
  /// לעולם לא ייפול עליו; בלי release הספרייה אוצריא לא תמצא אותו, והוא נשמט.
  MirrorApiRepository _withVectors(
    MirrorApiRepository library,
    List<MirrorApiVectors> vectors,
  ) {
    if (vectors.isEmpty) return library;
    final tags = {for (final r in library.releases) r.tag};
    final prerelease = {for (final r in library.releases) r.tag: r.prerelease};
    final dated = {for (final r in library.releases) r.tag: r.publishedAt};
    final after = <String, List<MirrorApiRelease>>{};
    for (final v in vectors) {
      final flag = prerelease[v.libraryTag];
      if (flag == null) {
        _drop(v.release.tag, '*', 'library release ${v.libraryTag} not listed');
      } else if (tags.add(v.release.tag)) {
        (after[v.libraryTag] ??= []).add(
          MirrorApiRelease(
            tag: v.release.tag,
            prerelease: flag,
            publishedAt: v.release.publishedAt ?? dated[v.libraryTag],
            assets: [
              for (final a in v.release.assets)
                MirrorApiAsset(
                  name: a.name,
                  size: a.size,
                  path: a.path,
                  sha256: a.sha256,
                  id: a.id ?? _assetId(a),
                  updatedAt: a.updatedAt ?? dated[v.libraryTag],
                ),
            ],
          ),
        );
      }
    }
    return MirrorApiRepository(
      slug: library.slug,
      latest: library.latest,
      source: library.source,
      releases: [
        for (final release in library.releases) ...[
          release,
          ...?after[release.tag],
        ],
      ],
    );
  }

  /// Every component under [root] must be a real directory and the last a
  /// real file: Otzaria refuses a link at any level of the mirror.
  static Future<int> _regularLength(String root, File file) async {
    if (!p.isWithin(root, file.path)) {
      throw FileSystemException('file is outside the mirror', file.path);
    }
    final parts = p.split(p.relative(file.path, from: root));
    var path = root;
    for (final (i, part) in parts.indexed) {
      path = p.join(path, part);
      final last = i == parts.length - 1;
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type !=
          (last ? FileSystemEntityType.file : FileSystemEntityType.directory)) {
        throw FileSystemException('not a regular path', path);
      }
    }
    return file.length();
  }

  static Future<List<int>> _readJson(String root, File file) async {
    if (await _regularLength(root, file) > _maxJsonBytes) {
      throw FileSystemException('too large', file.path);
    }
    return file.readAsBytes();
  }

  /// An optional JSON source as the writer can use it; `null` leaves it out.
  /// `isCurrent` takes the same decision, so a source left out never stales.
  static Future<List<int>?> _optionalSource(
    String root,
    File file, {
    void Function(Map<String, dynamic> json)? validate,
  }) async {
    try {
      final bytes = await _readJson(root, file);
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, dynamic>) return null;
      validate?.call(json);
      return bytes;
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    } catch (_) {
      // A field of the wrong type: the same "unusable" as a corrupt file.
      return null;
    }
  }

  static Future<List<int>?> _companionsSource(String root) => _optionalSource(
    root,
    File(_companionsSourcePath(root)),
    validate: CompanionMirrorManifest.fromJson,
  );

  /// GitHub gives every asset an id; this one is stable for the same bytes.
  static int? _assetId(MirrorApiAsset a) => a.sha256 == null
      ? null
      : int.parse(a.sha256!.substring(0, 12), radix: 16);

  File _mirrorFile(String relative) =>
      File(p.joinAll([mirrorRoot, ...relative.split('/')]));

  Future<bool> _hasSize(String relative, int size) async {
    try {
      return await _regularLength(mirrorRoot, _mirrorFile(relative)) == size;
    } on FileSystemException {
      return false;
    }
  }

  static final RegExp _unsafeChar = RegExp(r'[<>:"|?*\\/\x00-\x1f]');
  static final RegExp _reserved = RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\..*)?$',
    caseSensitive: false,
  );

  /// One rule for every published name; Windows is the strictest reader.
  static bool _isSafeSegment(String name) =>
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains(_unsafeChar) &&
      !name.startsWith(' ') &&
      !name.endsWith('.') &&
      !name.endsWith(' ') &&
      !_reserved.hasMatch(name);

  /// הערות "מה חדש" שבכונן (`library/changes/<tag>.md`), החדשות בסוף לפי התג.
  static Future<List<({String tag, int size})>> _notesOnDrive(
    String mirrorRoot,
  ) async {
    final dir = Directory(
      LibraryChangesNotes.mirrorFolder(p.join(mirrorRoot, 'library')),
    );
    final notes = <({String tag, int size})>[];
    try {
      if (!await dir.exists()) return notes;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File || p.extension(entity.path) != '.md') continue;
        final tag = p.basenameWithoutExtension(entity.path);
        final size = await entity.length();
        if (LibraryChangesNotes.isSafeTag(tag) &&
            size > 0 &&
            size <= LibraryChangesNotes.maxBytes) {
          notes.add((tag: tag, size: size));
        }
      }
    } on FileSystemException {
      // A drive pulled mid-scan: what was seen so far is what is served.
    }
    return notes..sort((a, b) => a.tag.compareTo(b.tag));
  }

  static Future<Map<String, MirrorApiSource>> _changesSource(
    String mirrorRoot,
  ) async {
    final notes = await _notesOnDrive(mirrorRoot);
    if (notes.isEmpty) return const {};
    return {
      changesSourceKey: _fingerprint(
        changesSourceKey,
        utf8.encode([for (final n in notes) '${n.tag}:${n.size}'].join('\n')),
      ),
    };
  }

  /// ההערות כקבצים שנענים בכתובת ההורדה של `library-changes.md` ב-release —
  /// בלי להפוך אותן לנכסים, כדי שאף ייצוא לא ימחק אותן.
  Future<MirrorApiDerived> _changesDerived() async {
    final notes = await _notesOnDrive(mirrorRoot);
    final source = await _changesSource(mirrorRoot);
    return MirrorApiDerived(
      files: [
        for (final n in notes)
          MirrorApiFile(
            url:
                'https://github.com/$libraryRepositorySlug/releases/download/'
                '${Uri.encodeComponent(n.tag)}/${LibraryChangesNotes.assetName}',
            path: 'library/${LibraryChangesNotes.mirrorFolderName}/${n.tag}.md',
            size: n.size,
          ),
      ],
      sources: [...source.values],
    );
  }

  /// הגרסה שאוצריא תחשב מה-release כפי שנכתב, בלי הנכסים שנשמטו.
  static int _versionAsPublished(
    LibraryRelease release,
    List<MirrorApiAsset> kept,
  ) {
    final names = {for (final a in kept) a.name};
    return OfflineLibraryUpdateDiscovery.releaseVersionOf(
      LibraryRelease(
        tag: release.tag,
        isPrerelease: release.isPrerelease,
        isDraft: false,
        publishedAt: release.publishedAt,
        assets: [
          for (final a in release.assets)
            if (names.contains(a.name)) a,
        ],
      ),
    );
  }

  Future<List<MirrorApiAsset>> _usableAssets(LibraryRelease release) async {
    final usable = <String, MirrorApiAsset>{};
    final failed = <String>{};
    final manifests = <String>{};
    for (final asset in release.assets) {
      if (usable.containsKey(asset.name)) {
        _drop(release.tag, asset.name, 'the name is listed twice');
        continue;
      }
      // Windows keeps one of two names that differ only in case, and a patch
      // manifest that lists the other is unusable.
      if (usable.keys.any(
        (k) => k != asset.name && k.toLowerCase() == asset.name.toLowerCase(),
      )) {
        _drop(release.tag, asset.name, 'name repeated in another case');
        failed.add(asset.name);
        continue;
      }
      final found = await _checked(release.tag, asset);
      if (found == null) {
        failed.add(asset.name);
      } else {
        usable[asset.name] = found;
        if (asset.isDeltaManifest) manifests.add(asset.name);
      }
    }
    final unusable = failed.difference(usable.keys.toSet());
    final out = <MirrorApiAsset>[];
    for (final asset in usable.values) {
      if (manifests.contains(asset.name)) {
        final bad = await _unusablePatchFileOf(asset, unusable);
        if (bad != null) {
          _drop(release.tag, asset.name, bad);
          continue;
        }
      }
      out.add(asset);
    }
    return out;
  }

  /// מניפסט שקובץ רשום שלו נשמט — הסיבה; קובץ שלא נרשם כלל אינו פוסל.
  Future<String?> _unusablePatchFileOf(
    MirrorApiAsset manifest,
    Set<String> unusable,
  ) async {
    if (unusable.isEmpty) return null;
    try {
      final decoded = jsonDecode(
        await File(
          p.joinAll([mirrorRoot, ...manifest.path!.split('/')]),
        ).readAsString(),
      );
      final files = decoded is Map ? decoded['patchFiles'] : null;
      if (files is! List) return null;
      for (final f in files) {
        if (f is Map && unusable.contains(f['file'])) {
          return 'its patch file ${f['file']} is not usable';
        }
      }
      return null;
    } on FileSystemException catch (e) {
      return 'unreadable: ${e.message}';
    } on FormatException {
      return 'not valid JSON';
    }
  }

  Future<MirrorApiAsset?> _checked(String tag, ReleaseAsset asset) async {
    if (!_isSafeSegment(asset.name)) {
      return _drop(tag, asset.name, 'unsafe asset name');
    }
    final relative = _relativeToMirror(asset.downloadUrl);
    if (relative == null) {
      return _drop(tag, asset.name, 'unsafe path "${asset.downloadUrl}"');
    }
    final file = File(p.joinAll([mirrorRoot, ...relative.split('/')]));
    final int size;
    try {
      size = await _regularLength(mirrorRoot, file);
    } on FileSystemException {
      return _drop(tag, asset.name, 'not on the drive');
    }
    if (asset.size > 0) {
      if (size != asset.size) {
        return _drop(tag, asset.name, '$size bytes, ${asset.size} recorded');
      }
    } else if (!await _isSmallJson(asset.name, file, size)) {
      // המייצא שומר מניפסטים בגודל 0, כפי ש-GitHub מפרסם אותם לפעמים.
      return _drop(tag, asset.name, 'no recorded size and not a JSON file');
    }
    final digest = asset.digest?.toLowerCase();
    final hex = digest != null && digest.startsWith('sha256:')
        ? digest.substring(7)
        : null;
    return MirrorApiAsset(
      name: asset.name,
      size: size,
      path: relative,
      sha256: hex != null && _sha256.hasMatch(hex) ? hex : null,
      id: asset.id,
      updatedAt: asset.updatedAt,
    );
  }

  static Future<bool> _isSmallJson(String name, File file, int size) async {
    if (!name.toLowerCase().endsWith('.json')) return false;
    if (size <= 0 || size > _maxUnsizedJsonBytes) return false;
    try {
      jsonDecode(await file.readAsString());
      return true;
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  T? _drop<T>(String tag, String name, String why) {
    onLog?.call('mirror API index: $tag/$name left out: $why');
    return null;
  }

  /// `releases.json` מכיל נתיב יחסי ל-`library/`; כאן הוא יחסי ל-`mirror/`.
  /// אות כונן, `..` או נתיב מוחלט (גם UNC) פוסלים — האות משתנה בין מחשבים.
  static String? _relativeToMirror(String downloadUrl) {
    final normalized = downloadUrl.replaceAll(r'\', '/');
    if (normalized.startsWith('/')) return null;
    final segments = normalized.split('/')
      ..removeWhere((s) => s.isEmpty || s == '.');
    // Windows trims a trailing dot or space, so `.. ` would climb up.
    if (segments.isEmpty ||
        segments.any(
          (s) => s.contains(':') || s.endsWith('.') || s.endsWith(' '),
        )) {
      return null;
    }
    return ['library', ...segments].join('/');
  }

  Future<void> _prepareOutput(File file, {bool create = false}) async {
    if (!p.isWithin(mirrorRoot, file.path)) {
      throw FileSystemException('output is outside the mirror', file.path);
    }
    var path = mirrorRoot;
    for (final part in p.split(
      p.relative(file.parent.path, from: mirrorRoot),
    )) {
      if (part == '.') continue;
      path = p.join(path, part);
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.notFound && create) {
        await Directory(path).create();
      } else if (type != FileSystemEntityType.directory) {
        throw FileSystemException('not a regular directory', path);
      }
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      await _prepareOutput(file);
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // נעול כרגע — ייכתב או יימחק בריצה הבאה.
    }
  }
}
