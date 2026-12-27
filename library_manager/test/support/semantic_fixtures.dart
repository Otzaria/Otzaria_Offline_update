import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:library_manager/src/services/semantic_search_assets.dart'
    show SemanticAsset;
import 'package:path/path.dart' as p;

const identityA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const identityB =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

/// The one recipe the catalogue parser knows that fits a UInt64 in Dart.
const fixtureChunkingIdentity = 5649720201833056504;

String libraryTagOf(int version) => 'v$version-20261001000000';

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

/// The vectors file of [leaveSegmentsSet].
String segmentName(int v) => 'otzaria-vectors-abcd1234-v$v-base.oxv.zst';

/// The set an earlier version of this tool brought for the engine it had, with
/// the catalogue and the plan that version wrote beside it.
Future<void> leaveSegmentsSet(
  String mirrorDir,
  int version, {
  FixtureModel? model,
  int size = 500,
}) async {
  final m = model ?? fixtureModel;
  Future<void> write(String path, List<int> bytes) async {
    final file = File(p.joinAll([mirrorDir, ...path.split('/')]));
    await file.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  final tag = libraryTagOf(version);
  await write('semantic-model-catalog.json', utf8.encode(m.catalogJson()));
  await write('semantic.json', utf8.encode(jsonEncode({'libraryTag': tag})));
  await write('$tag/vectors/${segmentName(version)}', List.filled(size, 7));
  for (final MapEntry(:key, :value) in m.bytes.entries) {
    await write('$tag/${m.folder}/$key', value);
  }
}
