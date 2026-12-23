import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;

/// The mirror as the engine of the new Otzaria reads it, rule by rule.
/// `ffi.rs`: SeforimSearchEngine 759e988 `engine/src/ffi.rs`; the rest:
/// SeforimSemanticSearch 53fe8226 `crates/api/src/`.
class EngineMirrorReader {
  /// ffi.rs:1713-1752.
  factory EngineMirrorReader(String root) {
    final index =
        jsonDecode(utf8.decode(_open(root, 'otzaria-mirror-api.json')))
            as Map<String, dynamic>;
    _rule(index['formatVersion'] == 1, 'ffi.rs:1721 formatVersion');
    final files = (index['files'] as Map).cast<String, Map<String, dynamic>>();
    for (final MapEntry(key: url, value: file) in files.entries) {
      _rule(Uri.parse(url).isScheme('https'), 'ffi.rs:1743 url');
      _path(file['path']);
      _rule(file['size'] is int, 'ffi.rs:1744 size');
      _rule(
        file['sha256'] == null || _sha.hasMatch(file['sha256'] as String),
        'ffi.rs:1748 sha256',
      );
    }
    final repository =
        (index['repositories'] as Map)['Otzaria/SeforimLibrary'] as Map;
    return EngineMirrorReader._(
      root,
      files,
      (jsonDecode(utf8.decode(_open(root, _path(repository['releases']))))
              as List)
          .cast<Map<String, dynamic>>(),
    );
  }

  EngineMirrorReader._(this._root, this._files, this.releases);

  final String _root;
  final Map<String, Map<String, dynamic>> _files;
  final List<Map<String, dynamic>> releases;

  static final _sha = RegExp(r'^[0-9a-fA-F]{64}$');

  static void _rule(bool holds, String rule) {
    if (!holds) throw StateError(rule);
  }

  /// ffi.rs:1633-1645, with the stricter Windows part.
  static String _path(Object? path) {
    _rule(
      path is String &&
          !path.contains(r'\') &&
          !path.contains(':') &&
          path
              .split('/')
              .every(
                (s) => s.isNotEmpty && !s.endsWith('.') && !s.endsWith(' '),
              ),
      'ffi.rs:1633 resolve',
    );
    return path! as String;
  }

  /// ffi.rs:1648-1666: a plain file through plain directories.
  static List<int> _open(String root, String path) {
    final parts = path.split('/');
    for (var i = 1; i <= parts.length; i++) {
      final at = p.joinAll([root, ...parts.take(i)]);
      _rule(
        FileSystemEntity.typeSync(at, followLinks: false) ==
            (i == parts.length
                ? FileSystemEntityType.file
                : FileSystemEntityType.directory),
        'ffi.rs:1648 open_plain $path',
      );
    }
    return File(p.joinAll([root, ...parts])).readAsBytesSync();
  }

  /// ffi.rs:1817-1828, 1855-1865.
  List<int> get(String url) {
    final file = _files[url];
    if (file == null) throw StateError('ffi.rs:1863 not in files: $url');
    final bytes = _open(_root, file['path'] as String);
    _rule(bytes.length == file['size'], 'ffi.rs:1822 length of $url');
    return bytes;
  }

  Map<String, dynamic>? _release(String tag) =>
      releases.where((r) => r['tag_name'] == tag).firstOrNull;

  /// locator.rs:182-197: the first tag of the version, in list order.
  String? _libraryTag(int version) => releases
      .map((r) => r['tag_name'] as String)
      .where((tag) => RegExp('^v$version-').hasMatch(tag))
      .firstOrNull;

  /// What an update to library [version] installs, every file fetched and
  /// checked; [installed] is the set's version, `null` for a first install.
  List<String> install({
    required String catalogUrl,
    required int version,
    int? installed,
  }) {
    // catalog.rs:390-435, 665-677.
    final catalog = jsonDecode(utf8.decode(get(catalogUrl))) as Map;
    final profile =
        (catalog['profiles'] as List).firstWhere(
              (e) => (e as Map)['id'] == catalog['recommended'],
            )
            as Map;
    final tag = _libraryTag(version);
    if (tag == null) return const [];
    final prefix = profile['vectorReleasePrefix'] as String;
    // locator.rs:474-507: this library's own base, or nothing.
    final base = _parse('$prefix$tag', tag, version, profile, delta: false);
    if (base == null) return const [];
    var plan = [base];
    if (installed == null) {
      // update.rs:832-880, catalog.rs:363-366.
      for (final key in ['graph', 'tokenizer', 'identity', 'license']) {
        final file = profile[key] as Map;
        _fetch('${profile['baseUrl']}/${file['name']}', file['sha256']);
      }
    } else {
      plan = _chain(base, prefix, tag, version, installed, profile) ?? plan;
    }
    for (final release in plan) {
      release.files.forEach(_fetch);
    }
    return [for (final release in plan) release.tag];
  }

  void _fetch(String url, Object? sha) => _rule(
    sha256.convert(get(url)).toString() == sha,
    'update.rs:441 verified $url',
  );

  /// locator.rs:410-453, update.rs:898-906.
  List<_Release>? _chain(
    _Release base,
    String prefix,
    String target,
    int version,
    int installed,
    Map<dynamic, dynamic> profile,
  ) {
    final chain = <_Release>[];
    String? tag = target;
    var to = version;
    var bytes = 0;
    while (to > installed) {
      if (tag == null || chain.length == 8) return null;
      final delta = _parse(
        '${prefix}delta-$tag',
        tag,
        to,
        profile,
        delta: true,
      );
      if (delta == null ||
          delta.identityDigest != base.identityDigest ||
          delta.from < installed) {
        return null;
      }
      bytes += delta.chainBytes;
      if (bytes > base.chainBytes * 0.5) return null;
      chain.insert(0, delta);
      to = delta.from;
      tag = _libraryTag(to);
    }
    return chain;
  }

  /// locator.rs:631-768 and release_assets.rs:114-250.
  _Release? _parse(
    String releaseTag,
    String tag,
    int version,
    Map<dynamic, dynamic> profile, {
    required bool delta,
  }) {
    final release = _release(releaseTag);
    if (release == null) return null;
    final assets = {
      for (final a in release['assets'] as List)
        (a as Map)['name'] as String: a,
    };
    final steps = RegExp(r'-v(\d+)-v(\d+)\.manifest\.json$');
    final name = assets.keys.firstWhere(
      (n) =>
          n.startsWith('otzaria-vectors-') &&
          (delta ? steps.hasMatch(n) : n.endsWith('.manifest.json')),
      orElse: () => throw StateError('locator.rs:670 manifest asset'),
    );
    String url(String name) =>
        (assets[name] ??
                (throw StateError(
                  'asset $name missing',
                )))['browser_download_url']
            as String;
    // No notes in a mirror: the digest is the only SHA-256 published.
    String digest(String name) {
      final digest = '${assets[name]?['digest']}';
      _rule(
        digest.startsWith('sha256:'),
        'locator.rs:691, release_assets.rs:138 digest of $name',
      );
      return digest.substring(7);
    }

    _fetch(url(name), digest(name));
    final manifest = jsonDecode(utf8.decode(get(url(name)))) as Map;
    final from = delta ? int.parse(steps.firstMatch(name)!.group(1)!) : 0;
    final model = (manifest['identity'] as Map)['model'] as Map;
    final identity = jsonDecode(profile['identityJson'] as String) as Map;
    _rule(
      manifest['kind'] == (delta ? 'delta' : 'base') &&
          manifest['toLibraryVersion'] == version &&
          manifest['libraryReleaseTag'] == tag &&
          (!delta || manifest['fromLibraryVersion'] == from) &&
          (manifest['segment'] as Map)['size'] is int,
      'locator.rs:711-762 manifest of $releaseTag',
    );
    _rule(
      model['family_id'] == identity['family_id'] &&
          model['chunking_identity'] == identity['chunking_identity'],
      'locator.rs:491-503 model of $releaseTag',
    );
    final files = <String, Object?>{};
    var chainBytes = 0;
    for (final file in manifest['files'] as List) {
      files[url((file as Map)['file'] as String)] = file['sha256'];
      chainBytes += file['size'] as int;
    }
    final named = [
      if (delta) ...[
        'keys.kdelta',
        'keys.okadelta',
      ] else ...[
        'keys.olk',
        'keys.oka',
      ],
    ];
    final retrains = assets.keys.where((n) => n.endsWith('.retrain.json'));
    if (delta && retrains.isNotEmpty) {
      _rule(retrains.length == 1, 'release_assets.rs:165 one retrain');
      final id = retrains.single.replaceAll('.retrain.json', '');
      final parts = [
        for (final end in ['retrain.json', 'centroids.f32', 'assign.u16'])
          '$id.$end',
      ];
      named.addAll(parts);
      for (final part in parts) {
        chainBytes += (assets[part]?['size'] ?? 0) as int;
      }
    }
    for (final name in named) {
      files[url(name)] = digest(name);
    }
    final rotation = (manifest['ivf'] as Map)['rotation'] as Map?;
    if (rotation != null) {
      final found = assets.keys.where((n) => n.endsWith('.ivf.rot'));
      _rule(found.length == 1, 'release_assets.rs:206 one rotation');
      files[url(found.single)] = rotation['sha256'];
    }
    return (
      tag: releaseTag,
      from: from,
      identityDigest: manifest['identityDigest'] as String,
      files: files,
      chainBytes: chainBytes,
    );
  }
}

typedef _Release = ({
  String tag,
  int from,
  String identityDigest,
  Map<String, Object?> files,
  int chainBytes,
});
