import 'dart:convert';
import 'dart:io';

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

/// מאגר GitHub שהמראה עונה במקומו. הוספת מאגר היא הוספת איבר לרשימה של
/// [MirrorApiIndexWriter.write], בלי לשנות את הכותב.
class MirrorApiRepository {
  const MirrorApiRepository({required this.slug, required this.releases});

  final String slug;
  final List<MirrorApiRelease> releases;
}

/// כותב את התיאור הסטטי, בצורת GitHub API, שאוצריא קוראת מהכונן
/// (`otzaria://library/update-from-mirror`): `otzaria-mirror-api.json`
/// ו-`api/<owner>/<repo>/releases.json` בשורש המראה.
class MirrorApiIndexWriter {
  const MirrorApiIndexWriter({required this.mirrorRoot});

  /// תיקיית `mirror/` — האב של `library/`.
  final String mirrorRoot;

  static const String indexFileName = 'otzaria-mirror-api.json';
  static const String libraryRepositorySlug = 'Otzaria/SeforimLibrary';
  static const int formatVersion = 1;

  static final RegExp _slug = RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$');
  static final RegExp _sha256 = RegExp(r'^[0-9a-f]{64}$');

  String get _indexPath => p.join(mirrorRoot, indexFileName);

  static String releasesPathOf(String slug) => 'api/$slug/releases.json';

  /// כותב את הכול מחדש: `releases.json` של כל מאגר, ואחריהם האינדקס, בכתיבה
  /// אטומית. מאגר בלי releases נמחק מהתיאור, ובלי אף מאגר נמחק גם האינדקס —
  /// כך הוא אינו מצביע על מה שאינו על הכונן. שורש מראה שאינו קיים אינו נוצר.
  Future<void> write(List<MirrorApiRepository> repositories) async {
    if (!await Directory(mirrorRoot).exists()) return;

    final files = <String, Map<String, Object?>>{};
    final repoEntries = <String, Object?>{};
    for (final repo in repositories) {
      if (!_slug.hasMatch(repo.slug)) {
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
      final json = <Map<String, Object?>>[];
      for (final release in releases) {
        json.add(_releaseJson(repo.slug, release, files));
      }
      await releasesFile.parent.create(recursive: true);
      await writeStringAtomically(
        releasesFile.path,
        const JsonEncoder.withIndent('  ').convert(json),
      );
      repoEntries[repo.slug] = {'releases': releasesPathOf(repo.slug)};
    }

    if (repoEntries.isEmpty) {
      await _deleteQuietly(File(_indexPath));
      return;
    }
    await writeStringAtomically(
      _indexPath,
      const JsonEncoder.withIndent('  ').convert({
        'formatVersion': formatVersion,
        'repositories': repoEntries,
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
    return {
      'tag_name': release.tag,
      'name': release.tag,
      'draft': false,
      'prerelease': release.prerelease,
      'created_at': release.publishedAt,
      'published_at': release.publishedAt,
      'assets': assets,
    };
  }

  static String _contentType(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.json')) return 'application/json';
    if (lower.endsWith('.zst')) return 'application/zstd';
    return 'application/octet-stream';
  }

  /// המאגר של הספרייה, מתוך `library/releases.json` שהייצוא כתב. נכס נכנס רק
  /// אם הקובץ שלו על הכונן בגודל שנרשם: סמן ריק של מסד מלא בסכמה לא מוכרת,
  /// קובץ שנגזם וקובץ קטוע אינם מוצעים לאף מחשב. מניפסט patch שאחד מקובציו
  /// רשום אך אינו שלם נשמט גם הוא; קובץ שהמראה לא רשמה כלל (סכמה לא מוכרת)
  /// אינו פוסל אותו, כי מניפסט כזה נשמר בכוונה. אין `releases.json` — מאגר ריק;
  /// פגום — נזרק, והתיאור הקיים נשאר.
  Future<MirrorApiRepository> libraryRepository() async {
    final libraryDir = p.join(mirrorRoot, 'library');
    final manifest = File(
      p.join(libraryDir, LocalMirrorLibraryReleaseClient.manifestFileName),
    );
    if (!await manifest.exists()) {
      return const MirrorApiRepository(
        slug: libraryRepositorySlug,
        releases: [],
      );
    }
    final decoded = jsonDecode(await manifest.readAsString());
    if (decoded is! Map<String, dynamic> || decoded['releases'] is! List) {
      throw FormatException('unexpected shape of ${manifest.path}');
    }
    final releases = <MirrorApiRelease>[];
    for (final raw
        in (decoded['releases'] as List).whereType<Map<String, dynamic>>()) {
      final release = LibraryRelease.fromMirrorJson(raw);
      if (release.isDraft) continue;
      releases.add(
        MirrorApiRelease(
          tag: release.tag,
          prerelease: release.isPrerelease,
          publishedAt: release.publishedAt?.toUtc().toIso8601String(),
          assets: await _usableAssets(release),
        ),
      );
    }
    return MirrorApiRepository(slug: libraryRepositorySlug, releases: releases);
  }

  Future<List<MirrorApiAsset>> _usableAssets(LibraryRelease release) async {
    final usable = <String, MirrorApiAsset>{};
    final unusable = <String>{};
    for (final asset in release.assets) {
      final found = await _checked(asset);
      if (found == null) {
        unusable.add(asset.name);
      } else {
        usable.putIfAbsent(asset.name, () => found);
      }
    }
    final out = <MirrorApiAsset>[];
    for (final asset in usable.values) {
      if (_isDeltaManifest(asset.name) &&
          await _namesUnusable(asset, unusable)) {
        continue;
      }
      out.add(asset);
    }
    return out;
  }

  static bool _isDeltaManifest(String name) =>
      name.startsWith('patch-') && name.endsWith('.db.zst.manifest.json');

  Future<bool> _namesUnusable(MirrorApiAsset manifest, Set<String> bad) async {
    if (bad.isEmpty) return false;
    try {
      final decoded = jsonDecode(
        await File(
          p.joinAll([mirrorRoot, ...manifest.path.split('/')]),
        ).readAsString(),
      );
      final files = decoded is Map ? decoded['patchFiles'] : null;
      if (files is! List) return false;
      return files.any((f) => f is Map && bad.contains(f['file']));
    } catch (_) {
      return true;
    }
  }

  Future<MirrorApiAsset?> _checked(ReleaseAsset asset) async {
    final relative = _relativeToMirror(asset.downloadUrl);
    if (relative == null || asset.name.isEmpty || asset.size <= 0) return null;
    try {
      final file = File(p.joinAll([mirrorRoot, ...relative.split('/')]));
      if (await file.length() != asset.size) return null;
    } on FileSystemException {
      return null;
    }
    final digest = asset.digest?.toLowerCase();
    final hex = digest != null && digest.startsWith('sha256:')
        ? digest.substring(7)
        : null;
    return MirrorApiAsset(
      name: asset.name,
      size: asset.size,
      path: relative,
      sha256: hex != null && _sha256.hasMatch(hex) ? hex : null,
      id: asset.id,
      updatedAt: asset.updatedAt,
    );
  }

  /// `releases.json` מכיל נתיב יחסי ל-`library/`; כאן הוא יחסי ל-`mirror/`.
  /// אות כונן, `..` או נתיב מוחלט פוסלים — האות משתנה בין מחשבים.
  static String? _relativeToMirror(String downloadUrl) {
    final segments = downloadUrl.replaceAll(r'\', '/').split('/')
      ..removeWhere((s) => s.isEmpty || s == '.');
    if (segments.isEmpty ||
        downloadUrl.startsWith('/') ||
        segments.any((s) => s == '..' || s.contains(':'))) {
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
