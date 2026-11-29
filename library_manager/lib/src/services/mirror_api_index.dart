import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

import 'atomic_file.dart';

/// נכס שהכונן באמת מחזיק. [path] יחסי לשורש המראה (`mirror/`), עם `/`.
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
  final String path;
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
  static const int formatVersion = 1;
  static const int _maxUnsizedJsonBytes = 1024 * 1024;

  static final RegExp _slug = RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$');
  static final RegExp _sha256 = RegExp(r'^[0-9a-f]{64}$');

  String get _indexPath => p.join(mirrorRoot, indexFileName);

  static String releasesPathOf(String slug) => 'api/$slug/releases.json';

  static String _librarySourcePath(String mirrorRoot) => p.join(
    mirrorRoot,
    'library',
    LocalMirrorLibraryReleaseClient.manifestFileName,
  );

  /// `true` רק אם האינדקס נגזר מ-`library/releases.json` שבכונן עכשיו.
  /// [mirrorRoot] היא תיקיית `mirror/`. קורא קבצים בלבד ואינו זורק.
  static Future<bool> isCurrent(String mirrorRoot) async {
    try {
      final index = jsonDecode(
        await File(p.join(mirrorRoot, indexFileName)).readAsString(),
      );
      if (index case {
        'formatVersion': MirrorApiIndexWriter.formatVersion,
        'source': {
          MirrorApiIndexWriter.librarySourceKey: {
            'size': final int size,
            'sha256': final String hash,
          },
        },
      }) {
        final bytes = await File(_librarySourcePath(mirrorRoot)).readAsBytes();
        return bytes.length == size && sha256.convert(bytes).toString() == hash;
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

  /// גוזר את מאגר הספרייה וכותב; בכל כשל האינדקס נמחק ואז נזרק.
  Future<void> writeLibrary() async {
    try {
      await write([await libraryRepository()]);
    } catch (_) {
      await _deleteQuietly(File(_indexPath));
      rethrow;
    }
  }

  /// האינדקס נמחק ראשון ונכתב אחרון (אטומית), כדי שלא יתאר קבצים שנכתבו
  /// חלקית. מאגר בלי releases נשמט; בלי אף מאגר אין אינדקס.
  Future<void> write(List<MirrorApiRepository> repositories) async {
    if (!await Directory(mirrorRoot).exists()) return;
    await invalidate();
    final files = <String, Map<String, Object?>>{};
    final repoEntries = <String, Object?>{};
    final sources = <String, Object?>{};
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
        for (final release in releases) _releaseJson(repo.slug, release, files),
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
        sources[source.key] = {'size': source.size, 'sha256': source.sha256};
      }
    }

    if (repoEntries.isEmpty) return;
    await writeStringAtomically(
      _indexPath,
      const JsonEncoder.withIndent('  ').convert({
        'formatVersion': formatVersion,
        'repositories': repoEntries,
        if (sources.isNotEmpty) 'source': sources,
        'files': files,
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
      if (files.containsKey(url)) continue;
      files[url] = {
        'path': asset.path,
        'size': asset.size,
        if (asset.sha256 != null) 'sha256': asset.sha256,
      };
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
          p.joinAll([mirrorRoot, ...manifest.path.split('/')]),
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
    if (asset.name.isEmpty) return _drop(tag, '(unnamed)', 'no name');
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

  MirrorApiAsset? _drop(String tag, String name, String why) {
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
