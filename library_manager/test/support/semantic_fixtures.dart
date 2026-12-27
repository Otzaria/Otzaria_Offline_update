import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:library_manager/src/services/semantic_catalog_store.dart';
import 'package:library_manager/src/services/semantic_model_catalog.dart';
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_search_engine/otzaria_search_engine.dart'
    show SemanticError, SemanticErrorKind, SemanticVectorsInstallInput;
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show Sha256Stream;

const identityA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const identityB =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

/// The one recipe the catalogue parser knows that fits a UInt64 in Dart.
const fixtureChunkingIdentity = 5649720201833056504;

String libraryTagOf(int version) => 'v$version-20261001000000';

String baseManifestName(int v) =>
    'otzaria-vectors-abcd1234-v$v-base.manifest.json';
String baseSegmentName(int v) => 'otzaria-vectors-abcd1234-v$v-base.oxv.zst';

String _sha(List<int> bytes) => crypto.sha256.convert(bytes).toString();

/// A small stand-in for a catalogue model: tiny files whose size and SHA-256
/// are consistent with a `model.json` the real parser accepts.
class FixtureModel {
  FixtureModel([
    this.variant = 'a',
    this.prefixEnd = '-windows-',
    this.repository = 'SeforimSemanticSearch',
  ]);

  final String variant;
  final String prefixEnd;

  /// Where the model is published.
  final String repository;

  String get id => 'fake-$variant';
  String get familyId => 'otzaria/Fake-$variant';
  String get prefix => 'vectors-fake-$variant$prefixEnd';
  String get baseUrl =>
      'https://github.com/Otzaria/$repository/releases/download/model-fake-$variant';
  String get folder => 'semantic-catalog-$id';

  late final List<int> _graph = utf8.encode('fake graph $variant');
  late final List<int> _tokenizer = utf8.encode(
    '{"fake":"tokenizer $variant"}',
  );
  late final List<int> _license = utf8.encode('fake license $variant');

  String get tokenizerChecksum => _sha(_tokenizer);

  late final String identityJson = () {
    final package = [
      'otzaria-onnx-package-v1\n',
      'model.onnx\t${_graph.length}\t${_sha(_graph)}\n',
      'tokenizer.json\t${_tokenizer.length}\t${_sha(_tokenizer)}\n',
    ].join();
    return jsonEncode({
      'family_id': familyId,
      'tokenizer_checksum': tokenizerChecksum,
      'embedding_dim': 256,
      'pooling': 'in-graph',
      'max_tokens': 512,
      'query_max_tokens': 128,
      'embedding_text_version': 3,
      'normalization_version': 4,
      'chunking_identity': fixtureChunkingIdentity,
      'query_packages': [
        {'checksum': _sha(utf8.encode(package)), 'quantization': 'int8'},
      ],
    });
  }();

  late final Map<String, List<int>> bytes = {
    'model.onnx': _graph,
    'tokenizer.json': _tokenizer,
    'model.json': utf8.encode(identityJson),
    'LICENSE': _license,
  };

  Map<String, Object?> _file(String name) => {
    'name': name,
    'size': bytes[name]!.length,
    'sha256': _sha(bytes[name]!),
  };

  Map<String, Object?> profile() => {
    'id': id,
    'label': 'fake $variant',
    'baseUrl': baseUrl,
    'vectorReleasePrefix': prefix,
    'identityJson': identityJson,
    'graph': _file('model.onnx'),
    'tokenizer': _file('tokenizer.json'),
    'identity': _file('model.json'),
    'license': _file('LICENSE'),
  };

  String catalogJson({int revision = 1, bool recommend = true}) => jsonEncode({
    'schemaVersion': 1,
    'revision': revision,
    'recommended': recommend ? id : null,
    'profiles': [profile()],
  });

  List<SemanticAsset> get files => [
    for (final name in bytes.keys)
      (name: name, size: bytes[name]!.length, sha256: _sha(bytes[name]!)),
  ];
}

final fixtureModel = FixtureModel();

/// Puts a catalogue in the mirror, as an earlier download would have.
Future<void> storeCatalog(
  String mirrorDir, {
  FixtureModel? model,
  int revision = 1,
  bool recommend = true,
}) async {
  await Directory(mirrorDir).create(recursive: true);
  await File(p.join(mirrorDir, SemanticCatalogStore.fileName)).writeAsString(
    (model ?? fixtureModel).catalogJson(
      revision: revision,
      recommend: recommend,
    ),
  );
}

/// The model files as Otzaria holds them, beside the library DB.
Future<void> installModels(String dbDir, {FixtureModel? model}) async {
  final m = model ?? fixtureModel;
  await SemanticCatalogStore(
    dbDir,
  ).commit(SemanticModelCatalog.parse(m.catalogJson()));
  final dir = p.join(dbDir, m.folder);
  await Directory(dir).create(recursive: true);
  await File(p.join(dir, '.otzaria-semantic')).writeAsString('');
  for (final MapEntry(:key, :value) in m.bytes.entries) {
    await File(p.join(dir, key)).writeAsBytes(value);
  }
}

/// The catalogue host and SeforimLibrary's vector releases, from memory.
class FakeVectorsGithub {
  FakeVectorsGithub({FixtureModel? model}) : model = model ?? fixtureModel {
    catalogBody = this.model.catalogJson();
  }

  FixtureModel model;
  String? catalogBody;
  int catalogStatus = 200;
  bool catalogOffline = false;
  int catalogRequests = 0;
  final _releases = <String, Map<String, Object?>>{};
  final _files = <String, List<int>>{};
  final apiTags = <String>[];
  final downloads = <String>[];
  final failingTags = <String>{};
  final garbledTags = <String>{};
  final truncated = <String>{};

  /// Model files served with the right size but other bytes.
  final corruptedModelFiles = <String>{};

  static const _download =
      'https://github.com/Otzaria/SeforimLibrary/releases/download';

  void _release(
    String releaseTag, {
    required String manifestName,
    required Map<String, Object?> manifest,
    required String segmentName,
    required List<int> segment,
  }) {
    final manifestBytes = utf8.encode(jsonEncode(manifest));
    final sha = Sha256Stream.ofBytes(manifestBytes);
    _files['$releaseTag/$manifestName'] = manifestBytes;
    _files['$releaseTag/$segmentName'] = segment;
    _releases[releaseTag] = {
      'tag_name': releaseTag,
      'prerelease': true,
      'body': 'Manifest: `$manifestName`, SHA-256 `$sha`',
      'assets': [
        {
          'name': manifestName,
          'size': manifestBytes.length,
          'digest': 'sha256:$sha',
          'browser_download_url': '$_download/$releaseTag/$manifestName',
        },
        {
          'name': segmentName,
          'size': segment.length,
          'browser_download_url': '$_download/$releaseTag/$segmentName',
        },
      ],
    };
  }

  Map<String, Object?> manifestOf({
    required int to,
    required String file,
    required List<int> segment,
    String identity = identityA,
    int lineTextVersion = 4,
    int keyVersion = 1,
    bool emptyText = false,
    String? familyId,
  }) => {
    'format': 'otzaria-vectors-release',
    'formatVersion': 1,
    'kind': 'base',
    'identity': {
      'text': emptyText
          ? <String, Object?>{}
          : {'line_text_version': lineTextVersion, 'key_version': keyVersion},
      'model': {
        'family_id': familyId ?? model.familyId,
        'tokenizer_checksum': model.tokenizerChecksum,
        'chunking_identity': fixtureChunkingIdentity,
      },
      'store': {'store_format_version': 3, 'vector_precision': 'rot192-i8i4'},
    },
    'identityDigest': identity,
    'codecParamsSha256': '0' * 64,
    'fromLibraryVersion': 0,
    'toLibraryVersion': to,
    'libraryReleaseTag': libraryTagOf(to),
    'segment': {
      'sha256': Sha256Stream.ofBytes(segment),
      'size': segment.length * 4,
    },
    'files': [
      {
        'file': file,
        'compression': 'zstd',
        'sha256': Sha256Stream.ofBytes(segment),
        'size': segment.length,
      },
    ],
  };

  static List<int> _bytes(int size, int seed) =>
      List<int>.generate(size, (i) => (i * 31 + seed) % 251);

  /// The catalogue profile's vectors base of library version [v].
  void base(
    int v, {
    int segmentSize = 500,
    String identity = identityA,
    int lineTextVersion = 4,
    int keyVersion = 1,
    bool emptyText = false,
    String? familyId,
    String? prefix,
  }) {
    final segment = _bytes(segmentSize, v);
    _release(
      '${prefix ?? model.prefix}${libraryTagOf(v)}',
      manifestName: baseManifestName(v),
      manifest: manifestOf(
        to: v,
        file: baseSegmentName(v),
        segment: segment,
        identity: identity,
        lineTextVersion: lineTextVersion,
        keyVersion: keyVersion,
        emptyText: emptyText,
        familyId: familyId,
      ),
      segmentName: baseSegmentName(v),
      segment: segment,
    );
  }

  void remove(int v) => _releases.remove('${model.prefix}${libraryTagOf(v)}');

  late final MockClient client = MockClient((request) async {
    final url = request.url;
    if (url.host == 'raw.githubusercontent.com') {
      catalogRequests++;
      if (catalogOffline) throw http.ClientException('offline');
      final body = catalogBody;
      return body == null
          ? http.Response('', 404)
          : http.Response(body, catalogStatus);
    }
    if (url.host == 'api.github.com') {
      final tag = url.pathSegments.last;
      apiTags.add(tag);
      if (failingTags.contains(tag)) return http.Response('', 500);
      if (tag == 'releases') {
        return http.Response(jsonEncode(_releases.values.toList()), 200);
      }
      if (garbledTags.contains(tag)) return http.Response('{"tag_name":', 200);
      final release = _releases[tag];
      return release == null
          ? http.Response('{"message":"Not Found"}', 404)
          : http.Response(jsonEncode(release), 200);
    }
    final name = url.pathSegments.last;
    downloads.add(name);
    if (url.toString().startsWith('${model.baseUrl}/')) {
      final bytes = model.bytes[name];
      if (bytes == null) return http.Response('', 404);
      return http.Response.bytes(
        corruptedModelFiles.contains(name)
            ? [for (final b in bytes) b ^ 0x55]
            : bytes,
        200,
      );
    }
    final key = url.pathSegments.skip(4).join('/');
    final bytes = _files[key];
    return bytes == null
        ? http.Response('', 404)
        : http.Response.bytes(
            truncated.contains(name) ? bytes.sublist(1) : bytes,
            200,
          );
  });
}

/// A set as the engine leaves it: pointer, `set.json`, one segment.
Future<void> writeInstalledSet(
  String vectors, {
  required int version,
  String identity = identityA,
  bool windows = true,
  String? familyId,
  bool omitFamily = false,
}) async {
  const segment = 'segments/0123456789abcdef0123456789abcdef.oxv';
  final segmentFile = File(p.join(vectors, segment));
  await segmentFile.parent.create(recursive: true);
  await segmentFile.writeAsBytes([1, 2, 3]);
  final set = utf8.encode(
    jsonEncode({
      'format': 'otzaria-vector-set',
      'format_version': 1,
      'generation': version,
      'identity': {
        'model': {
          if (!omitFamily) 'family_id': familyId ?? fixtureModel.familyId,
          'chunking_identity': windows
              ? fixtureChunkingIdentity
              : 2685558872390372738,
        },
      },
      'identity_digest': identity,
      'library_version': version,
      'library_release_tag': libraryTagOf(version),
      'segments': [
        {'file': segment, 'size': 3},
      ],
    }),
  );
  final setPath = 'gen-${version.toString().padLeft(6, '0')}/set.json';
  await File(p.join(vectors, setPath)).create(recursive: true);
  await File(p.join(vectors, setPath)).writeAsBytes(set);
  await File(p.join(vectors, 'CURRENT')).writeAsString(
    jsonEncode({
      'generation': version,
      'set': setPath,
      'set_sha256': Sha256Stream.ofBytes(set),
    }),
  );
  await File(p.join(vectors, '.otzaria-semantic')).writeAsString('');
  final marker = File(
    p.join(vectors, SemanticSearchAssets.windowsIdentityFileName),
  );
  if (windows) {
    await marker.writeAsString(identity);
  } else if (await marker.exists()) {
    await marker.delete();
  }
}

class FakeVectorsEngine implements SemanticVectorsEngine {
  FakeVectorsEngine({
    this.present = true,
    this.version = 0,
    this.identity = identityA,
    this.refuse = false,
    this.error,
    this.infoError,
    this.verifyError,
    this.onInstall,
  });

  final bool present;
  int version;
  final String identity;
  final bool refuse;
  final SemanticError? error;
  final SemanticError? verifyError;
  final verifications = <String>[];
  final SemanticError? infoError;
  final void Function(SemanticVectorsInstallInput input)? onInstall;
  final installs = <SemanticVectorsInstallInput>[];
  bool disposed = false;
  @override
  Future<SemanticEngineInfo> info(String vectorsDir) async {
    final failure = infoError;
    if (failure != null) throw failure;
    return (
      present: present,
      libraryVersion: present ? version : 0,
      identityDigest: present ? identity : '',
    );
  }

  @override
  Future<void> verify(String vectorsDir) async {
    verifications.add(vectorsDir);
    final failure = verifyError;
    if (failure != null) throw failure;
  }

  @override
  Future<({int libraryVersion, bool alreadyApplied})> install(
    SemanticVectorsInstallInput input, {
    bool Function()? isCancelled,
  }) async {
    onInstall?.call(input);
    final failure = error;
    if (failure != null) throw failure;
    if (refuse) {
      throw const SemanticError(
        kind: SemanticErrorKind.artifactIncompatible,
        message: 'the delta does not follow the set',
      );
    }
    installs.add(input);
    version =
        (jsonDecode(input.manifestJson) as Map)['toLibraryVersion'] as int;
    return (libraryVersion: version, alreadyApplied: false);
  }

  @override
  void dispose() => disposed = true;
}

/// Edits the published plan and its compatibility index together.
Future<void> editMirrorMeta(
  String mirrorDir,
  void Function(Map<String, dynamic> record) edit,
) async {
  final file = File(p.join(mirrorDir, SemanticSearchAssets.manifestFileName));
  final meta = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
  for (final record in [
    meta,
    if (meta['windows'] is Map) meta['windows'] as Map<String, dynamic>,
    for (final plan in (meta['plans'] as List?) ?? const [])
      plan as Map<String, dynamic>,
  ]) {
    edit(record);
  }
  await file.writeAsString(jsonEncode(meta));
  final cacheFile = File(SemanticCatalogStore(mirrorDir).path);
  final cache =
      jsonDecode(await cacheFile.readAsString()) as Map<String, dynamic>;
  cache['mirrorManifest'] = meta;
  await cacheFile.writeAsString(jsonEncode(cache));
}

/// A client for tests that script GitHub's API: the catalogue host is
/// unreachable, so the catalogue stored in the mirror is the one that counts.
MockClient apiOnlyClient(
  Future<http.Response> Function(http.Request request) handler,
) => MockClient(
  (request) => request.url.host == 'raw.githubusercontent.com'
      ? Future.value(http.Response('', 503))
      : handler(request),
);
