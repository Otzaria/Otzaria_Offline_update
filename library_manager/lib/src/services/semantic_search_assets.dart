import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_search_engine/otzaria_search_engine.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

import 'atomic_file.dart' show writeStringAtomically;
import 'download_connections.dart';
import 'github_fetch.dart';
import 'install_timing.dart';
import 'semantic_catalog_handoff.dart';
import 'semantic_catalog_store.dart';
import 'semantic_model_catalog.dart';
import 'semantic_status.dart';
import 'semantic_vectors_plan.dart';
import 'storage_guard.dart';

export 'semantic_status.dart';
export 'semantic_vectors_plan.dart';

typedef SemanticAsset = ({String name, int size, String sha256});

/// The model and vectors the model catalogue recommends: where the model
/// lives, what it must be called, what the vectors' manifest must name.
class SemanticModelSpec {
  const SemanticModelSpec({
    required this.folder,
    required this.baseUrl,
    required this.familyId,
    required this.tokenizerChecksum,
    required this.chunkingIdentity,
    required this.files,
    required this.windowsIdentityJson,
    required this.releasePrefix,
  });

  factory SemanticModelSpec.fromProfile(SemanticCatalogProfile profile) =>
      SemanticModelSpec(
        folder: profile.folder,
        baseUrl: profile.baseUrl,
        familyId: profile.familyId,
        tokenizerChecksum: profile.tokenizerChecksum,
        chunkingIdentity: profile.chunkingIdentity,
        files: [
          for (final file in profile.files)
            (name: file.name, size: file.size, sha256: file.sha256),
        ],
        windowsIdentityJson: profile.identityJson,
        releasePrefix: profile.vectorReleasePrefix,
      );

  SemanticModelGeneration get generation => SemanticModelGeneration.catalog;

  /// The model folder beside the DB.
  final String folder;
  final String baseUrl;

  /// What a vectors manifest's `identity.model.family_id` must be.
  final String familyId;
  final String tokenizerChecksum;

  /// The UInt64 as its signed bit pattern.
  final int chunkingIdentity;

  /// The model files the catalogue lists, with their size and SHA-256.
  final List<SemanticAsset> files;

  /// The exact `model.json` text the engine is handed.
  final String windowsIdentityJson;

  /// The vectors release tag is this prefix plus the library tag.
  final String releasePrefix;
}

/// No vectors release (or none with a manifest yet) for this library version.
class SemanticNotPublishedException implements Exception {
  const SemanticNotPublishedException(this.version);

  final int version;

  @override
  String toString() =>
      AppL10n.strings.libraryDomain.semanticNotPublishedYet(version);
}

/// Published vectors the bundled engine would refuse (`identity.text`);
/// downloading again cannot help.
class SemanticEngineIncompatibleException implements Exception {
  const SemanticEngineIncompatibleException({
    required this.lineTextVersion,
    required this.keyVersion,
    SemanticIncompatibilityReason? reason,
  }) : _reason = reason;

  final int lineTextVersion;
  final int keyVersion;
  final SemanticIncompatibilityReason? _reason;

  /// The vectors were built for a newer engine than this tool bundles.
  bool get toolIsOlder =>
      lineTextVersion > kSemanticEngineText.lineTextVersion ||
      (lineTextVersion == kSemanticEngineText.lineTextVersion &&
          keyVersion > kSemanticEngineText.keyVersion);

  /// Which side must change; the target Otzaria's reasons are set explicitly.
  SemanticIncompatibilityReason get reason =>
      _reason ??
      (toolIsOlder
          ? SemanticIncompatibilityReason.updateTool
          : SemanticIncompatibilityReason.republishAssets);

  @override
  String toString() {
    final strings = AppL10n.strings.libraryDomain;
    return switch (reason) {
      SemanticIncompatibilityReason.updateTool =>
        strings.semanticIncompatibleUpdateTool,
      SemanticIncompatibilityReason.updateOtzaria =>
        strings.semanticIncompatibleUpdateOtzaria,
      SemanticIncompatibilityReason.republishAssets =>
        strings.semanticIncompatibleRepublish,
      SemanticIncompatibilityReason.otzariaUnproven =>
        strings.semanticIncompatibleOtzariaUnproven,
    };
  }
}

typedef SemanticEngineFactory =
    Future<SemanticVectorsEngine> Function(String workDir);

@visibleForTesting
Future<void> disposeSemanticEngineWork(
  SemanticVectorsEngine? engine,
  Directory work,
) async {
  engine?.dispose();
  // A Tantivy reload already running can outlive dispose and write its old path.
  // Moving our scratch directory first keeps that callback outside the deletion.
  late Directory retired;
  for (var attempt = 0; ; attempt++) {
    try {
      retired = await work.rename('${work.path}.retired');
      break;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          ![5, 32].contains(error.osError?.errorCode) ||
          attempt == 9) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
  await retired.delete(recursive: true);
}

/// A vector set as its `CURRENT`/`PREVIOUS` pointer files describe it.
class SemanticInstalledSet {
  const SemanticInstalledSet({
    required this.libraryVersion,
    required this.libraryReleaseTag,
    required this.identityDigest,
    required this.windows,
    this.familyId,
    this.chunkingIdentity,
  });

  final int libraryVersion;
  final String libraryReleaseTag;
  final String identityDigest;

  /// `.otzaria-windows-identity` names this set, as Otzaria requires.
  final bool windows;

  /// `identity.model.family_id` of `set.json`; `null` when it is not there.
  final String? familyId;
  final int? chunkingIdentity;
}

typedef SemanticEngineInfo = ({
  bool present,
  int libraryVersion,
  String identityDigest,
});

/// The engine calls an install needs; a seam so tests run without the
/// native library.
abstract interface class SemanticVectorsEngine {
  Future<SemanticEngineInfo> info(String vectorsDir);

  Future<void> verify(String vectorsDir);

  Future<({int libraryVersion, bool alreadyApplied})> install(
    SemanticVectorsInstallInput input, {
    bool Function()? isCancelled,
  });

  void dispose();
}

class _HttpFailure extends FormatException {
  const _HttpFailure(super.message);
}

class _CorruptLocalFile extends FormatException {
  const _CorruptLocalFile(super.message, this.path);

  final String path;
}

/// A published release that cannot be installed: re-fetching will not help.
typedef _Release = ({
  String releaseTag,
  Map<String, Map> assets,
  Map manifest,
  String digest,
});

class _Unusable extends FormatException {
  const _Unusable(super.message);
}

/// A release that exists but carries no vectors manifest yet.
class _NoManifest extends FormatException {
  const _NoManifest(super.message);
}

class _Remote {
  _Remote({
    required this.releaseTag,
    required this.libraryTag,
    required this.to,
    required this.manifestName,
    required this.manifestBytes,
    required this.manifestSha256,
    required this.files,
    required this.urls,
    required this.identityDigest,
  });

  final String releaseTag;
  final String libraryTag;
  final int to;
  final String manifestName;
  final List<int> manifestBytes;
  final String manifestSha256;
  final List<SemanticAsset> files;
  final Map<String, String> urls;
  final String identityDigest;

  SemanticAsset get manifest =>
      (name: manifestName, size: manifestBytes.length, sha256: manifestSha256);
}

/// `semantic.json`: what the mirror holds for one library tag.
class _Meta {
  const _Meta({
    required this.releasePrefix,
    required this.libraryTag,
    required this.libraryVersion,
    required this.base,
    required this.identityDigest,
    this.vectorsFolder = 'vectors',
  });

  /// The catalogue's vectors prefix this base was published under.
  final String releasePrefix;
  final String libraryTag;
  final int libraryVersion;
  final SemanticAsset base;
  final String identityDigest;
  final String vectorsFolder;

  String get releaseTag => '$releasePrefix$libraryTag';

  // Old launchers read only the top-level tag and version.
  Map<String, Object?> toJson() => {
    'generation': SemanticModelGeneration.catalog.id,
    'family': SemanticVectorsFamily.windows.id,
    'kind': 'base',
    'releasePrefix': releasePrefix,
    'libraryTag': libraryTag,
    'libraryVersion': libraryVersion,
    'identityDigest': identityDigest,
    'vectorsFolder': vectorsFolder,
    'base': {'name': base.name, 'size': base.size, 'sha256': base.sha256},
  };
}

class _LoadedUnit {
  const _LoadedUnit({
    required this.manifest,
    required this.files,
    required this.segmentSize,
    required this.identityDigest,
  });

  final SemanticAsset manifest;
  final List<SemanticAsset> files;
  final int segmentSize;
  final String identityDigest;
}

/// Why the model catalogue did not (fully) serve a check or a download.
enum SemanticCatalogIssue {
  /// The online refresh got no usable answer.
  unreachable,

  /// The online answer is not a valid catalogue.
  invalid,

  /// The online answer is older than the stored catalogue.
  older,

  /// The drive holds no catalogue and none could be fetched.
  missing,

  /// The stored catalogue no longer parses.
  storedInvalid,

  /// A valid catalogue recommends no model: smart search is not offered.
  noRecommendation,
}

class SemanticSearchAssets {
  SemanticSearchAssets({
    http.Client? httpClient,
    ExternalLibrary? nativeLibrary,
    DownloadScheduler? scheduler,
    int? Function(String)? freeBytesFor,
    bool Function(String)? removableProbe,
    WriteSpeedProbe? writeProbe,
    SemanticEngineFactory? engineFactory,
    bool mirrorReadOnly = false,
    @visibleForTesting Uri? catalogUrl,
    void Function(SemanticCatalogIssue issue)? onCatalogIssue,
  }) : _injectedClient = httpClient,
       _nativeLibrary = nativeLibrary,
       _scheduler = scheduler ?? DownloadScheduler(),
       _freeBytesFor = freeBytesFor ?? DiskSpaceProbe.freeBytesFor,
       _removableProbe = removableProbe,
       _writeProbe = writeProbe,
       _mirrorReadOnly = mirrorReadOnly,
       _engineFactory = engineFactory,
       _catalogUrl = catalogUrl,
       _onCatalogIssue = onCatalogIssue,
       _ownsClient = httpClient == null;

  final http.Client? _injectedClient;
  http.Client? _createdClient;
  http.Client get _client =>
      _injectedClient ?? (_createdClient ??= http.Client());
  Duration timeout = const Duration(seconds: 30);
  Duration stallTimeout = const Duration(minutes: 5);
  final DownloadScheduler _scheduler;
  final int? Function(String) _freeBytesFor;
  final bool Function(String)? _removableProbe;
  final WriteSpeedProbe? _writeProbe;

  /// `mirror/` אינה כתיבה: קובץ שנכשל ב-hash אינו נמחק ממנה.
  final bool _mirrorReadOnly;
  final bool _ownsClient;
  final ExternalLibrary? _nativeLibrary;
  final SemanticEngineFactory? _engineFactory;
  final Uri? _catalogUrl;
  final void Function(SemanticCatalogIssue issue)? _onCatalogIssue;
  bool _catalogRefreshed = false;
  SemanticModelCatalog? _candidate;

  static const manifestFileName = 'semantic.json';
  static const windowsIdentityFileName = '.otzaria-windows-identity';

  String get _name => AppL10n.strings.libraryDomain.companionSemanticName;
  Never _invalid() => throw FormatException(
    AppL10n.strings.libraryDomain.companionAssetMissingInRelease(_name),
  );

  _HttpFailure _failure(int status) => _HttpFailure(
    AppL10n.strings.libraryDomain.companionAssetHttpFailure(_name, status),
  );

  Never _httpFailure(int status) => throw _failure(status);

  void dispose() {
    if (_ownsClient) _createdClient?.close();
  }

  static void _cancel(bool Function()? isCancelled) {
    if (isCancelled?.call() ?? false) throw const PatchDownloadCancelled();
  }

  static bool _plain(String name) =>
      RegExp(r'^[A-Za-z0-9][A-Za-z0-9._+-]*$').hasMatch(name);

  static bool _sha(String value) => RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

  Uri _url(Object? value, String releaseTag) {
    final uri = value is String ? Uri.tryParse(value) : null;
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != 'github.com' ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        uri.pathSegments.length != 6 ||
        uri.pathSegments.take(5).join('/') !=
            'Otzaria/SeforimLibrary/releases/download/$releaseTag' ||
        !_plain(uri.pathSegments.last)) {
      _invalid();
    }
    return uri;
  }

  String _publishedManifestSha(Map asset, Object? releaseBody) {
    final name = asset['name'] as String;
    final body = releaseBody is String ? releaseBody.toLowerCase() : '';
    final at = body.indexOf(name.toLowerCase());
    final hashes = RegExp(r'\b[0-9a-f]{64}\b');
    final all = hashes.allMatches(body).map((match) => match.group(0)!).toSet();
    final after = at >= 0
        ? hashes.firstMatch(body.substring(at + name.length))?.group(0)
        : null;
    final notes = after ?? (all.length == 1 ? all.single : null);
    final assetDigest = asset['digest'];
    final digest = assetDigest is String && assetDigest.startsWith('sha256:')
        ? assetDigest.substring(7).toLowerCase()
        : null;
    if ((notes == null && digest == null) ||
        (digest != null && !_sha(digest)) ||
        (notes != null && digest != null && notes != digest)) {
      _invalid();
    }
    return notes ?? digest!;
  }

  int _version(String libraryTag) => _tagVersion(libraryTag) ?? _invalid();

  Future<_Release?> _fetchRelease(String releaseTag) async {
    final response = await githubGet(
      _client,
      Uri.parse(
        'https://api.github.com/repos/Otzaria/SeforimLibrary/releases/tags/$releaseTag',
      ),
      timeout: timeout,
    );
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      _httpFailure(response.statusCode);
    }
    final Object? release;
    try {
      release = decodeGithubJson(response);
    } on FormatException {
      // A cut-off API reply is a transfer fault, not an unpublished release.
      throw _HttpFailure(
        AppL10n.strings.libraryDomain.companionAssetMissingInRelease(_name),
      );
    }
    if (release is! Map ||
        release['tag_name'] != releaseTag ||
        release['assets'] is! List) {
      _invalid();
    }
    final manifests = <Map>[];
    final assets = <String, Map>{};
    for (final asset in release['assets'] as List) {
      if (asset is! Map ||
          asset['name'] is! String ||
          !_plain(asset['name'] as String) ||
          asset['size'] is! int ||
          (asset['size'] as int) < 0 ||
          assets.containsKey(asset['name'])) {
        _invalid();
      }
      final name = asset['name'] as String;
      assets[name] = asset;
      if (name.startsWith('otzaria-vectors-') &&
          name.endsWith('.manifest.json')) {
        manifests.add(asset);
      }
    }
    if (manifests.isEmpty) {
      throw _NoManifest(
        AppL10n.strings.libraryDomain.companionAssetMissingInRelease(_name),
      );
    }
    if (manifests.length != 1) {
      _invalid();
    }
    final manifest = manifests.single;
    return (
      releaseTag: releaseTag,
      assets: assets,
      manifest: manifest,
      digest: _publishedManifestSha(manifest, release['body']),
    );
  }

  Map _publishedAsset(Map<String, Map> assets, SemanticAsset file) {
    final asset = assets[file.name];
    if (asset == null || asset['size'] != file.size) {
      _invalid();
    }
    final published = asset['digest'];
    if (published is String &&
        published.startsWith('sha256:') &&
        published.substring(7).toLowerCase() != file.sha256) {
      _invalid();
    }
    return asset;
  }

  /// Downloads and verifies the manifest of [release].
  Future<_Remote> _remote(
    _Release release, {
    required String libraryTag,
    required int version,
    required SemanticModelSpec spec,
    bool Function()? isCancelled,
  }) async {
    _cancel(isCancelled);
    final manifestAsset = release.manifest;
    final response = await githubGet(
      _client,
      _url(manifestAsset['browser_download_url'], release.releaseTag),
      timeout: timeout,
      headers: githubUserAgentHeaders,
    );
    if (response.statusCode != 200) {
      _httpFailure(response.statusCode);
    }
    final bytes = response.bodyBytes;
    if (manifestAsset['size'] != bytes.length) {
      // A short body is a transfer fault: retrying beats a multi-GB base.
      throw _HttpFailure(
        AppL10n.strings.libraryDomain.companionAssetMissingInRelease(_name),
      );
    }
    final digest = Sha256Stream.ofBytes(bytes);
    if (release.digest != digest) {
      _invalid();
    }
    // The bytes are the published ones now, so any fault below is the release's.
    try {
      return _remoteOf(release, bytes, digest, libraryTag, version, spec);
    } on FormatException catch (error) {
      throw _Unusable(error.message);
    }
  }

  _Remote _remoteOf(
    _Release release,
    List<int> bytes,
    String digest,
    String libraryTag,
    int version,
    SemanticModelSpec spec,
  ) {
    final Object? manifest;
    try {
      manifest = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      _invalid();
    }
    final parsed = _vectors(
      manifest,
      tag: libraryTag,
      version: version,
      spec: spec,
    );
    return _Remote(
      releaseTag: release.releaseTag,
      libraryTag: libraryTag,
      to: version,
      manifestName: release.manifest['name'] as String,
      manifestBytes: bytes,
      manifestSha256: digest,
      files: parsed.files,
      urls: {
        for (final file in parsed.files)
          file.name: _url(
            _publishedAsset(release.assets, file)['browser_download_url'],
            release.releaseTag,
          ).toString(),
      },
      identityDigest: parsed.identityDigest,
    );
  }

  SemanticCatalogStore _catalogStore(String mirrorDir) => SemanticCatalogStore(
    mirrorDir,
    client: _client,
    url: _catalogUrl,
    timeout: timeout,
  );

  /// The recommended model of the catalogue stored in the mirror; `null` when
  /// there is none or it recommends nothing.
  SemanticModelSpec? _storedSpec(String mirrorDir) {
    final profile = SemanticCatalogStore(mirrorDir).load()?.preferred;
    return profile == null ? null : SemanticModelSpec.fromProfile(profile);
  }

  /// A newer catalogue stays in memory until [_commitCatalog], after its sync
  /// succeeded; any answer that changes nothing goes to the issue callback.
  Future<SemanticModelSpec?> _specAfterRefresh(String mirrorDir) async {
    final onIssue = _onCatalogIssue;
    final store = _catalogStore(mirrorDir);
    if (!_catalogRefreshed && !_mirrorReadOnly) {
      _catalogRefreshed = true;
      final result = await store.fetch();
      _candidate = result.candidate;
      final issue = switch (result.outcome) {
        SemanticCatalogRefresh.unreachable => SemanticCatalogIssue.unreachable,
        SemanticCatalogRefresh.invalid => SemanticCatalogIssue.invalid,
        SemanticCatalogRefresh.older => SemanticCatalogIssue.older,
        _ => null,
      };
      if (issue != null) onIssue?.call(issue);
    }
    final catalog = _candidate ?? store.load();
    if (catalog == null) {
      onIssue?.call(
        store.exists
            ? SemanticCatalogIssue.storedInvalid
            : SemanticCatalogIssue.missing,
      );
      return null;
    }
    final profile = catalog.preferred;
    if (profile == null) {
      onIssue?.call(SemanticCatalogIssue.noRecommendation);
      return null;
    }
    return SemanticModelSpec.fromProfile(profile);
  }

  Future<void> _commitCatalog(String mirrorDir, {_Meta? meta}) async {
    if (_mirrorReadOnly) return;
    final candidate =
        _candidate ?? (meta == null ? null : _catalogStore(mirrorDir).load());
    if (candidate == null) return;
    await _catalogStore(mirrorDir).commit(
      candidate,
      mirrorManifest: meta == null ? null : _mirrorJson(meta),
    );
    _candidate = null;
  }

  /// חסם עליון למה ש-[sync] יוריד לפי [peekPending] האחרון: כל נכסי ה-release
  /// וכל קובצי המודל. `null` כשההצצה לא הצליחה.
  int? get peekedPendingBytes => _peekedPendingBytes;
  int? _peekedPendingBytes;

  int _modelDownloadBytes(SemanticModelSpec spec) =>
      spec.files.fold<int>(0, (sum, file) => sum + file.size);

  /// Set by [peekPending] when a published release is known unreadable by
  /// the bundled engine, which is why nothing is offered.
  SemanticEngineIncompatibleException? get peekedIncompatibility =>
      _peekedIncompatibility;
  SemanticEngineIncompatibleException? _peekedIncompatibility;

  /// Set by [peekPending] when nothing is pending and no vectors are
  /// published (no release, or no manifest yet).
  int? get peekedNotPublished => _peekedNotPublished;
  int? _peekedNotPublished;

  Future<bool> peekPending({
    required String mirrorDir,
    required String libraryTag,
  }) async {
    _peekedPendingBytes = null;
    _peekedIncompatibility = null;
    _peekedNotPublished = null;
    final version = _version(libraryTag);
    final spec = await _specAfterRefresh(mirrorDir);
    if (spec == null) {
      _peekedPendingBytes = 0;
      return false;
    }
    final _Release? fetched;
    try {
      fetched = await _fetchRelease('${spec.releasePrefix}$libraryTag');
    } on _NoManifest {
      _peekedNotPublished = version;
      _peekedPendingBytes = 0;
      return false;
    }
    if (fetched == null) {
      _peekedNotPublished = version;
      _peekedPendingBytes = 0;
      return false;
    }
    final remote = fetched.manifest;
    final recorded = await _recorded(mirrorDir, fetched);
    if (recorded != null) {
      _peekedIncompatibility = recorded;
      _peekedPendingBytes = 0;
      return false;
    }
    bool sameBase(_Meta? meta) =>
        meta != null &&
        meta.releasePrefix == spec.releasePrefix &&
        meta.libraryTag == libraryTag &&
        meta.base.name == remote['name'] &&
        meta.base.size == remote['size'] &&
        meta.base.sha256 == fetched!.digest;
    SemanticEngineIncompatibleException? held;
    ({_Meta meta, _LoadedUnit unit})? local;
    try {
      local = await _load(mirrorDir, version, spec, reportIncompatible: true);
    } on SemanticEngineIncompatibleException catch (fault) {
      held = fault;
    }
    if (held != null && sameBase((await _readDrive(mirrorDir)).meta)) {
      _peekedIncompatibility = held;
      _peekedPendingBytes = 0;
      return false;
    }
    if (local == null || !sameBase(local.meta)) {
      try {
        await _remote(
          fetched,
          libraryTag: libraryTag,
          version: version,
          spec: spec,
        );
      } on SemanticEngineIncompatibleException catch (fault) {
        await _recordIncompatible(mirrorDir, fetched, fault);
        _peekedIncompatibility = fault;
        _peekedPendingBytes = 0;
        return false;
      }
      _peekedPendingBytes = fetched.assets.values.fold<int>(
        _modelDownloadBytes(spec),
        (sum, asset) => sum + (asset['size'] as int),
      );
      return true;
    }
    for (final file in local.unit.files) {
      _publishedAsset(fetched.assets, file);
    }
    _peekedPendingBytes = 0;
    return false;
  }

  /// Names a release's manifest and assets, so a release whose upload
  /// finished later is judged again.
  static String _rejectionKey(_Release release) => Sha256Stream.ofBytes(
    utf8.encode(
      [
        release.digest,
        for (final MapEntry(:key, :value) in release.assets.entries)
          '$key:${value['size']}:${value['state']}',
      ].join('|'),
    ),
  );

  /// The hint [sync] leaves beside `semantic.json`: a release found unreadable
  /// costs a manifest, and the light check must not offer it again.
  static const incompatibleFileName = 'semantic-incompatible.json';

  Future<Map<String, Map>> _recordedIncompatible(String mirrorDir) async {
    try {
      final value = jsonDecode(
        await File(p.join(mirrorDir, incompatibleFileName)).readAsString(),
      );
      final engine = value is Map ? value['engine'] : null;
      final releases = value is Map ? value['releases'] : null;
      if (engine is! Map ||
          engine['lineTextVersion'] != kSemanticEngineText.lineTextVersion ||
          engine['keyVersion'] != kSemanticEngineText.keyVersion ||
          releases is! Map) {
        return {};
      }
      return {
        for (final MapEntry(:key, :value) in releases.entries)
          if (key is String && value is Map) key: value,
      };
    } on FileSystemException {
      return {};
    } on FormatException {
      return {};
    }
  }

  Future<SemanticEngineIncompatibleException?> _recorded(
    String mirrorDir,
    _Release release,
  ) async {
    final entry = (await _recordedIncompatible(mirrorDir))[release.releaseTag];
    final line = entry?['lineTextVersion'];
    final key = entry?['keyVersion'];
    if (entry == null ||
        entry['key'] != _rejectionKey(release) ||
        line is! int ||
        key is! int) {
      return null;
    }
    return SemanticEngineIncompatibleException(
      lineTextVersion: line,
      keyVersion: key,
    );
  }

  Future<void> _recordIncompatible(
    String mirrorDir,
    _Release release,
    SemanticEngineIncompatibleException fault,
  ) async {
    final releases = await _recordedIncompatible(mirrorDir);
    releases[release.releaseTag] = {
      'key': _rejectionKey(release),
      'lineTextVersion': fault.lineTextVersion,
      'keyVersion': fault.keyVersion,
    };
    try {
      await Directory(mirrorDir).create(recursive: true);
      await writeStringAtomically(
        p.join(mirrorDir, incompatibleFileName),
        jsonEncode({
          'engine': {
            'lineTextVersion': kSemanticEngineText.lineTextVersion,
            'keyVersion': kSemanticEngineText.keyVersion,
          },
          'releases': releases,
        }),
      );
    } on FileSystemException {
      // A hint for the light check only; the incompatibility is what is thrown.
    }
  }

  Future<void> sync({
    required String mirrorDir,
    required String libraryTag,
    void Function(String)? onStage,
    void Function(int, int?)? onBytesProgress,
    bool Function()? isCancelled,
  }) async {
    _cancel(isCancelled);
    final version = _version(libraryTag);
    final spec = await _specAfterRefresh(mirrorDir);
    _cancel(isCancelled);
    if (spec == null) {
      await _commitCatalog(mirrorDir);
      return;
    }
    onStage?.call(AppL10n.strings.libraryDomain.semanticDownloading);
    final _Release? release;
    try {
      release = await _fetchRelease('${spec.releasePrefix}$libraryTag');
    } on _NoManifest {
      throw SemanticNotPublishedException(version);
    }
    if (release == null) throw SemanticNotPublishedException(version);
    final _Remote remote;
    try {
      remote = await _remote(
        release,
        libraryTag: libraryTag,
        version: version,
        spec: spec,
        isCancelled: isCancelled,
      );
    } on SemanticEngineIncompatibleException catch (fault) {
      await _recordIncompatible(mirrorDir, release, fault);
      rethrow;
    }
    _cancel(isCancelled);
    final previous = await _readDrive(mirrorDir);
    final old = previous.meta;
    final sameAssets =
        old != null &&
        old.libraryTag == libraryTag &&
        old.releasePrefix == spec.releasePrefix &&
        old.identityDigest == remote.identityDigest &&
        old.base.sha256 == remote.manifestSha256;
    final isolated =
        previous.fileExists &&
        !sameAssets &&
        (old == null || old.libraryTag == libraryTag);
    final meta = _Meta(
      releasePrefix: spec.releasePrefix,
      libraryTag: libraryTag,
      libraryVersion: version,
      base: remote.manifest,
      identityDigest: remote.identityDigest,
      vectorsFolder: sameAssets
          ? old.vectorsFolder
          : isolated
          ? 'vectors-${Sha256Stream.ofBytes(utf8.encode('${spec.folder}|${remote.manifestSha256}'))}'
          : 'vectors',
    );
    final generation = p.join(mirrorDir, libraryTag);
    final reused = <String, ({String source, int size})>{};
    final downloadModels = <SemanticAsset>[];
    for (final file in spec.files) {
      final source = await reusableModelSource(
        mirrorDir: mirrorDir,
        libraryTag: libraryTag,
        file: file,
        spec: spec,
        isCancelled: isCancelled,
      );
      if (source != null) {
        reused[p.join(generation, spec.folder, file.name)] = (
          source: source,
          size: file.size,
        );
      } else {
        downloadModels.add(file);
      }
    }
    final progress = ByteProgressAggregator(
      totalBytes: [
        ...downloadModels,
        ...remote.files,
      ].fold<int>(0, (sum, file) => sum + file.size),
      onProgress: onBytesProgress,
    );
    final jobs = <({SemanticAsset file, String url, String dest})>[
      for (final file in downloadModels)
        (
          file: file,
          url: '${spec.baseUrl}/${file.name}',
          dest: p.join(generation, spec.folder, file.name),
        ),
      for (final file in remote.files)
        (
          file: file,
          url: remote.urls[file.name]!,
          dest: p.join(generation, meta.vectorsFolder, file.name),
        ),
    ]..sort((a, b) => b.file.size.compareTo(a.file.size));
    final slots = <ByteProgressSlot>[];
    for (final job in jobs) {
      final existing = await _completeLength(job.dest, job.file.size);
      slots.add(progress.slot(existingBytes: existing));
    }
    final downloaders = <PatchDownloader>[];
    Future<double?>? measured;
    final probe =
        _writeProbe ?? (d) => driveWriteSpeed(d, isCancelled: isCancelled);
    try {
      for (final job in jobs) {
        downloaders.add(
          newDownloader(
            maxConnections: await connectionsForAsset(
              _scheduler,
              job.dest,
              token: job.file.sha256,
              removableProbe: _removableProbe,
              // One measurement of the mirror drive serves every asset.
              writeProbe: (_) => measured ??= probe(mirrorDir),
              isCancelled: isCancelled,
            ),
          ),
        );
      }
      await _ensureMirrorSpace(
        mirrorDir: mirrorDir,
        jobs: jobs,
        reused: reused,
        manifestBytes: remote.manifestBytes.length,
        downloaders: downloaders,
      );
      progress.announce();
      _cancel(isCancelled);
      await Directory(p.join(generation, spec.folder)).create(recursive: true);
      await Directory(
        p.join(generation, meta.vectorsFolder),
      ).create(recursive: true);
      for (final entry in reused.entries) {
        final target = entry.key;
        if (p.equals(entry.value.source, target)) continue;
        _cancel(isCancelled);
        final temporary = '$target.tmp';
        await File(entry.value.source).copy(temporary);
        await File(temporary).rename(target);
      }
      // Verifying and assembling touch the drive; they are stages, never
      // counted as network.
      final verifying = <String, (bool, int)>{};
      void showLocalWork(String name, int? percent, {bool assembling = false}) {
        final next = percent == null ? null : (assembling, percent);
        if (next == null) {
          if (verifying.remove(name) == null) return;
        } else if (verifying[name] == next) {
          return;
        } else {
          verifying[name] = next;
        }
        final strings = AppL10n.strings.libraryDomain;
        onStage?.call(
          verifying.isEmpty
              ? strings.semanticDownloading
              : [
                  for (final MapEntry(:key, value: (assembly, value))
                      in verifying.entries)
                    assembly
                        ? strings.exportAssembling(
                            libraryTag,
                            p.basename(key),
                            value,
                          )
                        : strings.exportVerifying(
                            libraryTag,
                            p.basename(key),
                            value,
                          ),
                ].join('\n'),
        );
      }

      await _scheduler.run<void>([
        for (final (index, job) in jobs.indexed)
          () async {
            _cancel(isCancelled);
            final slot = slots[index];
            try {
              await downloaders[index].downloadToFile(
                url: job.url,
                destPath: job.dest,
                expectedSize: job.file.size,
                expectedSha256: job.file.sha256,
                resumeToken: job.file.sha256,
                // The engine verifies a prefix before resuming: bytes arriving
                // end that asset's local-work stage.
                onProgress: (done, total) {
                  showLocalWork(job.dest, null);
                  slot.report(done, total);
                },
                onExistingBytes: slot.markExisting,
                onVerifyProgress: (done, total) => showLocalWork(
                  job.dest,
                  total > 0 ? (done * 100 ~/ total).clamp(0, 100) : 0,
                ),
                onAssembleProgress: (done, total) => showLocalWork(
                  job.dest,
                  total > 0 ? (done * 100 ~/ total).clamp(0, 100) : 0,
                  assembling: true,
                ),
                isCancelled: isCancelled,
              );
            } finally {
              showLocalWork(job.dest, null);
            }
          },
      ]);
      _cancel(isCancelled);
      await File(
        p.join(generation, meta.vectorsFolder, remote.manifestName),
      ).writeAsBytes(remote.manifestBytes, flush: true);
      _cancel(isCancelled);
      await _commitCatalog(mirrorDir, meta: meta);
      // The cache publishes catalogue and plan together; this is a legacy index.
      try {
        await writeStringAtomically(
          p.join(mirrorDir, manifestFileName),
          jsonEncode(_mirrorJson(meta)),
        );
      } on FileSystemException {
        // Current readers use the committed plan even if the index is locked.
      }
      await pruneOldGenerations(mirrorDir, libraryTag);
      await _pruneUnplanned(p.join(generation, meta.vectorsFolder), {
        remote.manifestName,
        for (final file in remote.files) file.name,
      });
      final modelFolders = SemanticCatalogStore(mirrorDir).modelFolders;
      await for (final entry in Directory(
        generation,
      ).list(followLinks: false)) {
        final name = p.basename(entry.path);
        final oldVectors =
            name != meta.vectorsFolder &&
            RegExp(r'^vectors(-[0-9a-f]{64})?$').hasMatch(name);
        final oldModel = name != spec.folder && modelFolders.contains(name);
        if (entry is Directory && (oldVectors || oldModel)) {
          try {
            await _pruneGeneration(entry);
          } on FileSystemException {
            continue;
          }
        }
      }
    } on FileSystemException catch (error, stack) {
      throwStorageAware(error, stack, mirrorDir);
    } finally {
      for (final downloader in downloaders) {
        downloader.dispose();
      }
    }
  }

  /// Why the vectors the mirror holds for [libraryVersion] cannot be
  /// installed, or `null` when they can (or none are held).
  Future<SemanticEngineIncompatibleException?> incompatibility({
    required String mirrorDir,
    required int libraryVersion,
  }) async {
    final spec = _storedSpec(mirrorDir);
    if (spec == null) return null;
    try {
      await _load(mirrorDir, libraryVersion, spec, reportIncompatible: true);
      return null;
    } on SemanticEngineIncompatibleException catch (fault) {
      return fault;
    }
  }

  Future<String?> reusableModelSource({
    required String mirrorDir,
    required String libraryTag,
    required SemanticAsset file,
    required SemanticModelSpec spec,
    bool Function()? isCancelled,
  }) async {
    final root = Directory(mirrorDir);
    if (!await root.exists()) return null;
    final names = <String>[libraryTag];
    await for (final entry in root.list(followLinks: false)) {
      final name = p.basename(entry.path);
      if (entry is Directory &&
          name != libraryTag &&
          _libraryTag.hasMatch(name)) {
        names.add(name);
      }
    }
    for (final name in names) {
      final path = p.join(mirrorDir, name, spec.folder, file.name);
      if (await _matches(path, file, isCancelled)) return path;
    }
    return null;
  }

  Future<void> pruneOldGenerations(String mirrorDir, String keepTag) async {
    try {
      await for (final entry in Directory(mirrorDir).list(followLinks: false)) {
        final name = p.basename(entry.path);
        if (entry is! Directory ||
            name == keepTag ||
            !_libraryTag.hasMatch(name)) {
          continue;
        }
        try {
          await _pruneGeneration(entry);
        } on FileSystemException {
          continue;
        }
      }
    } on FileSystemException {
      return;
    }
  }

  // Retain lock inodes even after their generation leaves the manifest.
  Future<void> _pruneGeneration(Directory dir) async {
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is Directory) {
        await _pruneGeneration(entry);
      } else if (p.extension(entry.path).toLowerCase() != '.lock') {
        await entry.delete();
      }
    }
    if (await dir.list(followLinks: false).isEmpty) await dir.delete();
  }

  ({List<SemanticAsset> files, int segmentSize, String identityDigest})
  _vectors(
    Object? manifest, {
    required String tag,
    required int version,
    required SemanticModelSpec spec,
  }) {
    if (manifest is! Map ||
        manifest['kind'] != 'base' ||
        manifest['toLibraryVersion'] != version ||
        manifest['libraryReleaseTag'] != tag ||
        manifest['files'] is! List ||
        manifest['segment'] is! Map ||
        (manifest['segment'] as Map)['size'] is! int ||
        ((manifest['segment'] as Map)['size'] as int) < 0) {
      _invalid();
    }
    final files = <SemanticAsset>[];
    for (final entry in manifest['files'] as List) {
      if (entry is! Map ||
          entry['file'] is! String ||
          entry['size'] is! int ||
          entry['sha256'] is! String) {
        _invalid();
      }
      final name = entry['file'] as String;
      final size = entry['size'] as int;
      final sha = (entry['sha256'] as String).toLowerCase();
      if (!_plain(name) ||
          size < 0 ||
          !_sha(sha) ||
          files.any((f) => f.name == name)) {
        _invalid();
      }
      files.add((name: name, size: size, sha256: sha));
    }
    if (files.isEmpty) {
      _invalid();
    }
    final identity = manifest['identity'];
    final model = identity is Map ? identity['model'] : null;
    if (model is! Map ||
        model['family_id'] != spec.familyId ||
        model['tokenizer_checksum'] != spec.tokenizerChecksum ||
        !_sameChunking(model['chunking_identity'], spec.chunkingIdentity)) {
      _invalid();
    }
    final text = (identity as Map)['text'];
    // A manifest built before these fields existed reads as version 0.
    final rawLine = text is Map ? text['line_text_version'] : null;
    final rawKey = text is Map ? text['key_version'] : null;
    final lineText = rawLine is int ? rawLine : 0;
    final keyVersion = rawKey is int ? rawKey : 0;
    if (lineText != kSemanticEngineText.lineTextVersion ||
        keyVersion != kSemanticEngineText.keyVersion) {
      throw SemanticEngineIncompatibleException(
        lineTextVersion: lineText,
        keyVersion: keyVersion,
      );
    }
    final digest = manifest['identityDigest'];
    if (digest is! String || !_sha(digest)) {
      _invalid();
    }
    return (
      files: files,
      segmentSize: (manifest['segment'] as Map)['size'] as int,
      identityDigest: digest,
    );
  }

  /// A UInt64 above the signed range reaches Dart as a double.
  static bool _sameChunking(Object? value, int expected) {
    if (value is int) return value == expected;
    return value is double &&
        value.isFinite &&
        value == BigInt.from(expected).toUnsigned(64).toDouble();
  }

  static SemanticAsset? _assetOf(Object? name, Object? size, Object? sha) =>
      name is String &&
          _plain(name) &&
          size is int &&
          size >= 0 &&
          sha is String &&
          _sha(sha)
      ? (name: name, size: size, sha256: sha)
      : null;

  static final _libraryTag = RegExp(r'^v(\d+)-[A-Za-z0-9._+-]+$');

  static int? _tagVersion(Object? tag) => tag is String
      ? int.tryParse(_libraryTag.firstMatch(tag)?.group(1) ?? '')
      : null;

  /// The `semantic.json` document: the catalogue plan at the top level, where
  /// old launchers look for a tag and version, and again under `plans`.
  Map<String, Object?> _mirrorJson(_Meta meta) => {
    ...meta.toJson(),
    'plans': [meta.toJson()],
  };

  /// What `semantic.json` says. [foreign] marks a readable document whose
  /// records are of an earlier format: they are ignored and left in place.
  /// [complete] false is a document this tool could not read, not "no file".
  Future<({_Meta? meta, bool fileExists, bool complete, bool foreign})>
  _readDrive(String mirrorDir, {bool requireRead = false}) async {
    final published = SemanticCatalogStore(mirrorDir).mirrorManifest;
    final file = File(p.join(mirrorDir, manifestFileName));
    bool exists;
    try {
      exists = published != null || await file.exists();
    } on FileSystemException {
      if (requireRead) rethrow;
      exists = true;
    }
    if (!exists) {
      return (meta: null, fileExists: false, complete: true, foreign: false);
    }
    const unreadable = (
      meta: null,
      fileExists: true,
      complete: false,
      foreign: false,
    );
    try {
      final value = published ?? jsonDecode(await file.readAsString());
      if (value is! Map<String, dynamic> ||
          value['libraryVersion'] is! int ||
          _tagVersion(value['libraryTag']) != value['libraryVersion']) {
        return unreadable;
      }
      final raw = value['plans'];
      if (raw is List) {
        for (final entry in raw) {
          if (entry is Map<String, dynamic>) {
            final meta = _parseMeta(entry, value);
            if (meta != null) {
              return (
                meta: meta,
                fileExists: true,
                complete: true,
                foreign: false,
              );
            }
          }
        }
      }
      return (meta: null, fileExists: true, complete: true, foreign: true);
    } on FileSystemException {
      if (requireRead) rethrow;
      return unreadable;
    } on FormatException {
      return unreadable;
    }
  }

  _Meta? _parseMeta(Map<String, dynamic> value, Map<String, dynamic> top) {
    final prefix = value['releasePrefix'];
    final digest = value['identityDigest'];
    final rawBase = value['base'];
    final vectorsFolder = value['vectorsFolder'] ?? 'vectors';
    final base = rawBase is Map
        ? _assetOf(rawBase['name'], rawBase['size'], rawBase['sha256'])
        : null;
    if (value['generation'] != SemanticModelGeneration.catalog.id ||
        value['libraryTag'] != top['libraryTag'] ||
        value['libraryVersion'] != top['libraryVersion'] ||
        prefix is! String ||
        !RegExp(r'^vectors-[a-z0-9][a-z0-9-]*-$').hasMatch(prefix) ||
        digest is! String ||
        !_sha(digest) ||
        base == null ||
        vectorsFolder is! String ||
        !RegExp(r'^vectors(-[0-9a-f]{64})?$').hasMatch(vectorsFolder)) {
      return null;
    }
    return _Meta(
      releasePrefix: prefix,
      libraryTag: value['libraryTag'] as String,
      libraryVersion: value['libraryVersion'] as int,
      base: base,
      identityDigest: digest,
      vectorsFolder: vectorsFolder,
    );
  }

  /// The library version the drive holds smart-search data for.
  Future<int?> mirroredVersion(String mirrorDir) async =>
      (await _readDrive(mirrorDir)).meta?.libraryVersion;

  Future<({_Meta meta, _LoadedUnit unit})?> _load(
    String mirrorDir,
    int version,
    SemanticModelSpec spec, {
    bool reportIncompatible = false,
  }) async {
    try {
      return await _loadSource(mirrorDir, version, spec, requireRead: false);
    } on IOException {
      return null;
    } on FormatException {
      return null;
    } on SemanticEngineIncompatibleException {
      if (reportIncompatible) rethrow;
      return null;
    }
  }

  Future<({_Meta meta, _LoadedUnit unit})?> _loadSource(
    String mirrorDir,
    int version,
    SemanticModelSpec spec, {
    bool requireRead = true,
  }) async {
    try {
      final meta = (await _readDrive(mirrorDir, requireRead: requireRead)).meta;
      if (meta == null ||
          meta.libraryVersion != version ||
          meta.releasePrefix != spec.releasePrefix) {
        return null;
      }
      final dir = p.join(mirrorDir, meta.libraryTag);
      for (final file in spec.files) {
        await _requireSize(p.join(dir, spec.folder, file.name), file);
      }
      final path = p.join(dir, meta.vectorsFolder, meta.base.name);
      await _verify(path, meta.base);
      final text = await File(path).readAsString();
      final ({
        List<SemanticAsset> files,
        int segmentSize,
        String identityDigest,
      })
      parsed;
      try {
        parsed = _vectors(
          jsonDecode(text),
          tag: meta.libraryTag,
          version: meta.libraryVersion,
          spec: spec,
        );
      } on FormatException {
        // _vectors speaks of the website; this manifest came from the drive.
        throw FormatException(
          AppL10n.strings.libraryDomain.semanticStatusDriveUnreadable,
        );
      }
      if (parsed.identityDigest != meta.identityDigest) return null;
      for (final file in parsed.files) {
        await _requireSize(p.join(dir, meta.vectorsFolder, file.name), file);
      }
      return (
        meta: meta,
        unit: _LoadedUnit(
          manifest: meta.base,
          files: parsed.files,
          segmentSize: parsed.segmentSize,
          identityDigest: parsed.identityDigest,
        ),
      );
    } on FileSystemException catch (error, stack) {
      throwStorageAware(error, stack, mirrorDir);
    }
  }

  /// Whether installing from the drive is the next step; see [assess] for
  /// every other outcome.
  Future<bool> pending({
    required String mirrorDir,
    required String dbPath,
    required int libraryVersion,
    String? vectorsRootPath,
    bool preferencesReady = true,
    bool needsBase = false,
    void Function()? onRecoveryVerified,
  }) async => (await assess(
    mirrorDir: mirrorDir,
    dbPath: dbPath,
    libraryVersion: libraryVersion,
    vectorsRootPath: vectorsRootPath,
    preferencesReady: preferencesReady,
    needsBase: needsBase,
    onRecoveryVerified: onRecoveryVerified,
  )).installable;

  /// What the drive and this computer hold for the model the stored catalogue
  /// recommends. Reads small files only (the model, the set's pointers);
  /// never the gigabytes of vectors. Never touches the network.
  Future<SmartSearchStatus> assess({
    required String mirrorDir,
    required String dbPath,
    required int libraryVersion,
    String? vectorsRootPath,
    bool preferencesReady = true,
    bool needsBase = false,
    void Function()? onRecoveryVerified,
  }) async {
    final root = vectorsRootPath ?? p.dirname(p.dirname(dbPath));
    final vectorsDir = p.join(root, 'vectors');
    final live = (await readInstalledSets(vectorsDir)).firstOrNull;
    final drive = await _readDrive(mirrorDir);
    final meta = drive.meta;
    final catalogStore = SemanticCatalogStore(mirrorDir);
    final catalog = catalogStore.load();
    final profile = catalog?.preferred;
    final spec = profile == null
        ? null
        : SemanticModelSpec.fromProfile(profile);
    String key(_Meta? meta) => [
      libraryVersion,
      drive.fileExists,
      drive.complete,
      spec?.releasePrefix,
      meta?.releasePrefix,
      meta?.libraryTag,
      meta?.base.sha256,
      meta?.identityDigest,
      live?.libraryVersion,
      live?.libraryReleaseTag,
      live?.identityDigest,
      live?.familyId,
      live?.windows,
      preferencesReady,
    ].join('|');
    SmartSearchStatus status(
      SmartSearchState state,
      SmartSearchReason reason, {
      _Meta? meta,
      Set<SmartSearchPart> missing = const {},
      Set<SmartSearchPart> present = const {},
      Object? incompatibility,
    }) => SmartSearchStatus(
      state: state,
      reason: reason,
      missing: missing,
      present: present,
      incompatibility: incompatibility,
      proofKey: key(meta),
    );
    if (spec == null) {
      if (catalog == null && catalogStore.exists) {
        return status(
          SmartSearchState.unverified,
          SmartSearchReason.checkFailed,
        );
      }
      if (catalog != null) {
        return status(SmartSearchState.notInUse, SmartSearchReason.none);
      }
      final inUse = preferencesReady || live != null;
      return status(
        inUse ? SmartSearchState.needsDriveDownload : SmartSearchState.notInUse,
        inUse ? SmartSearchReason.driveEmpty : SmartSearchReason.none,
      );
    }
    final modelDir = p.join(p.dirname(dbPath), spec.folder);
    if (meta == null || meta.releasePrefix != spec.releasePrefix) {
      if (drive.fileExists && !drive.complete) {
        return status(
          SmartSearchState.unverified,
          SmartSearchReason.driveUnreadable,
        );
      }
      if (meta != null || drive.foreign) {
        return status(
          SmartSearchState.driveNotMatching,
          SmartSearchReason.driveOtherGeneration,
        );
      }
      final inUse =
          preferencesReady ||
          live != null ||
          await Directory(modelDir).exists();
      return status(
        inUse ? SmartSearchState.needsDriveDownload : SmartSearchState.notInUse,
        inUse ? SmartSearchReason.driveEmpty : SmartSearchReason.none,
      );
    }
    if (meta.libraryVersion != libraryVersion) {
      return status(
        SmartSearchState.driveNotMatching,
        SmartSearchReason.driveOlderVersion,
        meta: meta,
      );
    }
    final ({_Meta meta, _LoadedUnit unit})? data;
    try {
      data = await _load(
        mirrorDir,
        libraryVersion,
        spec,
        reportIncompatible: true,
      );
    } on SemanticEngineIncompatibleException catch (fault) {
      return status(
        SmartSearchState.unsupported,
        SmartSearchReason.engineIncompatible,
        meta: meta,
        incompatibility: fault,
      );
    }
    if (data == null) {
      return status(
        SmartSearchState.needsDriveDownload,
        SmartSearchReason.driveIncomplete,
        meta: meta,
      );
    }
    final missing = <SmartSearchPart>{};
    final present = <SmartSearchPart>{};
    final vectorsCurrent =
        live != null &&
        live.windows &&
        live.familyId == spec.familyId &&
        live.identityDigest == meta.identityDigest &&
        (live.libraryVersion > meta.libraryVersion ||
            (live.libraryVersion == meta.libraryVersion &&
                live.libraryReleaseTag == meta.libraryTag));
    (vectorsCurrent ? present : missing).add(SmartSearchPart.vectors);
    var modelOk = SemanticCatalogHandoff(dbPath).isReady(catalog!);
    for (final file in spec.files) {
      if (!await _matches(p.join(modelDir, file.name), file)) {
        modelOk = false;
        break;
      }
    }
    (modelOk ? present : missing).add(SmartSearchPart.model);
    (preferencesReady ? present : missing).add(SmartSearchPart.preferences);
    if (missing.isEmpty && needsBase && live != null) {
      // A repair by Otzaria can keep the same version and identity.
      // Verify its contents before clearing the recorded failure.
      final work = await Directory.systemTemp.createTemp('semantic-recovery-');
      SemanticVectorsEngine? engine;
      try {
        engine = await _openEngine(work.path);
        final info = await engine.info(vectorsDir);
        if (!info.present ||
            info.libraryVersion != live.libraryVersion ||
            info.identityDigest != live.identityDigest) {
          missing.add(SmartSearchPart.vectors);
        } else {
          await engine.verify(vectorsDir);
        }
      } on SemanticError {
        missing.add(SmartSearchPart.vectors);
      } finally {
        await disposeSemanticEngineWork(engine, work);
      }
      if (missing.isEmpty) onRecoveryVerified?.call();
    }
    present.removeAll(missing);
    if (missing.isNotEmpty) {
      return status(
        SmartSearchState.readyOnDrive,
        SmartSearchReason.partsMissing,
        meta: meta,
        missing: missing,
        present: present,
      );
    }
    return status(
      SmartSearchState.installedVerified,
      SmartSearchReason.none,
      meta: meta,
      present: present,
    );
  }

  /// Deletes what a previous plan for the same tag left in [dir]; the files
  /// of [keep], their download sidecars and every `.lock` stay.
  static final _sidecar = RegExp(r'^(resume|segments|seg-\d+)$');

  Future<void> _pruneUnplanned(String dir, Set<String> keep) async {
    try {
      await for (final entry in Directory(dir).list(followLinks: false)) {
        final name = p.basename(entry.path);
        if (entry is! File ||
            p.extension(name).toLowerCase() == '.lock' ||
            keep.any(
              (k) =>
                  name == k ||
                  (name.startsWith('$k.') &&
                      _sidecar.hasMatch(name.substring(k.length + 1))),
            )) {
          continue;
        }
        try {
          await entry.delete();
        } on FileSystemException {
          continue;
        }
      }
    } on FileSystemException {
      return;
    }
  }

  @visibleForTesting
  PatchDownloader newDownloader({int? maxConnections}) => PatchDownloader(
    httpClient: _client,
    decompress: (_) async => null,
    stallTimeout: stallTimeout,
    maxConnections: maxConnections ?? connectionsPerFile(_scheduler),
  );

  Future<int> _completeLength(String path, int expectedSize) async {
    try {
      final file = File(path);
      if (!await file.exists()) return 0;
      return await file.length() >= expectedSize ? expectedSize : 0;
    } on FileSystemException {
      return 0;
    }
  }

  /// Refuses before the first write when the drive is known to lack room;
  /// unknown free space never blocks.
  Future<void> _ensureMirrorSpace({
    required String mirrorDir,
    required List<({SemanticAsset file, String url, String dest})> jobs,
    required Map<String, ({String source, int size})> reused,
    required int manifestBytes,
    required List<PatchDownloader> downloaders,
  }) async {
    var needed = manifestBytes;
    for (final (index, job) in jobs.indexed) {
      final downloader = downloaders[index];
      final size = job.file.size;
      final ranges = _rangeResume(job.dest, job.url, job.file, downloader);
      final held = ranges?.held ?? await _heldLength(job.dest, size);
      final missing = size - held;
      if (missing > 0) needed += missing;
      final connections = downloader.maxConnections;
      if (ranges != null) {
        needed += ranges.largestUnassembled;
      } else if (missing > 0 &&
          connections >= 2 &&
          size >= downloader.segmentThresholdBytes) {
        needed += (size + connections - 1) ~/ connections;
      }
    }
    for (final entry in reused.entries) {
      if (p.equals(entry.value.source, entry.key)) continue;
      needed += entry.value.size;
    }
    if (needed == 0) return;
    final free = _freeBytesFor(mirrorDir);
    if (free == null || !DiskSpaceProbe.lacksSpace(free, needed)) return;
    throw StorageFullException(
      dir: mirrorDir,
      neededBytes: needed,
      freeBytes: free,
      message: AppL10n.strings.libraryDomain.mirrorNotEnoughDiskSpace(
        _volumeOf(mirrorDir),
        DiskSpaceProbe.formatBytes(needed),
        DiskSpaceProbe.formatBytes(free),
      ),
    );
  }

  /// The drive the mirror sits on: the message names it, not "semantic".
  static String _volumeOf(String dir) {
    final root = p.rootPrefix(p.absolute(dir));
    return root.isEmpty || root == '/' ? dir : root;
  }

  /// What the downloader resumes from `<dest>.segments` (prefix plus ranges);
  /// `null` when it would discard the state.
  ({int held, int largestUnassembled})? _rangeResume(
    String dest,
    String url,
    SemanticAsset file,
    PatchDownloader downloader,
  ) {
    if (downloader.maxConnections < 2 ||
        file.size < downloader.segmentThresholdBytes) {
      return null;
    }
    try {
      final state = jsonDecode(File('$dest.segments').readAsStringSync());
      if (state is! Map ||
          state['v'] != 1 ||
          state['token'] != file.sha256 ||
          state['url'] != url ||
          state['size'] != file.size ||
          state['sha256'] != file.sha256 ||
          (state['etag'] != null && state['etag'] is! String)) {
        return null;
      }
      final bounds = (state['bounds'] as List).cast<int>();
      final assembled = state['assembled'] as int;
      if (bounds.length < 3 ||
          bounds.first != 0 ||
          bounds.last != file.size ||
          assembled < 1 ||
          assembled > bounds.length - 1) {
        return null;
      }
      for (var i = 1; i < bounds.length; i++) {
        if (bounds[i] <= bounds[i - 1]) return null;
      }
      final target = File(dest);
      final destLength = target.existsSync() ? target.lengthSync() : 0;
      if (destLength >= file.size) return null;
      if (assembled > 1 && destLength < bounds[assembled]) return null;
      // A tail beyond the assembled prefix is cut by the next assembly.
      var held = destLength < bounds[assembled]
          ? destLength
          : bounds[assembled];
      var largest = 0;
      for (var i = assembled; i < bounds.length - 1; i++) {
        final length = bounds[i + 1] - bounds[i];
        if (length > largest) largest = length;
        final range = File('$dest.seg-$i');
        if (!range.existsSync()) continue;
        final have = range.lengthSync();
        if (have > length) return null;
        held += have;
      }
      return (held: held, largestUnassembled: largest);
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Future<int> _heldLength(String path, int size) async {
    try {
      final file = File(path);
      if (!await file.exists()) return 0;
      final length = await file.length();
      return length > size ? size : length;
    } on FileSystemException {
      return 0;
    }
  }

  Future<bool> _matches(
    String path,
    SemanticAsset file, [
    bool Function()? isCancelled,
  ]) async {
    try {
      await _verify(path, file, isCancelled);
      return true;
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  Future<void> _requireSize(String path, SemanticAsset file) async {
    final source = File(path);
    final strings = AppL10n.strings.libraryDomain;
    if (!await source.exists()) {
      throw FormatException(strings.localSourceNotFound(path));
    }
    final length = await source.length();
    if (length != file.size) {
      throw FormatException(
        strings.localFileSizeMismatch(file.size, length, path),
      );
    }
  }

  Future<void> _verify(
    String path,
    SemanticAsset file, [
    bool Function()? isCancelled,
    GuardedSink? copyTo,
  ]) async {
    _cancel(isCancelled);
    await _requireSize(path, file);
    final source = File(path);
    final hash = Sha256Stream();
    try {
      var unflushed = 0;
      await for (final chunk in source.openRead()) {
        _cancel(isCancelled);
        hash.add(chunk);
        if (copyTo == null) continue;
        copyTo.add(chunk);
        unflushed += chunk.length;
        if (unflushed >= _copyFlushBytes) {
          unflushed = 0;
          await copyTo.flush();
        }
      }
      if (hash.close() != file.sha256) {
        throw _CorruptLocalFile(
          AppL10n.strings.libraryDomain.localFileHashMismatch(path),
          path,
        );
      }
    } finally {
      hash.dispose();
    }
  }

  /// The sound sets under [vectors], live first (`CURRENT`, then `PREVIOUS`).
  static Future<List<SemanticInstalledSet>> readInstalledSets(
    String vectors,
  ) async {
    String? marker;
    try {
      marker = (await File(
        p.join(vectors, windowsIdentityFileName),
      ).readAsString()).trim();
    } on FileSystemException {
      marker = null;
    }
    final sets = <SemanticInstalledSet>[];
    for (final pointerName in const ['CURRENT', 'PREVIOUS']) {
      try {
        final pointer = jsonDecode(
          await File(p.join(vectors, pointerName)).readAsString(),
        );
        if (pointer is! Map ||
            pointer['set'] is! String ||
            pointer['set_sha256'] is! String ||
            pointer['generation'] is! int ||
            !RegExp(
              r'^gen-[0-9]+/set\.json$',
            ).hasMatch(pointer['set'] as String)) {
          continue;
        }
        final bytes = await File(
          p.join(vectors, pointer['set'] as String),
        ).readAsBytes();
        if (Sha256Stream.ofBytes(bytes) != pointer['set_sha256']) continue;
        final set = jsonDecode(utf8.decode(bytes));
        if (set is! Map ||
            set['format'] != 'otzaria-vector-set' ||
            set['format_version'] != 1 ||
            set['generation'] != pointer['generation'] ||
            set['library_version'] is! int ||
            set['library_release_tag'] is! String ||
            set['segments'] is! List ||
            (set['segments'] as List).isEmpty) {
          continue;
        }
        var complete = true;
        for (final segment in set['segments'] as List) {
          if (segment is! Map ||
              segment['file'] is! String ||
              !RegExp(
                r'^segments/[0-9a-f]{32}\.oxv$',
              ).hasMatch(segment['file'] as String) ||
              segment['size'] is! int) {
            complete = false;
            break;
          }
          final file = File(p.join(vectors, segment['file'] as String));
          if (!await file.exists() || await file.length() != segment['size']) {
            complete = false;
            break;
          }
        }
        if (!complete) continue;
        final digest = set['identity_digest'];
        final identity = digest is String ? digest : '';
        final model = set['identity'] is Map
            ? (set['identity'] as Map)['model']
            : null;
        final family = model is Map ? model['family_id'] : null;
        final chunking = model is Map ? model['chunking_identity'] : null;
        sets.add(
          SemanticInstalledSet(
            libraryVersion: set['library_version'] as int,
            libraryReleaseTag: set['library_release_tag'] as String,
            identityDigest: identity,
            windows: identity.isNotEmpty && marker == identity,
            familyId: family is String ? family : null,
            chunkingIdentity: chunking is int ? chunking : null,
          ),
        );
      } on FileSystemException {
        continue;
      } on FormatException {
        continue;
      }
    }
    return sets;
  }

  Future<void> _ensureOwnedDirectory(
    String path, {
    SemanticModelSpec? spec,
  }) async {
    final directory = Directory(path);
    if (await directory.exists()) {
      var owned = false;
      for (final marker in const ['.otzaria-semantic', 'CURRENT', 'PREVIOUS']) {
        if (await File(p.join(path, marker)).exists()) owned = true;
      }
      if (!owned && spec != null) {
        final identity = spec.files
            .where((file) => file.name == 'model.json')
            .firstOrNull;
        final names = spec.files.map((file) => file.name).toSet();
        final entries = await directory.list(followLinks: false).toList();
        owned =
            identity != null &&
            entries.every(
              (entry) =>
                  entry is File && names.contains(p.basename(entry.path)),
            ) &&
            await _matches(p.join(path, identity.name), identity, null);
      }
      if (!owned && !await directory.list().isEmpty) {
        throw FileSystemException(
          AppL10n.strings.libraryDomain.companionsInstallFailed(_name),
          path,
        );
      }
    }
    await directory.create(recursive: true);
    await File(p.join(path, '.otzaria-semantic')).writeAsString('');
  }

  static const _copyFlushBytes = 16 * 1024 * 1024;

  @visibleForTesting
  Future<String> concatenateVectorParts({
    required String vectorsDir,
    required List<SemanticAsset> parts,
    required String workDir,
    bool Function()? isCancelled,
  }) async {
    final name = parts.first.name.replaceFirst(RegExp(r'\.part-\d+$'), '');
    final segmentPath = p.join(workDir, name);
    final sink = GuardedSink(File(segmentPath).openWrite(), segmentPath);
    try {
      for (final part in parts) {
        _cancel(isCancelled);
        final source = p.join(vectorsDir, part.name);
        await _verify(source, part, isCancelled, sink);
      }
    } catch (_) {
      await sink.closeAfterFailure();
      rethrow;
    }
    await sink.close();
    return segmentPath;
  }

  void _ensureSpace(String path, int needed) {
    final free = _freeBytesFor(path);
    if (free == null || free >= needed) return;
    throw StorageFullException(
      dir: path,
      neededBytes: needed,
      freeBytes: free,
      message: AppL10n.strings.libraryDomain.notEnoughDiskSpace(
        path,
        DiskSpaceProbe.formatBytes(needed),
        DiskSpaceProbe.formatBytes(free),
      ),
    );
  }

  Future<bool> _canStageBase(
    String mirrorDir,
    Directory work,
    int needed,
  ) async {
    if (!Platform.isWindows && _removableProbe == null) return false;
    try {
      final removable = _removableProbe ?? isRemovableDrive;
      if (!removable(await Directory(mirrorDir).resolveSymbolicLinks())) {
        return false;
      }
      if (Platform.isWindows &&
          !isFixedDrive(await work.resolveSymbolicLinks())) {
        return false;
      }
      final free = _freeBytesFor(work.path);
      return free != null && !DiskSpaceProbe.lacksSpace(free, needed);
    } on FileSystemException {
      return false;
    }
  }

  Future<String> _prepareSingleSegment({
    required String vectorsSourceDir,
    required SemanticAsset file,
    required Directory work,
    required bool stage,
    required bool Function()? isCancelled,
  }) async {
    if (stage) {
      Directory? scratch;
      try {
        scratch = await work.createTemp('segment-');
        return await concatenateVectorParts(
          vectorsDir: vectorsSourceDir,
          parts: [file],
          workDir: scratch.path,
          isCancelled: isCancelled,
        );
      } on StorageFullException {
        await scratch?.delete(recursive: true);
      } on FileSystemException catch (error) {
        final failedPath = error.path;
        if (scratch != null &&
            (failedPath == null || !p.isWithin(scratch.path, failedPath))) {
          rethrow;
        }
        await scratch?.delete(recursive: true);
      }
    }
    final source = p.join(vectorsSourceDir, file.name);
    await _verify(source, file, isCancelled);
    return source;
  }

  Future<SemanticVectorsEngine> _openEngine(String workDir) async {
    final factory = _engineFactory;
    if (factory != null) return factory(workDir);
    return _NativeVectorsEngine.open(workDir, _nativeLibrary);
  }

  /// Installs the base the mirror holds. Returns whether a base was
  /// installed (always, unless Otzaria already holds this very set).
  ///
  /// A drive file that fails its hash is deleted: the online check sees
  /// only sizes, so a same-size corrupt file would never be fetched again.
  Future<bool> install({
    required String mirrorDir,
    required String dbPath,
    required int libraryVersion,
    String? vectorsRootPath,
    bool? targetReadsLineText4 = true,
    Future<void> Function()? beforeActivate,
    void Function(String)? onStage,
    bool Function()? isCancelled,
  }) async {
    try {
      return await _install(
        mirrorDir: mirrorDir,
        dbPath: dbPath,
        libraryVersion: libraryVersion,
        vectorsRootPath: vectorsRootPath,
        targetReadsLineText4: targetReadsLineText4,
        beforeActivate: beforeActivate,
        onStage: onStage,
        isCancelled: isCancelled,
      );
    } on _CorruptLocalFile catch (error) {
      if (!_mirrorReadOnly && p.isWithin(mirrorDir, error.path)) {
        try {
          await File(error.path).delete();
        } on FileSystemException {
          // A read-only drive keeps the file; the message still names it.
        }
      }
      rethrow;
    }
  }

  Future<bool> _install({
    required String mirrorDir,
    required String dbPath,
    required int libraryVersion,
    String? vectorsRootPath,
    required bool? targetReadsLineText4,
    Future<void> Function()? beforeActivate,
    void Function(String)? onStage,
    bool Function()? isCancelled,
  }) async {
    _cancel(isCancelled);
    final spec = _storedSpec(mirrorDir);
    final root = vectorsRootPath ?? p.dirname(p.dirname(dbPath));
    final vectorsDir = p.join(root, 'vectors');
    final data = spec == null
        ? null
        : await _loadSource(mirrorDir, libraryVersion, spec);
    if (spec == null || data == null) {
      throw FormatException(
        AppL10n.strings.libraryDomain.semanticStatusNeedsDriveDownload,
      );
    }
    final meta = data.meta;
    final unit = data.unit;
    onStage?.call(AppL10n.strings.libraryDomain.semanticInstalling);
    final generationDir = p.join(mirrorDir, meta.libraryTag);
    if (targetReadsLineText4 != true) {
      throw SemanticEngineIncompatibleException(
        lineTextVersion: kSemanticEngineText.lineTextVersion,
        keyVersion: kSemanticEngineText.keyVersion,
        reason: targetReadsLineText4 == null
            ? SemanticIncompatibilityReason.otzariaUnproven
            : SemanticIncompatibilityReason.updateOtzaria,
      );
    }
    final work = await Directory.systemTemp.createTemp(
      'otzaria-semantic-install-',
    );
    SemanticVectorsEngine? engine;
    try {
      final parted = unit.files.length > 1
          ? unit.files
          : const <SemanticAsset>[];
      _ensureSpace(vectorsDir, unit.segmentSize);
      if (parted.isNotEmpty) {
        _ensureSpace(
          Directory.systemTemp.path,
          parted.fold(0, (size, file) => size + file.size),
        );
      }
      for (final file in spec.files) {
        await timedInstallStage(
          'semantic.verify ${file.name}',
          () => _verify(
            p.join(generationDir, spec.folder, file.name),
            file,
            isCancelled,
          ),
        );
      }
      final vectorsSourceDir = p.join(generationDir, meta.vectorsFolder);
      await _verify(
        p.join(vectorsSourceDir, unit.manifest.name),
        unit.manifest,
        isCancelled,
      );
      final base = unit.files.singleOrNull;
      // Reserve space for the live files too: temp can share their volume.
      final stageBase =
          base != null &&
          base.name.endsWith('.oxv.zst') &&
          await _canStageBase(
            mirrorDir,
            work,
            base.size +
                unit.segmentSize +
                spec.files.fold(0, (size, f) => size + f.size),
          );
      final segment = unit.files.length == 1
          ? await timedInstallStage(
              'semantic.prepare ${unit.files.single.name}',
              () => _prepareSingleSegment(
                vectorsSourceDir: vectorsSourceDir,
                file: unit.files.single,
                work: work,
                stage: stageBase,
                isCancelled: isCancelled,
              ),
            )
          : await timedInstallStage(
              'semantic.concat ${unit.manifest.name}',
              () => concatenateVectorParts(
                vectorsDir: vectorsSourceDir,
                parts: unit.files,
                workDir: work.path,
                isCancelled: isCancelled,
              ),
            );
      await beforeActivate?.call();
      final modelDirectory = p.join(p.dirname(dbPath), spec.folder);
      await _ensureOwnedDirectory(modelDirectory, spec: spec);
      await _ensureOwnedDirectory(vectorsDir);
      for (final file in spec.files) {
        _cancel(isCancelled);
        final source = p.join(generationDir, spec.folder, file.name);
        final target = p.join(p.dirname(dbPath), spec.folder, file.name);
        if (await _matches(target, file, isCancelled)) continue;
        _ensureSpace(p.dirname(target), file.size);
        await Directory(p.dirname(target)).create(recursive: true);
        final temporary = '$target.tmp';
        await timedInstallStage(
          'semantic.copy ${file.name}',
          () => File(source).copy(temporary),
        );
        _cancel(isCancelled);
        await timedInstallStage(
          'semantic.verify ${file.name}',
          () => _verify(temporary, file, isCancelled),
        );
        await File(temporary).rename(target);
      }
      _cancel(isCancelled);
      await File(
        p.join(p.dirname(dbPath), spec.folder, '.otzaria-semantic'),
      ).writeAsString('');
      engine = await _openEngine(work.path);
      final manifestJson = await File(
        p.join(vectorsSourceDir, unit.manifest.name),
      ).readAsString();
      await beforeActivate?.call();
      _cancel(isCancelled);
      final catalog = SemanticCatalogStore(mirrorDir).load()!;
      await SemanticCatalogHandoff(dbPath).prepare(catalog);
      _ensureSpace(vectorsDir, unit.segmentSize);
      // Before the engine call: a crash after it must not leave an unmarked
      // windows set, which Otzaria would treat as the old family.
      final marker = File(p.join(vectorsDir, windowsIdentityFileName));
      final previousMarker = await marker.exists()
          ? await marker.readAsString()
          : null;
      await marker.writeAsString(meta.identityDigest, flush: true);
      final ({int libraryVersion, bool alreadyApplied}) report;
      try {
        report = await timedInstallStage(
          'semantic.engineInstall ${unit.manifest.name}',
          () => engine!.install(
            SemanticVectorsInstallInput(
              vectorsDir: vectorsDir,
              segmentPath: segment,
              manifestJson: manifestJson,
              publishedManifestSha256: unit.manifest.sha256,
              modelIdentityJson: spec.windowsIdentityJson,
            ),
            isCancelled: isCancelled,
          ),
        );
      } catch (error) {
        // A refused base leaves the old set live, so it keeps its own marker.
        await _restoreMarker(marker, previousMarker);
        final failure = storageFailureFromEngine(error, vectorsDir);
        if (failure != null) throw failure;
        rethrow;
      }
      if (!report.alreadyApplied &&
          report.libraryVersion != meta.libraryVersion) {
        throw FormatException(
          AppL10n.strings.libraryDomain.semanticStatusDriveUnreadable,
        );
      }
      return true;
    } on FileSystemException catch (error, stack) {
      throwStorageAware(error, stack, vectorsDir);
    } finally {
      await disposeSemanticEngineWork(engine, work);
    }
  }

  static Future<void> _restoreMarker(File marker, String? previous) async {
    try {
      if (previous == null) {
        if (await marker.exists()) await marker.delete();
      } else {
        await marker.writeAsString(previous, flush: true);
      }
    } on FileSystemException {
      return;
    }
  }
}

class _NativeVectorsEngine implements SemanticVectorsEngine {
  _NativeVectorsEngine(this._engine);

  static Future<void>? _initialization;

  static Future<_NativeVectorsEngine> open(
    String workDir,
    ExternalLibrary? library,
  ) async {
    await (_initialization ??= RustLib.init(externalLibrary: library));
    final index = await Directory(p.join(workDir, 'index')).create();
    return _NativeVectorsEngine(
      await SearchEngine.newInstance(path: index.path),
    );
  }

  final SearchEngine _engine;

  @override
  Future<SemanticEngineInfo> info(String vectorsDir) async {
    final info = await _engine.semanticVectorsInfo(vectorsDir: vectorsDir);
    return (
      present: info.present,
      libraryVersion: info.libraryVersion,
      identityDigest: info.identityDigest,
    );
  }

  @override
  Future<void> verify(String vectorsDir) =>
      _withCancellation(null, (token) async {
        await _engine.verifySemanticVectors(
          vectorsDir: vectorsDir,
          cancellation: token,
        );
      });

  @override
  Future<({int libraryVersion, bool alreadyApplied})> install(
    SemanticVectorsInstallInput input, {
    bool Function()? isCancelled,
  }) async {
    return _withCancellation(isCancelled, (token) async {
      final report = await _engine.installSemanticVectors(
        input: input,
        cancellation: token,
      );
      return (
        libraryVersion: report.libraryVersion,
        alreadyApplied: report.alreadyApplied,
      );
    });
  }

  Future<T> _withCancellation<T>(
    bool Function()? isCancelled,
    Future<T> Function(SemanticCancellationToken) operation,
  ) async {
    final token = SemanticCancellationToken();
    final poll = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (isCancelled?.call() ?? false) token.cancel();
    });
    try {
      if (isCancelled?.call() ?? false) token.cancel();
      return await operation(token);
    } on SemanticError catch (error) {
      if (error.kind == SemanticErrorKind.cancelled) {
        throw const PatchDownloadCancelled();
      }
      rethrow;
    } finally {
      poll.cancel();
      token.dispose();
    }
  }

  @override
  void dispose() => _engine.dispose();
}
