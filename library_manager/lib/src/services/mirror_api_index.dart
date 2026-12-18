import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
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
  const MirrorApiIndexWriter({required this.mirrorRoot, this.onLog});

  /// תיקיית `mirror/` — האב של `library/`.
  final String mirrorRoot;
  final void Function(String message)? onLog;

  static const String indexFileName = 'otzaria-mirror-api.json';
  static const String libraryRepositorySlug = 'Otzaria/SeforimLibrary';
  static const String librarySourceKey = 'libraryReleases';
  static const String companionsSourceKey = 'companionsManifest';
  static const String changesSourceKey = 'changesNotes';
  static const String semanticSourceKey = 'semanticManifest';
  static const String semanticFolder = 'semantic';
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
        await File(p.join(mirrorRoot, indexFileName)).readAsString(),
      );
      if (index case {
        'formatVersion': MirrorApiIndexWriter.formatVersion,
        'source': final Map<String, dynamic> recorded,
      }) {
        final current = {
          librarySourceKey: _fingerprint(
            librarySourceKey,
            await File(_librarySourcePath(mirrorRoot)).readAsBytes(),
          ),
          if (await File(_companionsSourcePath(mirrorRoot)).exists())
            companionsSourceKey: _fingerprint(
              companionsSourceKey,
              await File(_companionsSourcePath(mirrorRoot)).readAsBytes(),
            ),
          if (await File(_semanticSourcePath(mirrorRoot)).exists())
            semanticSourceKey: _fingerprint(
              semanticSourceKey,
              await File(_semanticSourcePath(mirrorRoot)).readAsBytes(),
            ),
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
        return true;
      }
      return false;
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  /// מוחק את האינדקס, לפני כל שינוי בנכסי המראה.
  Future<void> invalidate() async {
    final index = File(_indexPath);
    if (await index.exists()) await index.delete();
  }

  /// גוזר את כל המאגרים וכותב; בכשל הספרייה או הכתיבה האינדקס נמחק ונזרק.
  /// נלווים או וקטורים פגומים נשמטים ונרשמים ביומן בלבד.
  Future<void> writeAll() async {
    try {
      await invalidate();
      final library = await libraryRepository();
      final companions = await companionsDerived();
      final notes = await _changesDerived();
      final semantic = await semanticDerived();
      await write(
        [_withVectors(library, semantic.vectors), ...companions.repositories],
        files: [...companions.files, ...notes.files, ...semantic.files],
        sources: [...companions.sources, ...notes.sources, ...semantic.sources],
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
  }) async {
    if (!await Directory(mirrorRoot).exists()) return;
    await invalidate();
    final fileEntries = <String, Map<String, Object?>>{};
    final repoEntries = <String, Object?>{};
    final sourceEntries = <String, Object?>{
      for (final s in sources) s.key: {'size': s.size, 'sha256': s.sha256},
    };
    for (final repo in repositories) {
      if (!_slug.hasMatch(repo.slug) || repoEntries.containsKey(repo.slug)) {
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
      await releasesFile.parent.create(recursive: true);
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
    for (final asset in release.assets) {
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
    final bytes = await manifest.readAsBytes();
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
    final List<int> bytes;
    final CompanionMirrorManifest manifest;
    try {
      bytes = await File(_companionsSourcePath(mirrorRoot)).readAsBytes();
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('not an object');
      }
      manifest = CompanionMirrorManifest.fromJson(decoded);
    } on FileSystemException {
      return _noCompanions(slugs);
    } catch (e) {
      onLog?.call('mirror API index: companions.json left out: $e');
      return _noCompanions(slugs);
    }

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
      await file.parent.create(recursive: true);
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
      size = await File(p.join(mirrorRoot, 'companions', fileName)).length();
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
    final hex = entry.sha256?.toLowerCase();
    return MirrorApiAsset(
      name: name ?? fileName,
      size: size,
      path: 'companions/$fileName',
      sha256: hex != null && _sha256.hasMatch(hex) ? hex : null,
    );
  }

  /// ה-base מ-`semantic.json` כ-release של הספרייה; סט פגום נשמט כולו. המודל
  /// אינו נכנס: אוצריא מעדכנת רק התקנה קיימת.
  Future<MirrorApiDerived> semanticDerived() async {
    final List<int> bytes;
    try {
      bytes = await File(_semanticSourcePath(mirrorRoot)).readAsBytes();
    } on FileSystemException {
      return const MirrorApiDerived();
    }
    final assets = SemanticSearchAssets();
    final SemanticMirrorBase? base;
    try {
      base = await assets.mirroredBase(p.join(mirrorRoot, semanticFolder));
    } finally {
      assets.dispose();
    }
    final release = base == null ? null : await _vectorsRelease(base);
    return MirrorApiDerived(
      vectors: [
        if (release != null) (libraryTag: base!.libraryTag, release: release),
      ],
      sources: [_fingerprint(semanticSourceKey, bytes)],
    );
  }

  /// ה-release של [base]: המניפסט (נבדק מול ה-SHA-256 שב-`semantic.json`)
  /// והקבצים שהוא מונה, כל אחד עם digest.
  Future<MirrorApiRelease?> _vectorsRelease(SemanticMirrorBase base) async {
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
      if (await file.length() > _maxVectorsManifestBytes) {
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
          size <= 0 ||
          !_sha256.hasMatch(hash) ||
          out.any((a) => a.name == name)) {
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

  /// כל release וקטורים אחרי release הספרייה שלו ובאותו prerelease, כדי ש-latest
  /// לעולם לא ייפול עליו; בלי release הספרייה אוצריא לא תמצא אותו, והוא נשמט.
  MirrorApiRepository _withVectors(
    MirrorApiRepository library,
    List<MirrorApiVectors> vectors,
  ) {
    if (vectors.isEmpty) return library;
    final tags = {for (final r in library.releases) r.tag};
    final prerelease = {for (final r in library.releases) r.tag: r.prerelease};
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
            publishedAt: v.release.publishedAt,
            assets: v.release.assets,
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

  File _mirrorFile(String relative) =>
      File(p.joinAll([mirrorRoot, ...relative.split('/')]));

  Future<bool> _hasSize(String relative, int size) async {
    try {
      return await _mirrorFile(relative).length() == size;
    } on FileSystemException {
      return false;
    }
  }

  static bool _isSafeSegment(String name) =>
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains(RegExp(r'[\\/:\x00]')) &&
      !name.endsWith('.') &&
      !name.endsWith(' ');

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
      size = await file.length();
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

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // נעול כרגע — ייכתב או יימחק בריצה הבאה.
    }
  }
}
