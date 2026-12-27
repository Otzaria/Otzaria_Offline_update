import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';

/// Where the catalogue lives; its `revision` is what moves, never the URL.
const kSemanticCatalogUrl =
    'https://raw.githubusercontent.com/Otzaria/otzaria/dev/assets/semantic/catalog.json';

/// The last catalogue that names segment (`.oxv`) vectors, read in place of the
/// live one once that recommends a keyed set, which these drives cannot install.
const kSemanticSegmentsCatalogUrl =
    'https://raw.githubusercontent.com/Otzaria/otzaria/b5142f4ce70295c15bf6c0160532c5edaa0e9f71/assets/semantic/catalog.json';

const kSemanticCatalogMaxBytes = 262144;

/// Where a model may be published. The second is archived, but catalogues
/// already on drives, computers and in released Otzaria versions name it.
const _modelReleases = {
  'Otzaria/SeforimSemanticSearch/releases/download',
  'Otzaria/otzaria-semantic-search/releases/download',
};

/// Model families Otzaria bundles with fixed install paths; a catalogue
/// profile must never reuse one.
const _bundledFamilies = {
  'otzaria/Meivin-Embed-QA491-native256',
  'otzaria/Pardes-QA491-int8-384',
  'ArieLLL123/judaic-semantic-round2-onnx-zayit@1ec8dc68888bcea774ae9f735b2fe7cd9dc7f3ca',
};

/// `chunking_identity` -> (normalization_version, embedding_text_version).
/// A new text algorithm needs a software update; it is never reinterpreted.
const _knownRecipes = {
  320260894818558297: (1, 2),
  2685558872390372738: (1, 2),
  -5112591541559345004: (2, 3),
  -5976147488481617769: (1, 4),
  5649720201833056504: (4, 3),
};

class SemanticCatalogFile {
  const SemanticCatalogFile({
    required this.name,
    required this.size,
    required this.sha256,
  });

  final String name;
  final int size;
  final String sha256;
}

/// Metadata only; the catalogue never supplies executable code.
class SemanticCatalogProfile {
  const SemanticCatalogProfile({
    required this.id,
    required this.label,
    required this.identityJson,
    required this.familyId,
    required this.tokenizerChecksum,
    required this.chunkingIdentity,
    required this.embeddingDim,
    required this.baseUrl,
    required this.vectorReleasePrefix,
    required this.graph,
    required this.tokenizer,
    required this.identity,
    required this.license,
    this.notice,
  });

  final String id;
  final String label;

  /// The exact `model.json` bytes (as text) the engine is handed.
  final String identityJson;
  final String familyId;
  final String tokenizerChecksum;

  /// The UInt64 as its signed bit pattern.
  final int chunkingIdentity;
  final int embeddingDim;
  final String baseUrl;
  final String vectorReleasePrefix;
  final SemanticCatalogFile graph;
  final SemanticCatalogFile tokenizer;
  final SemanticCatalogFile identity;
  final SemanticCatalogFile license;
  final SemanticCatalogFile? notice;

  /// The vectors are an IVF index with key files, for Otzaria's own engine to
  /// install; any other set is one of `.oxv` segments.
  bool get isKeyed => vectorReleasePrefix.endsWith(keyedEnd);
  static const keyedEnd = '-keyed-';

  /// The model folder beside the DB, as Otzaria names it.
  String get folder => 'semantic-catalog-$id';

  /// Every file the model release must supply, with its expected size and hash.
  List<SemanticCatalogFile> get files => [
    graph,
    tokenizer,
    identity,
    license,
    ?notice,
  ];

  factory SemanticCatalogProfile.parse(Map<String, dynamic> json) {
    final id = _slug(json['id']);
    final label = json['label'];
    final raw = json['identityJson'];
    if (label is! String ||
        label.isEmpty ||
        label.length > 120 ||
        raw is! String ||
        raw.length > 16384) {
      throw const FormatException('Invalid catalogue profile');
    }
    final model = _parseIdentity(raw);
    if (_bundledFamilies.contains(model.familyId)) {
      throw const FormatException(
        'Catalogue profile must use a new model family',
      );
    }
    final recipe = _knownRecipes[model.chunkingIdentity];
    final decoded = model.decoded;
    if (recipe == null ||
        decoded['normalization_version'] != recipe.$1 ||
        decoded['embedding_text_version'] != recipe.$2 ||
        model.embeddingDim < 1 ||
        model.embeddingDim > 4096 ||
        decoded['max_tokens'] != 512 ||
        decoded['query_max_tokens'] != 128 ||
        decoded['pooling'] != 'in-graph' ||
        model.int8Checksum == null) {
      throw const FormatException('Unsupported catalogue model contract');
    }
    final prefix = json['vectorReleasePrefix'];
    if (prefix is! String ||
        !RegExp(r'^vectors-[a-z0-9][a-z0-9-]*-$').hasMatch(prefix)) {
      throw const FormatException('Invalid vectors release prefix');
    }
    final baseUrl = json['baseUrl'];
    _checkModelOrigin(baseUrl);
    final graph = _file(json['graph']);
    final tokenizer = _file(json['tokenizer']);
    final identity = _file(json['identity']);
    final license = _file(json['license']);
    final notice = json['notice'] == null ? null : _file(json['notice']);
    final sorted = [graph, tokenizer]..sort((a, b) => a.name.compareTo(b.name));
    final packageManifest = [
      'otzaria-onnx-package-v1\n',
      for (final file in sorted) '${file.name}\t${file.size}\t${file.sha256}\n',
    ].join();
    final names = [
      graph.name,
      tokenizer.name,
      identity.name,
      license.name,
      ?notice?.name,
    ].map((name) => name.toLowerCase()).toSet();
    if (!graph.name.endsWith('.onnx') ||
        sha256.convert(utf8.encode(packageManifest)).toString() !=
            model.int8Checksum ||
        tokenizer.name != 'tokenizer.json' ||
        identity.name != 'model.json' ||
        identity.size != utf8.encode(raw).length ||
        identity.sha256 != sha256.convert(utf8.encode(raw)).toString() ||
        tokenizer.sha256 != model.tokenizerChecksum ||
        names.length != (notice == null ? 4 : 5)) {
      throw const FormatException(
        'Catalogue files disagree with model identity',
      );
    }
    return SemanticCatalogProfile(
      id: id,
      label: label,
      identityJson: raw,
      familyId: model.familyId,
      tokenizerChecksum: model.tokenizerChecksum,
      chunkingIdentity: model.chunkingIdentity,
      embeddingDim: model.embeddingDim,
      baseUrl: baseUrl as String,
      vectorReleasePrefix: prefix,
      graph: graph,
      tokenizer: tokenizer,
      identity: identity,
      license: license,
      notice: notice,
    );
  }
}

/// Whether two catalogue entries describe one model. Where it and its vectors
/// are published may move; its files, their hashes and its identity may not.
bool isSameCatalogModel(Map<String, dynamic> a, Map<String, dynamic> b) {
  Map<String, dynamic> model(Map<String, dynamic> entry) => {...entry}
    ..remove('baseUrl')
    ..remove('vectorReleasePrefix');
  return const DeepCollectionEquality().equals(model(a), model(b));
}

class SemanticModelCatalog {
  const SemanticModelCatalog({
    required this.revision,
    required this.recommended,
    required this.profiles,
    required this.rawJson,
    this.replaceLegacySelection = false,
  });

  final int revision;
  final String? recommended;
  final Map<String, SemanticCatalogProfile> profiles;
  final String rawJson;

  /// The catalogue asks that a selection of an earlier model be replaced.
  final bool replaceLegacySelection;

  /// `null` when the catalogue recommends nothing.
  SemanticCatalogProfile? get preferred =>
      recommended == null ? null : profiles[recommended];

  /// Throws [FormatException] for anything the contract does not allow.
  factory SemanticModelCatalog.parse(String raw) {
    if (utf8.encode(raw).length > kSemanticCatalogMaxBytes) {
      throw const FormatException('Catalogue too large');
    }
    final Object? json = jsonDecode(raw);
    if (json is! Map<String, dynamic> ||
        json['schemaVersion'] != 1 ||
        json['revision'] is! int ||
        (json['revision'] as int) < 1 ||
        json['profiles'] is! List ||
        (json['profiles'] as List).length > 16) {
      throw const FormatException('Invalid catalogue');
    }
    final profiles = <String, SemanticCatalogProfile>{};
    final families = <String>{};
    for (final item in json['profiles'] as List) {
      if (item is! Map<String, dynamic>) {
        throw const FormatException('Invalid catalogue profile');
      }
      final profile = SemanticCatalogProfile.parse(item);
      if (profiles.containsKey(profile.id) || !families.add(profile.familyId)) {
        throw const FormatException('Duplicate catalogue profile');
      }
      profiles[profile.id] = profile;
    }
    final replace = json['replaceLegacySelection'];
    if (replace != null && replace is! bool) {
      throw const FormatException('Invalid replaceLegacySelection');
    }
    final recommended = json['recommended'];
    if (recommended != null &&
        (recommended is! String || !profiles.containsKey(recommended))) {
      throw const FormatException('Unknown recommended profile');
    }
    return SemanticModelCatalog(
      revision: json['revision'] as int,
      recommended: recommended as String?,
      profiles: profiles,
      rawJson: raw,
      replaceLegacySelection: replace == true,
    );
  }
}

class _ModelIdentity {
  const _ModelIdentity({
    required this.decoded,
    required this.familyId,
    required this.embeddingDim,
    required this.tokenizerChecksum,
    required this.chunkingIdentity,
    required this.int8Checksum,
  });

  final Map<String, dynamic> decoded;
  final String familyId;
  final int embeddingDim;
  final String tokenizerChecksum;
  final int chunkingIdentity;
  final String? int8Checksum;
}

_ModelIdentity _parseIdentity(String raw) {
  final Object? decoded = jsonDecode(raw);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('model.json is not an object');
  }
  final packages = decoded['query_packages'];
  if (packages is! List || packages.isEmpty) {
    throw const FormatException('model.json: query_packages missing');
  }
  String? int8;
  for (final package in packages) {
    if (package is! Map<String, dynamic> ||
        package['checksum'] is! String ||
        package['quantization'] is! String) {
      throw const FormatException('model.json: invalid query package');
    }
    if (int8 == null && package['quantization'] == 'int8') {
      int8 = package['checksum'] as String;
    }
  }
  String text(String key) {
    final value = decoded[key];
    if (value is String && value.isNotEmpty) return value;
    throw FormatException('model.json: $key missing');
  }

  final dim = decoded['embedding_dim'];
  if (dim is! int) throw const FormatException('model.json: embedding_dim');
  return _ModelIdentity(
    decoded: decoded,
    familyId: text('family_id'),
    embeddingDim: dim,
    tokenizerChecksum: text('tokenizer_checksum'),
    chunkingIdentity: _chunkingIdentity(decoded['chunking_identity'], raw),
    int8Checksum: int8,
  );
}

/// A UInt64 held as its signed bit pattern. A value too large for a Dart int
/// is read back from the raw text, never converted from a double.
int _chunkingIdentity(Object? decoded, String raw) {
  if (decoded is int && decoded >= 0) return decoded;
  if (decoded is double && decoded.isFinite) {
    final matches = RegExp(
      r'"chunking_identity"\s*:\s*(0|[1-9][0-9]*)(?=\s*[,}])',
    ).allMatches(raw).toList();
    if (matches.length == 1) {
      final exact = BigInt.parse(matches.single.group(1)!);
      if (exact.bitLength == 64 && decoded == exact.toDouble()) {
        return exact.toSigned(64).toInt();
      }
    }
  }
  throw const FormatException('Invalid chunking_identity');
}

void _checkModelOrigin(Object? baseUrl) {
  final uri = baseUrl is String ? Uri.tryParse(baseUrl) : null;
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host != 'github.com' ||
      uri.port != 443 ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.userInfo.isNotEmpty ||
      uri.pathSegments.length != 5 ||
      !_modelReleases.contains(uri.pathSegments.take(4).join('/')) ||
      !RegExp(
        r'^[A-Za-z0-9][A-Za-z0-9_.+-]{0,127}$',
      ).hasMatch(uri.pathSegments.last) ||
      uri.pathSegments.last.contains('..') ||
      uri.pathSegments.last == 'latest') {
    throw const FormatException('Untrusted catalogue artifact origin');
  }
}

final _reservedDeviceName = RegExp(
  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
  caseSensitive: false,
);

SemanticCatalogFile _file(Object? value) {
  if (value is! Map<String, dynamic>) {
    throw const FormatException('Missing catalogue file');
  }
  final name = value['name'];
  final size = value['size'];
  final hash = value['sha256'];
  if (name is! String ||
      !RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$').hasMatch(name) ||
      name.contains('..') ||
      name.endsWith('.') ||
      _reservedDeviceName.hasMatch(name) ||
      size is! int ||
      size < 1 ||
      size > 2000000000 ||
      hash is! String ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
    throw const FormatException('Invalid catalogue file');
  }
  return SemanticCatalogFile(name: name, size: size, sha256: hash);
}

String _slug(Object? value) {
  if (value is! String ||
      !RegExp(r'^[a-z0-9][a-z0-9-]{0,63}$').hasMatch(value)) {
    throw const FormatException('Invalid catalogue ID');
  }
  return value;
}
