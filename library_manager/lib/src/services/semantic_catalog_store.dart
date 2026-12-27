import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'atomic_file.dart';
import 'semantic_model_catalog.dart';

enum SemanticCatalogRefresh {
  /// A newer valid catalogue replaced the stored one.
  updated,

  /// The stored catalogue is already this revision.
  unchanged,

  /// The network or the server did not answer; nothing changed.
  unreachable,

  /// The answer is not a valid catalogue, or contradicts the stored revision.
  invalid,

  /// The answer's revision is below the stored one.
  older,
}

/// What [SemanticCatalogStore.fetch] found; [candidate] is set only for
/// [SemanticCatalogRefresh.updated] and is not stored yet.
class SemanticCatalogFetch {
  const SemanticCatalogFetch(this.outcome, [this.candidate]);

  final SemanticCatalogRefresh outcome;
  final SemanticModelCatalog? candidate;
}

typedef _CatalogCache = ({
  SemanticModelCatalog catalog,
  Map<String, Map<String, dynamic>> history,
  int migrationRevision,
  Map<String, dynamic>? mirrorManifest,
});

/// The catalogue as the drive holds it. A refresh replaces the stored file only
/// with a valid catalogue of a higher revision; every other outcome keeps it.
class SemanticCatalogStore {
  SemanticCatalogStore(
    this.directory, {
    http.Client? client,
    Uri? url,
    this.timeout = const Duration(seconds: 30),
    this.takesKeyed = false,
  }) : _client = client,
       url = url ?? Uri.parse(kSemanticCatalogUrl);

  static const fileName = 'semantic-model-catalog.json';
  static const _cacheMaxBytes = 1048576;
  static const _equality = DeepCollectionEquality();
  static final _writers = <String, Future<void>>{};

  final String directory;
  final Uri url;
  final Duration timeout;
  final http.Client? _client;

  /// Beside a library the file is Otzaria's own, of either kind. On the drive
  /// a keyed one, which an earlier tool stored, counts as none.
  final bool takesKeyed;

  String get path => p.join(directory, fileName);

  /// A catalogue file is there, whether or not it is valid.
  bool get exists => File(path).existsSync() && (takesKeyed || !holdsKeyed);

  bool get holdsKeyed => _readCache()?.catalog.preferred?.isKeyed ?? false;

  /// `null` when there is no stored catalogue or it no longer parses.
  SemanticModelCatalog? load() => _loadCache()?.catalog;

  Map<String, dynamic>? get mirrorManifest => _loadCache()?.mirrorManifest;

  Set<String> get modelFolders => {
    for (final id in _loadCache()?.history.keys ?? const <String>[])
      'semantic-catalog-$id',
  };

  _CatalogCache? _loadCache() {
    final cache = _readCache();
    final keyed = cache?.catalog.preferred?.isKeyed ?? false;
    return keyed && !takesKeyed ? null : cache;
  }

  _CatalogCache? _readCache() {
    try {
      final file = File(path);
      if (file.lengthSync() > _cacheMaxBytes) return null;
      final raw = file.readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      if (!decoded.containsKey('catalogue')) {
        final catalog = SemanticModelCatalog.parse(raw);
        return (
          catalog: catalog,
          history: _mergeHistory(catalog, {}),
          migrationRevision: 0,
          mirrorManifest: null,
        );
      }
      final history = <String, Map<String, dynamic>>{};
      final entries = decoded['history'];
      final migration = decoded['migrationRevision'];
      if (decoded['catalogue'] is! String ||
          entries is! List ||
          entries.length > 64 ||
          migration is! int ||
          (decoded.containsKey('mirrorManifest') &&
              decoded['mirrorManifest'] is! Map<String, dynamic>)) {
        return null;
      }
      for (final entry in entries) {
        if (entry is! Map<String, dynamic>) return null;
        final profile = SemanticCatalogProfile.parse(entry);
        if (history.containsKey(profile.id)) return null;
        history[profile.id] = entry;
      }
      final catalog = SemanticModelCatalog.parse(
        decoded['catalogue'] as String,
      );
      return (
        catalog: catalog,
        history: _mergeHistory(catalog, history),
        migrationRevision: migration,
        mirrorManifest: decoded['mirrorManifest'] is Map<String, dynamic>
            ? decoded['mirrorManifest'] as Map<String, dynamic>
            : null,
      );
    } on Object {
      return null;
    }
  }

  static Map<String, Map<String, dynamic>> _mergeHistory(
    SemanticModelCatalog catalog,
    Map<String, Map<String, dynamic>> previous,
  ) {
    final history = Map<String, Map<String, dynamic>>.of(previous);
    for (final raw
        in (jsonDecode(catalog.rawJson) as Map)['profiles'] as List) {
      final entry = raw as Map<String, dynamic>;
      final id = entry['id'] as String;
      final known = history[id];
      if (known != null && !isSameCatalogModel(known, entry)) {
        throw const FormatException('A catalogue profile ID is immutable');
      }
      history[id] = entry;
    }
    if (history.length > 64) {
      throw const FormatException('Catalogue history capacity exceeded');
    }
    final families = <String>{};
    for (final raw in history.values) {
      if (!families.add(SemanticCatalogProfile.parse(raw).familyId)) {
        throw const FormatException(
          'A model family needs one immutable profile',
        );
      }
    }
    return history;
  }

  static bool _sameCatalog(SemanticModelCatalog a, SemanticModelCatalog b) =>
      _equality.equals(jsonDecode(a.rawJson), jsonDecode(b.rawJson));

  /// Asks the server and judges the answer against the stored catalogue,
  /// writing nothing.
  Future<SemanticCatalogFetch> fetch() async {
    final client = _client ?? http.Client();
    try {
      var answer = await _answer(client, url);
      if (answer.candidate?.preferred?.isKeyed ?? false) {
        answer = await _answer(client, Uri.parse(kSemanticSegmentsCatalogUrl));
      }
      final fetched = answer.candidate;
      if (fetched == null) return answer;
      final cache = _loadCache();
      final stored = cache?.catalog;
      if (stored != null) {
        if (fetched.revision < stored.revision) {
          return const SemanticCatalogFetch(SemanticCatalogRefresh.older);
        }
        if (fetched.revision == stored.revision) {
          return SemanticCatalogFetch(
            _sameCatalog(fetched, stored)
                ? SemanticCatalogRefresh.unchanged
                : SemanticCatalogRefresh.invalid,
          );
        }
      }
      try {
        _mergeHistory(fetched, cache?.history ?? {});
      } on FormatException {
        return const SemanticCatalogFetch(SemanticCatalogRefresh.invalid);
      }
      return SemanticCatalogFetch(SemanticCatalogRefresh.updated, fetched);
    } finally {
      if (_client == null) client.close();
    }
  }

  /// The catalogue at [url], or why there is none.
  Future<SemanticCatalogFetch> _answer(http.Client client, Uri url) async {
    final List<int>? bytes;
    try {
      bytes = await _read(client, url);
    } on Object {
      return const SemanticCatalogFetch(SemanticCatalogRefresh.unreachable);
    }
    if (bytes == null) {
      return const SemanticCatalogFetch(SemanticCatalogRefresh.unreachable);
    }
    try {
      final text = utf8.decode(bytes);
      return SemanticCatalogFetch(
        SemanticCatalogRefresh.updated,
        SemanticModelCatalog.parse(
          text.startsWith('\ufeff') ? text.substring(1) : text,
        ),
      );
    } on Object {
      return const SemanticCatalogFetch(SemanticCatalogRefresh.invalid);
    }
  }

  /// The body, or `null` for a status other than 200 or a body over the limit;
  /// an oversized body is abandoned as soon as it shows.
  Future<List<int>?> _read(http.Client client, Uri url) async {
    final response = await client
        .send(http.Request('GET', url))
        .timeout(timeout);
    final declared = response.contentLength;
    if (response.statusCode != 200 ||
        (declared != null && declared > kSemanticCatalogMaxBytes)) {
      return null;
    }
    final bytes = <int>[];
    await for (final chunk in response.stream.timeout(timeout)) {
      bytes.addAll(chunk);
      if (bytes.length > kSemanticCatalogMaxBytes) return null;
    }
    return bytes;
  }

  Future<void> commit(
    SemanticModelCatalog catalog, {
    Map<String, dynamic>? mirrorManifest,
  }) {
    final key = p.normalize(p.absolute(path));
    final previous = _writers[key] ?? Future<void>.value();
    final done = Completer<void>();
    _writers[key] = done.future;
    return previous
        .then((_) async {
          await Directory(directory).create(recursive: true);
          final lock = await File('$path.lock').open(mode: FileMode.append);
          try {
            await lock.lock(FileLock.blockingExclusive);
            final cache = _loadCache();
            final stored = cache?.catalog;
            if (stored != null &&
                (catalog.revision < stored.revision ||
                    (catalog.revision == stored.revision &&
                        !_sameCatalog(catalog, stored)))) {
              throw const FormatException(
                'Catalogue revision rollback or reuse',
              );
            }
            final history = _mergeHistory(catalog, cache?.history ?? {});
            final encoded = jsonEncode({
              'catalogue': catalog.rawJson,
              'history': history.values.toList(),
              'migrationRevision': cache?.migrationRevision ?? 0,
              'mirrorManifest': ?(mirrorManifest ?? cache?.mirrorManifest),
            });
            if (utf8.encode(encoded).length > _cacheMaxBytes) {
              throw const FormatException('Catalogue cache too large');
            }
            await writeStringAtomically(path, encoded);
          } finally {
            await lock.close();
          }
        })
        .whenComplete(() {
          done.complete();
          if (identical(_writers[key], done.future)) _writers.remove(key);
        });
  }

  Future<SemanticCatalogRefresh> refresh() async {
    final result = await fetch();
    final candidate = result.candidate;
    if (candidate != null) await commit(candidate);
    return result.outcome;
  }
}
