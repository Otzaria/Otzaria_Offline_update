import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

import 'atomic_file.dart' show writeStringAtomically;
import 'download_connections.dart';
import 'github_fetch.dart';
import 'semantic_model_catalog.dart';
import 'storage_guard.dart';

export 'semantic_status.dart';

part 'semantic_search_assets_keyed.dart';
part 'semantic_search_assets_model.dart';
part 'semantic_search_assets_release.dart';

/// Brings the smart-search files to the drive; Otzaria installs them itself.
class SemanticSearchAssets {
  SemanticSearchAssets({
    http.Client? httpClient,
    DownloadScheduler? scheduler,
    int? Function(String)? freeBytesFor,
    bool Function(String)? removableProbe,
    WriteSpeedProbe? writeProbe,
    bool mirrorReadOnly = false,
    void Function(String message)? onLog,
  }) : _injectedClient = httpClient,
       _scheduler = scheduler ?? DownloadScheduler(),
       _freeBytesFor = freeBytesFor ?? DiskSpaceProbe.freeBytesFor,
       _removableProbe = removableProbe,
       _writeProbe = writeProbe,
       _mirrorReadOnly = mirrorReadOnly,
       _onLog = onLog,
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

  /// `mirror/` אינה כתיבה: דבר אינו יורד אליה.
  final bool _mirrorReadOnly;
  final bool _ownsClient;
  final void Function(String message)? _onLog;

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

  /// Brings the vectors the Otzaria releases in [appTags] read, each by its own
  /// catalogue. [knownApps] keeps those catalogues between calls.
  Future<void> syncSets({
    required Set<String> appTags,
    required Map<String, KeyedApp?> knownApps,
    required String segmentsDir,
    required String keyedDir,
    required String libraryTag,
    required Future<List<String>> Function() libraryTags,
    void Function(String)? onStage,
    void Function(int, int?)? onBytesProgress,
    bool Function()? isCancelled,
  }) async {
    final (:apps, :unread) = await _appsOf(
      appTags,
      knownApps,
      keyedDir,
      isCancelled,
    );
    if (apps.isNotEmpty) {
      await _syncKeyed(
        mirrorDir: keyedDir,
        segmentsDir: segmentsDir,
        keepRecorded: unread != null,
        libraryTag: libraryTag,
        apps: apps,
        libraryTags: await libraryTags(),
        onStage: onStage,
        onBytesProgress: onBytesProgress,
        isCancelled: isCancelled,
      );
    }
    if (unread case (final error, final stack)?) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Whether [syncSets] would bring anything; see [peekedPendingBytes].
  Future<bool> peekSets({
    required Set<String> appTags,
    required Map<String, KeyedApp?> knownApps,
    required String keyedDir,
    required String libraryTag,
    required Future<List<String>> Function() libraryTags,
  }) async {
    _peekedPendingBytes = null;
    final (:apps, :unread) = await _appsOf(appTags, knownApps, keyedDir);
    var pending = false;
    if (apps.isEmpty) {
      _peekedPendingBytes = 0;
    } else {
      final bytes = await _keyedPendingBytes(
        keyedDir,
        libraryTag,
        apps,
        libraryTags,
      );
      _peekedPendingBytes = bytes ?? 0;
      pending = _peekedPendingBytes! > 0;
      if (bytes == null) {
        _onLog?.call('smart search: nothing published yet for $libraryTag');
      }
    }
    if (unread case (final error, final stack)? when !pending) {
      Error.throwWithStackTrace(error, stack);
    }
    return pending;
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

  /// The SHA-256 published for [asset], in the notes after its name or as its
  /// `digest`; [lone] also takes the only hash of notes that do not name it.
  String _publishedSha(Map asset, Object? releaseBody, {bool lone = false}) {
    final name = asset['name'] as String;
    final body = releaseBody is String ? releaseBody.toLowerCase() : '';
    final at = body.indexOf(name.toLowerCase());
    final hashes = RegExp(r'\b[0-9a-f]{64}\b');
    final all = hashes.allMatches(body).map((match) => match.group(0)!).toSet();
    final after = at >= 0
        ? hashes.firstMatch(body.substring(at + name.length))?.group(0)
        : null;
    final notes = after ?? (lone && all.length == 1 ? all.single : null);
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
    return _releaseOf(release, releaseTag);
  }

  _Release _releaseOf(Map release, String releaseTag) {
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
      digest: _publishedSha(manifest, release['body'], lone: true),
      notes: release['body'],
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

  /// The manifest of [release] as published, checked against its SHA-256.
  Future<({List<int> bytes, String digest})> _manifestOf(
    _Release release, [
    bool Function()? isCancelled,
  ]) async {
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
    return (bytes: bytes, digest: digest);
  }

  /// חסם עליון למה ש-[syncSets] יוריד, לפי
  /// [peekSets] האחרון. `null` כשההצצה לא הצליחה.
  int? get peekedPendingBytes => _peekedPendingBytes;
  int? _peekedPendingBytes;

  /// Copies [reused] and downloads [jobs] into the mirror; refuses before the
  /// first write when the drive is known to lack room.
  Future<void> _fetchFiles({
    required String mirrorDir,
    required String label,
    required List<_DownloadJob> jobs,
    required Map<String, ({String source, int size})> reused,
    required int manifestBytes,
    void Function(String)? onStage,
    void Function(int, int?)? onBytesProgress,
    bool Function()? isCancelled,
  }) async {
    final progress = ByteProgressAggregator(
      totalBytes: jobs.fold<int>(0, (sum, job) => sum + job.file.size),
      onProgress: onBytesProgress,
    );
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
        manifestBytes: manifestBytes,
        downloaders: downloaders,
      );
      progress.announce();
      _cancel(isCancelled);
      for (final dir in {
        for (final job in jobs) p.dirname(job.dest),
        for (final target in reused.keys) p.dirname(target),
      }) {
        await Directory(dir).create(recursive: true);
      }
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
                            label,
                            p.basename(key),
                            value,
                          )
                        : strings.exportVerifying(
                            label,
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
                // The engine reports verification before or after a response
                // body. A network retry can require a final full-file hash.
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
    } finally {
      for (final downloader in downloaders) {
        downloader.dispose();
      }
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
  static final _vectorsFolder = RegExp(r'^vectors(-[0-9a-f]{64})?$');

  static int? _tagVersion(Object? tag) => tag is String
      ? int.tryParse(_libraryTag.firstMatch(tag)?.group(1) ?? '')
      : null;

  static final _sidecar = RegExp(r'^(resume|segments|seg-\d+)$');

  /// [path] is one of [keep], a download sidecar of one, or a `.lock`.
  static bool _kept(String path, Set<String> keep) =>
      p.extension(path).toLowerCase() == '.lock' ||
      keep.any(
        (k) =>
            path == k ||
            (path.startsWith('$k.') &&
                _sidecar.hasMatch(path.substring(k.length + 1))),
      );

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
    required List<_DownloadJob> jobs,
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
  ]) async {
    _cancel(isCancelled);
    await _requireSize(path, file);
    final hash = Sha256Stream();
    try {
      await for (final chunk in File(path).openRead()) {
        _cancel(isCancelled);
        hash.add(chunk);
      }
      if (hash.close() != file.sha256) {
        throw FormatException(
          AppL10n.strings.libraryDomain.localFileHashMismatch(path),
        );
      }
    } finally {
      hash.dispose();
    }
  }
}
