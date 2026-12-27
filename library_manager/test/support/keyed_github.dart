import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'semantic_fixtures.dart';

String hashOf(List<int> bytes) => sha256.convert(bytes).toString();

/// GitHub after the keyed vectors are published: Otzaria releases with their
/// builds' catalogues, and SeforimLibrary's keyed bases and deltas.
class KeyedGithub {
  KeyedGithub({this.tagOf = libraryTagOf});

  /// The tag of a library version.
  final String Function(int) tagOf;
  final model = FixtureModel('k', '-keyed-');
  final requests = <String>[];

  /// Answers by address; an `int` is a status, an [Exception] is thrown.
  final answers = <String, Object>{};
  final _releases = <String, Map<String, Object?>>{};

  static const library = 'https://github.com/Otzaria/SeforimLibrary';

  static String catalogUrl(String commit) =>
      'https://raw.githubusercontent.com/Otzaria/otzaria/'
      '${commit.substring(0, 12)}/assets/semantic/catalog.json';

  /// The same catalogue through GitHub's API.
  static String catalogApiUrl(String commit) =>
      'https://api.github.com/repos/Otzaria/otzaria/contents/'
      'assets/semantic/catalog.json?ref=$commit';

  static String appUrl(String tag) =>
      'https://api.github.com/repos/Otzaria/otzaria/releases/tags/'
      '${Uri.encodeComponent(tag)}';

  /// The Otzaria release [tag], built from [commit] with [catalog] in it.
  /// The model is served from the address of [from].
  void app(String tag, String commit, {String? catalog, FixtureModel? from}) {
    answers[appUrl(tag)] = utf8.encode(
      jsonEncode({'tag_name': tag, 'target_commitish': commit}),
    );
    if (catalog != null) {
      answers[catalogUrl(commit)] = utf8.encode(catalog);
      answers[catalogApiUrl(commit)] = utf8.encode(catalog);
    }
    final published = from ?? model;
    for (final MapEntry(:key, :value) in published.bytes.entries) {
      answers['${published.baseUrl}/$key'] = value;
    }
  }

  static List<int> bytes(int size, int seed) =>
      List.generate(size, (i) => (i * 31 + seed) % 251);

  static String baseTag(int v) => 'vectors-fake-k-keyed-${libraryTagOf(v)}';
  static String deltaTag(int v) =>
      'vectors-fake-k-keyed-delta-${libraryTagOf(v)}';

  /// The base of library [v]: an index in two parts, its rotation, the keys.
  void base(int v, {int size = 4000, int seed = 0}) {
    final stem = 'otzaria-vectors-aaaaaaaa-v$v-base';
    final rotation = bytes(64, v + seed);
    _publish(
      '${model.prefix}${tagOf(v)}',
      stem,
      to: v,
      index: {
        '$stem.ivf.faiss.zst.part-000': bytes(size ~/ 2, v + seed),
        '$stem.ivf.faiss.zst.part-001': bytes(size - size ~/ 2, v + seed + 1),
      },
      rotation: rotation,
      extras: {
        '$stem.ivf.rot': rotation,
        'keys.olk': bytes(300, v + seed),
        'keys.oka': bytes(30, v + seed),
      },
    );
  }

  /// The delta [from] -> [to], with a retrain when [retrain].
  void delta(
    int from,
    int to, {
    int size = 500,
    bool retrain = false,
    String identity = identityA,
  }) {
    final stem = 'otzaria-vectors-aaaaaaaa-v$from-v$to';
    _publish(
      '${model.prefix}delta-${tagOf(to)}',
      stem,
      to: to,
      from: from,
      identity: identity,
      index: {'$stem.ivf.faiss.zst': bytes(size, to)},
      extras: {
        'keys.kdelta': bytes(40, to),
        'keys.okadelta': bytes(20, to),
        if (retrain) ...{
          'abcd.retrain.json': bytes(50, to),
          'abcd.centroids.f32': bytes(60, to),
          'abcd.assign.u16': bytes(70, to),
        },
      },
    );
  }

  void _publish(
    String tag,
    String stem, {
    required int to,
    int? from,
    String identity = identityA,
    required Map<String, List<int>> index,
    required Map<String, List<int>> extras,
    List<int>? rotation,
  }) {
    final manifest = utf8.encode(
      jsonEncode({
        'format': 'otzaria-vectors-release',
        'formatVersion': 1,
        'kind': from == null ? 'base' : 'delta',
        'identity': {
          'text': {'line_text_version': 4, 'key_version': 1},
          'model': {
            'family_id': model.familyId,
            'tokenizer_checksum': model.tokenizerChecksum,
            'chunking_identity': fixtureChunkingIdentity,
          },
        },
        'identityDigest': identity,
        'fromLibraryVersion': from ?? 0,
        'toLibraryVersion': to,
        'libraryReleaseTag': tagOf(to),
        'segment': {'sha256': '0' * 64, 'size': 1},
        'files': [
          for (final MapEntry(:key, :value) in index.entries)
            {
              'file': key,
              'compression': 'zstd',
              'size': value.length,
              'sha256': hashOf(value),
            },
        ],
        'ivf': {
          'index': {'sha256': '0' * 64, 'size': 1},
          'nlist': 2,
          if (rotation != null)
            'rotation': {'sha256': hashOf(rotation), 'size': rotation.length},
        },
      }),
    );
    final all = {'$stem.manifest.json': manifest, ...index, ...extras};
    _releases[tag] = {
      'tag_name': tag,
      'prerelease': true,
      // The key and retrain files are named in the notes, the parts are not.
      'body': [
        for (final MapEntry(:key, :value) in all.entries)
          if (!index.containsKey(key)) '`$key`, SHA-256 `${hashOf(value)}`',
      ].join('\n'),
      'assets': [
        for (final MapEntry(:key, :value) in all.entries)
          {
            'name': key,
            'size': value.length,
            if (!key.startsWith('abcd.')) 'digest': 'sha256:${hashOf(value)}',
            'browser_download_url': '$library/releases/download/$tag/$key',
          },
      ],
    };
    all.forEach(
      (name, bytes) => answers['$library/releases/download/$tag/$name'] = bytes,
    );
  }

  /// The release as published, for a test to damage.
  Map<String, Object?> release(String tag) => _releases[tag]!;

  /// Puts [bytes] in place of the published [name], with its hash.
  void replaceAsset(String tag, String name, List<int> bytes) {
    final asset = (release(tag)['assets']! as List).cast<Map>().firstWhere(
      (a) => a['name'] == name,
    );
    final old = hashOf(answers[asset['browser_download_url']]! as List<int>);
    asset['size'] = bytes.length;
    asset['digest'] = 'sha256:${hashOf(bytes)}';
    release(tag)['body'] = (release(tag)['body']! as String).replaceAll(
      old,
      hashOf(bytes),
    );
    answers[asset['browser_download_url'] as String] = bytes;
  }

  void removeAsset(String tag, String name) => (release(tag)['assets']! as List)
      .removeWhere((a) => (a as Map)['name'] == name);

  Iterable<String> get downloads => requests
      .where((url) => url.contains('/releases/download/'))
      .map((url) => url.split('/').last);

  late final client = MockClient((request) async {
    final url = '${request.url}';
    requests.add(url);
    const api = 'https://api.github.com/repos/Otzaria/SeforimLibrary/releases';
    if (url.startsWith('$api/tags/')) {
      final release = _releases[request.url.pathSegments.last];
      return release == null
          ? http.Response('{"message":"Not Found"}', 404)
          : http.Response(jsonEncode(release), 200);
    }
    // Without this header the API wraps the file in JSON.
    if (url.contains('/contents/') &&
        request.headers['Accept'] != 'application/vnd.github.raw+json') {
      return http.Response('{"encoding":"base64"}', 200);
    }
    return switch (answers[url]) {
      final List<int> bytes => http.Response.bytes(bytes, 200),
      final int status => http.Response('', status),
      final Exception failure => throw failure,
      _ => http.Response('', 404),
    };
  });
}
