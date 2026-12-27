part of 'semantic_search_assets.dart';

/// A released Otzaria whose own catalogue recommends a keyed vectors set, and
/// the address it reads that catalogue at.
typedef KeyedApp = ({
  String tag,
  String catalogUrl,
  String catalogJson,
  SemanticModelSpec spec,
});

/// A file the drive answers by address; [path] is relative to the keyed folder.
typedef KeyedMirrorFile = ({String url, String path, int size, String sha256});

/// A vectors release on the drive; its manifest is the first of [assets].
typedef KeyedMirrorRelease = ({
  String tag,
  String libraryTag,
  String folder,
  List<SemanticAsset> assets,
});

/// `semantic-keyed.json`: the vectors the drive holds for an Otzaria that
/// installs them itself, through the mirror API index. Written last.
class KeyedMirrorRecord {
  const KeyedMirrorRecord({
    required this.apps,
    required this.files,
    required this.releases,
  });

  static const folderName = 'semantic-keyed';
  static const fileName = 'semantic-keyed.json';
  static const _formatVersion = 1;

  /// Otzaria release tag -> the address of its catalogue.
  final Map<String, String> apps;

  /// The catalogues and the model.
  final List<KeyedMirrorFile> files;
  final List<KeyedMirrorRelease> releases;

  Map<String, Object?> toJson() => {
    'formatVersion': _formatVersion,
    'apps': apps,
    'files': [
      for (final f in files)
        {'url': f.url, 'path': f.path, 'size': f.size, 'sha256': f.sha256},
    ],
    'releases': [
      for (final r in releases)
        {
          'tag': r.tag,
          'libraryTag': r.libraryTag,
          'folder': r.folder,
          'assets': [
            for (final a in r.assets)
              {'name': a.name, 'size': a.size, 'sha256': a.sha256},
          ],
        },
    ],
  };

  /// Throws [FormatException] for anything [toJson] does not write.
  factory KeyedMirrorRecord.fromJson(Map<String, dynamic> json) {
    Never bad() => throw const FormatException('Invalid $fileName');
    SemanticAsset asset(Object? a) => a is Map
        ? SemanticSearchAssets._assetOf(a['name'], a['size'], a['sha256']) ??
              bad()
        : bad();
    final apps = json['apps'];
    final files = json['files'];
    final releases = json['releases'];
    if (json['formatVersion'] != _formatVersion ||
        apps is! Map<String, dynamic> ||
        apps.values.any((url) => url is! String) ||
        files is! List ||
        releases is! List) {
      bad();
    }
    return KeyedMirrorRecord(
      apps: apps.cast<String, String>(),
      files: [
        for (final f in files)
          if (f case {
            'url': final String url,
            'path': final String path,
            'size': final int size,
            'sha256': final String sha,
          } when path.split('/').every(SemanticSearchAssets._plain))
            (url: url, path: path, size: size, sha256: sha)
          else
            bad(),
      ],
      releases: [
        for (final r in releases)
          if (r case {
            'tag': final String tag,
            'libraryTag': final String libraryTag,
            'folder': final String folder,
            'assets': final List<dynamic> assets,
          } when SemanticSearchAssets._plain(folder) && assets.isNotEmpty)
            (
              tag: tag,
              libraryTag: libraryTag,
              folder: folder,
              assets: [for (final a in assets) asset(a)],
            )
          else
            bad(),
      ],
    );
  }

  /// `null` when the drive has none, or it is damaged.
  static KeyedMirrorRecord? load(String keyedDir) {
    try {
      final json = jsonDecode(
        File(p.join(keyedDir, fileName)).readAsStringSync(),
      );
      return json is Map<String, dynamic>
          ? KeyedMirrorRecord.fromJson(json)
          : null;
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }
}

/// A published keyed release, held to the rules Otzaria's engine reads it by.
class _KeyedRemote {
  _KeyedRemote({
    required this.tag,
    required this.libraryTag,
    required this.from,
    required this.identityDigest,
    required this.manifest,
    required this.manifestBytes,
    required this.files,
    required this.urls,
    required this.chainBytes,
  });

  final String tag;
  final String libraryTag;

  /// The library version a delta starts from; 0 for a base.
  final int from;
  final String identityDigest;
  final SemanticAsset manifest;
  final List<int> manifestBytes;

  /// Everything but the manifest.
  final List<SemanticAsset> files;
  final Map<String, String> urls;

  /// The index parts and a retrain: what the engine weighs a chain by.
  final int chainBytes;

  /// Named by its content, so a republished release never overwrites the
  /// files the drive's record lists.
  late final String folder = () {
    final lines = [
      for (final a in [manifest, ...files]) '${a.name}\t${a.size}\t${a.sha256}',
    ].join('\n');
    final content = Sha256Stream.ofBytes(utf8.encode(lines)).substring(0, 12);
    return '$libraryTag-$content';
  }();
}

/// The vectors of an Otzaria that installs them itself from the drive: brought
/// whole and listed, never installed by this tool.
extension KeyedVectorsMirror on SemanticSearchAssets {
  static final _commit = RegExp(r'^[0-9a-f]{40}$');
  static final _deltaSteps = RegExp(r'-v(\d+)-v(\d+)\.manifest\.json$');
  static const _maxManifestBytes = 16 * 1024 * 1024;

  /// The engine follows no longer a chain, nor one over half its base.
  static const _maxDeltas = 8;

  /// [sync] for each kind of vectors the Otzaria releases in [appTags] read.
  /// [knownApps] keeps their catalogues between calls.
  Future<void> syncSets({
    required Set<String> appTags,
    required Map<String, KeyedApp?> knownApps,
    required String mirrorDir,
    required String keyedDir,
    required String libraryTag,
    required Future<List<String>> Function() libraryTags,
    void Function(String)? onStage,
    void Function(int, int?)? onBytesProgress,
    bool Function()? isCancelled,
  }) async {
    final sets = await _setsOf(appTags, knownApps, keyedDir, isCancelled);
    var segmentBytes = 0;
    (Object, StackTrace)? segmentsFailure;
    if (sets.segments) {
      try {
        await sync(
          mirrorDir: mirrorDir,
          libraryTag: libraryTag,
          onStage: onStage,
          onBytesProgress: (done, total) {
            segmentBytes = total ?? done;
            onBytesProgress?.call(done, total);
          },
          isCancelled: isCancelled,
        );
      } on Object catch (error, stack) {
        if (sets.keyed.isEmpty || error is PatchDownloadCancelled) rethrow;
        segmentsFailure = (error, stack);
      }
    }
    if (sets.keyed.isNotEmpty) {
      final segmentsUnread = !sets.segments && sets.unread == null;
      await _syncKeyed(
        mirrorDir: keyedDir,
        segmentsDir: mirrorDir,
        segmentsUnread: segmentsUnread,
        keepRecorded: sets.unread != null,
        libraryTag: libraryTag,
        apps: sets.keyed,
        libraryTags: await libraryTags(),
        onStage: onStage,
        onBytesProgress: (done, total) => onBytesProgress?.call(
          segmentBytes + done,
          total == null ? null : segmentBytes + total,
        ),
        isCancelled: isCancelled,
      );
      if (segmentsUnread) await _dropSegmentsSet(mirrorDir);
    }
    if (segmentsFailure ?? sets.unread case (final error, final stack)?) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// [peekPending] for the same sets [syncSets] brings, into the same fields.
  Future<bool> peekSets({
    required Set<String> appTags,
    required Map<String, KeyedApp?> knownApps,
    required String mirrorDir,
    required String keyedDir,
    required String libraryTag,
    required Future<List<String>> Function() libraryTags,
  }) async {
    final sets = await _setsOf(appTags, knownApps, keyedDir);
    var pending = false;
    if (sets.segments) {
      pending = await peekPending(mirrorDir: mirrorDir, libraryTag: libraryTag);
    } else {
      _peekedPendingBytes = 0;
      _peekedIncompatibility = null;
      _peekedNotPublished = null;
    }
    if (sets.keyed.isNotEmpty) {
      final bytes = await _keyedPendingBytes(
        keyedDir,
        libraryTag,
        sets.keyed,
        libraryTags,
      );
      if (bytes != null) {
        _peekedPendingBytes = (_peekedPendingBytes ?? 0) + bytes;
        pending = pending || bytes > 0;
      } else if (!pending) {
        _peekedNotPublished ??= _version(libraryTag);
      }
    }
    if (sets.unread case (final error, final stack)? when !pending) {
      Error.throwWithStackTrace(error, stack);
    }
    return pending;
  }

  /// Which vectors the releases in [tags] read, by the catalogue of each one's
  /// build. `unread`: why one is in neither, for after the others are served.
  Future<({bool segments, List<KeyedApp> keyed, (Object, StackTrace)? unread})>
  _setsOf(
    Set<String> tags,
    Map<String, KeyedApp?> known,
    String keyedDir, [
    bool Function()? isCancelled,
  ]) async {
    final record = KeyedMirrorRecord.load(keyedDir);
    final wanted = tags.isEmpty ? {...?record?.apps.keys} : tags;
    var segments = wanted.isEmpty;
    final keyed = <KeyedApp>[];
    (Object, StackTrace)? unread;
    for (final tag in wanted) {
      KeyedApp? app;
      if (known.containsKey(tag)) {
        app = known[tag];
      } else {
        try {
          app = known[tag] = await _appCatalog(
            tag,
            () => _recordedApp(keyedDir, record, tag),
            isCancelled,
          );
        } on PatchDownloadCancelled {
          rethrow;
        } on Exception catch (error, stack) {
          app = _recordedApp(keyedDir, record, tag);
          // Unread is never "today's vectors": a guess costs gigabytes.
          if (app == null) {
            unread ??= (error, stack);
            continue;
          }
        }
      }
      if (app == null) {
        segments = true;
      } else {
        keyed.add(app);
      }
    }
    return (segments: segments, keyed: keyed, unread: unread);
  }

  /// The keyed set the Otzaria release [tag] reads, by its build's catalogue;
  /// `null` when that names none. [recorded] answers for a release that is gone.
  Future<KeyedApp?> _appCatalog(
    String tag,
    KeyedApp? Function() recorded,
    bool Function()? isCancelled,
  ) async {
    final response = await githubGet(
      _client,
      Uri.parse(
        'https://api.github.com/repos/Otzaria/otzaria/releases/tags/'
        '${Uri.encodeComponent(tag)}',
      ),
      timeout: timeout,
    );
    if (response.statusCode == 404) return recorded();
    if (response.statusCode != 200) _httpFailure(response.statusCode);
    final Object? release;
    try {
      release = decodeGithubJson(response);
    } on FormatException catch (error) {
      throw _HttpFailure(error.message);
    }
    // The tag can move after the build; the release keeps the commit it built.
    final commit = release is Map ? release['target_commitish'] : null;
    if (commit is! String) {
      throw _HttpFailure(
        AppL10n.strings.libraryDomain.companionAssetMissingInRelease(_name),
      );
    }
    if (!_commit.hasMatch(commit)) {
      _onLog?.call(
        'smart search: Otzaria $tag names "$commit", not a build commit; '
        'it gets the segment vectors',
      );
      return null;
    }
    // Otzaria asks by the first 12 digits.
    final url =
        'https://raw.githubusercontent.com/Otzaria/otzaria/'
        '${commit.substring(0, 12)}/assets/semantic/catalog.json';
    try {
      final catalog = await _catalogText(url, githubUserAgentHeaders);
      if (catalog != null) return _keyedAppOf(tag, url, catalog);
    } on Exception {
      // The API is asked below.
    }
    SemanticSearchAssets._cancel(isCancelled);
    // A content filter may answer for the raw host, with a 404 too, and leave
    // the API open: only the API's 404 means that there is no catalogue.
    final catalog = await _catalogText(
      'https://api.github.com/repos/Otzaria/otzaria/contents/'
      'assets/semantic/catalog.json?ref=$commit',
      {...githubApiHeaders, 'Accept': 'application/vnd.github.raw+json'},
    );
    return catalog == null ? null : _keyedAppOf(tag, url, catalog);
  }

  /// The JSON at [url]; `null` for a 404.
  Future<String?> _catalogText(String url, Map<String, String> headers) async {
    final body = await githubGet(
      _client,
      Uri.parse(url),
      timeout: timeout,
      headers: headers,
    );
    if (body.statusCode == 404) return null;
    if (body.statusCode != 200) _httpFailure(body.statusCode);
    try {
      final catalog = utf8.decode(body.bodyBytes);
      jsonDecode(catalog);
      return catalog;
    } on FormatException catch (error) {
      // A web page in its place, from a filter or a portal, is no answer.
      throw _HttpFailure(error.message);
    }
  }

  static KeyedApp? _keyedAppOf(String tag, String url, String catalogJson) {
    final profile = SemanticModelCatalog.parse(catalogJson).preferred;
    return profile == null || !profile.isKeyed
        ? null
        : (
            tag: tag,
            catalogUrl: url,
            catalogJson: catalogJson,
            spec: SemanticModelSpec.fromProfile(profile),
          );
  }

  static KeyedApp? _recordedApp(
    String keyedDir,
    KeyedMirrorRecord? record,
    String tag,
  ) {
    final url = record?.apps[tag];
    final file = record?.files.where((f) => f.url == url).firstOrNull;
    if (url == null || file == null) return null;
    try {
      return _keyedAppOf(
        tag,
        url,
        File(p.joinAll([keyedDir, ...file.path.split('/')])).readAsStringSync(),
      );
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// The base (or delta) of [libraryTag]; `null` when not published yet.
  Future<_KeyedRemote?> _keyedRemote(
    SemanticModelSpec spec,
    String libraryTag, {
    bool delta = false,
    bool Function()? isCancelled,
  }) async {
    SemanticSearchAssets._cancel(isCancelled);
    final _Release? release;
    try {
      release = await _fetchRelease(
        '${spec.releasePrefix}${delta ? 'delta-' : ''}$libraryTag',
      );
    } on _NoManifest {
      return null;
    }
    if (release == null) return null;
    if ((release.manifest['size'] as int) > _maxManifestBytes) _invalid();
    final (:bytes, :digest) = await _manifestOf(release, isCancelled);
    final Object? json = jsonDecode(utf8.decode(bytes));
    final name = release.manifest['name'] as String;
    final model = switch (json) {
      {'identity': {'model': final Map<dynamic, dynamic> model}} => model,
      _ => null,
    };
    final (from, to) = switch (_deltaSteps.firstMatch(name)) {
      final steps? when delta => (
        int.parse(steps.group(1)!),
        int.parse(steps.group(2)!),
      ),
      _ => (0, _version(libraryTag)),
    };
    if (json is! Map ||
        json['kind'] != (delta ? 'delta' : 'base') ||
        (delta && json['fromLibraryVersion'] != from) ||
        (delta && (from < 1 || from >= to)) ||
        to != _version(libraryTag) ||
        json['toLibraryVersion'] != to ||
        json['libraryReleaseTag'] != libraryTag ||
        json['identityDigest'] is! String ||
        !SemanticSearchAssets._sha(json['identityDigest'] as String) ||
        model == null ||
        model['family_id'] != spec.familyId ||
        !SemanticSearchAssets._sameChunking(
          model['chunking_identity'],
          spec.chunkingIdentity,
        ) ||
        json['ivf'] is! Map ||
        json['segment'] is! Map ||
        (json['segment'] as Map)['size'] is! int ||
        json['files'] is! List ||
        (json['files'] as List).isEmpty) {
      _invalid();
    }
    final index = [
      for (final entry in json['files'] as List) _listedAsset(release, entry),
    ];
    final retrain = delta ? _retrainOf(release) : const <SemanticAsset>[];
    final files = [
      ...index,
      _namedAsset(release, delta ? 'keys.kdelta' : 'keys.olk'),
      _namedAsset(release, delta ? 'keys.okadelta' : 'keys.oka'),
      ?_rotationOf(release, (json['ivf'] as Map)['rotation']),
      ...retrain,
    ];
    return _KeyedRemote(
      tag: release.releaseTag,
      libraryTag: libraryTag,
      from: from,
      identityDigest: json['identityDigest'] as String,
      manifest: (name: name, size: bytes.length, sha256: digest),
      manifestBytes: bytes,
      files: files,
      urls: {
        for (final file in files)
          file.name: _url(
            release.assets[file.name]!['browser_download_url'],
            release.releaseTag,
          ).toString(),
      },
      chainBytes: [
        ...index,
        ...retrain,
      ].fold<int>(0, (sum, file) => sum + file.size),
    );
  }

  /// A file the manifest lists, published as it says.
  SemanticAsset _listedAsset(_Release release, Object? entry) {
    final asset = entry is Map && entry['sha256'] is String
        ? SemanticSearchAssets._assetOf(
            entry['file'],
            entry['size'],
            (entry['sha256'] as String).toLowerCase(),
          )
        : null;
    if (asset == null) _invalid();
    _publishedAsset(release.assets, asset);
    return asset;
  }

  /// A file the manifest does not list, held to the SHA-256 published for it.
  SemanticAsset _namedAsset(_Release release, String name) {
    final asset = release.assets[name];
    if (asset == null || (asset['size'] as int) < 1) _invalid();
    return (
      name: name,
      size: asset['size'] as int,
      sha256: _publishedSha(asset, release.notes),
    );
  }

  SemanticAsset? _rotationOf(_Release release, Object? rotation) {
    if (rotation == null) return null;
    final names = release.assets.keys.where((n) => n.endsWith('.ivf.rot'));
    if (rotation is! Map || names.length != 1) _invalid();
    return _listedAsset(release, {'file': names.single, ...rotation});
  }

  List<SemanticAsset> _retrainOf(_Release release) {
    const suffix = '.retrain.json';
    final names = release.assets.keys.where((n) => n.endsWith(suffix)).toList();
    if (names.isEmpty) return const [];
    if (names.length != 1) _invalid();
    final id = names.single.substring(0, names.single.length - suffix.length);
    return [
      for (final end in [suffix, '.centroids.f32', '.assign.u16'])
        _namedAsset(release, '$id$end'),
    ];
  }

  /// The deltas leading to [base], newest first, as far back as the engine
  /// would follow them. One it cannot use ends the chain: it takes the base.
  Future<List<_KeyedRemote>> _keyedDeltas(
    _KeyedRemote base,
    SemanticModelSpec spec,
    List<String> libraryTags,
    bool Function()? isCancelled,
  ) async {
    final chain = <_KeyedRemote>[];
    var bytes = 0;
    String? tag = base.libraryTag;
    while (tag != null && chain.length < _maxDeltas) {
      final _KeyedRemote? delta;
      try {
        delta = await _keyedRemote(
          spec,
          tag,
          delta: true,
          isCancelled: isCancelled,
        );
      } on _HttpFailure {
        rethrow;
      } on FormatException {
        break;
      }
      if (delta == null || delta.identityDigest != base.identityDigest) break;
      bytes += delta.chainBytes;
      if (bytes * 2 > base.chainBytes) break;
      chain.add(delta);
      final from = delta.from;
      tag = libraryTags
          .where((t) => SemanticSearchAssets._tagVersion(t) == from)
          .firstOrNull;
    }
    return chain;
  }

  Future<void> _syncKeyed({
    required String mirrorDir,
    required String segmentsDir,
    required bool segmentsUnread,
    required bool keepRecorded,
    required String libraryTag,
    required List<KeyedApp> apps,
    required List<String> libraryTags,
    void Function(String)? onStage,
    void Function(int, int?)? onBytesProgress,
    bool Function()? isCancelled,
  }) async {
    if (_mirrorReadOnly) return;
    onStage?.call(AppL10n.strings.libraryDomain.semanticDownloading);
    final bases = <_KeyedRemote>[];
    final deltas = <_KeyedRemote>[];
    for (final spec in _specsOf(apps)) {
      final base = await _keyedRemote(
        spec,
        libraryTag,
        isCancelled: isCancelled,
      );
      if (base == null) {
        throw SemanticNotPublishedException(_version(libraryTag));
      }
      bases.add(base);
      deltas.addAll(await _keyedDeltas(base, spec, libraryTags, isCancelled));
    }
    final catalogues = {
      for (final app in apps) _catalogFile(app): utf8.encode(app.catalogJson),
    };
    final models = _modelFiles(apps);
    final reused = <String, ({String source, int size})>{};
    final modelJobs = <_DownloadJob>[];
    final planned = <(String, int, String)>{};
    for (final MapEntry(key: model, value: spec) in models.entries) {
      // Two apps may name two addresses for the one file on the drive.
      if (!planned.add((model.path, model.size, model.sha256))) continue;
      final dest = p.joinAll([mirrorDir, ...model.path.split('/')]);
      final file = (
        name: p.basename(dest),
        size: model.size,
        sha256: model.sha256,
      );
      final source = await File(dest).exists()
          ? null
          : await reusableModelSource(
              mirrorDir: segmentsDir,
              libraryTag: libraryTag,
              file: file,
              spec: spec,
              isCancelled: isCancelled,
            );
      if (source == null) {
        modelJobs.add((file: file, url: model.url, dest: dest));
      } else {
        reused[dest] = (source: source, size: model.size);
      }
    }
    Future<void> fetch(List<_KeyedRemote> releases) => _fetchFiles(
      mirrorDir: mirrorDir,
      label: libraryTag,
      jobs: [
        ...modelJobs,
        for (final r in releases)
          for (final file in r.files)
            (
              file: file,
              url: r.urls[file.name]!,
              dest: p.join(mirrorDir, r.folder, file.name),
            ),
      ]..sort((a, b) => b.file.size.compareTo(a.file.size)),
      reused: reused,
      manifestBytes: [
        for (final r in releases) r.manifestBytes,
        ...catalogues.values,
      ].fold<int>(0, (sum, bytes) => sum + bytes.length),
      onStage: onStage,
      onBytesProgress: onBytesProgress,
      isCancelled: isCancelled,
    );
    // The engine installs the base where the deltas are missing.
    Future<List<_KeyedRemote>> fetchFitting() async {
      final all = [...bases, ...deltas];
      try {
        await fetch(all);
        return all;
      } on StorageFullException {
        if (deltas.isEmpty) rethrow;
        await fetch(bases);
        return bases;
      }
    }

    try {
      List<_KeyedRemote> releases;
      try {
        releases = await fetchFitting();
      } on StorageFullException catch (full) {
        if (!segmentsUnread || !await _fitsInPlaceOf(segmentsDir, full)) {
          rethrow;
        }
        SemanticSearchAssets._cancel(isCancelled);
        _onLog?.call('smart search: the unread vectors go first, for room');
        await _dropSegmentVectors(segmentsDir);
        releases = await fetchFitting();
      }
      SemanticSearchAssets._cancel(isCancelled);
      for (final r in releases) {
        await File(
          p.join(mirrorDir, r.folder, r.manifest.name),
        ).writeAsBytes(r.manifestBytes, flush: true);
      }
      for (final MapEntry(key: file, value: bytes) in catalogues.entries) {
        await File(
          p.join(mirrorDir, file.path),
        ).writeAsBytes(bytes, flush: true);
      }
      SemanticSearchAssets._cancel(isCancelled);
      // The app left unread may use a set that this run does not replace.
      final kept = keepRecorded ? KeyedMirrorRecord.load(mirrorDir) : null;
      final replaced = [for (final spec in _specsOf(apps)) spec.releasePrefix];
      final record = KeyedMirrorRecord(
        apps: {...?kept?.apps, for (final app in apps) app.tag: app.catalogUrl},
        files: {...?kept?.files, ...catalogues.keys, ...models.keys}.toList(),
        releases: [
          for (final r in releases)
            (
              tag: r.tag,
              libraryTag: r.libraryTag,
              folder: r.folder,
              assets: [r.manifest, ...r.files],
            ),
          ...?kept?.releases.where((r) => !replaced.any(r.tag.startsWith)),
        ],
      );
      await writeStringAtomically(
        p.join(mirrorDir, KeyedMirrorRecord.fileName),
        jsonEncode(record.toJson()),
      );
      await _pruneKeyed(mirrorDir, record);
    } on FileSystemException catch (error, stack) {
      throwStorageAware(error, stack, mirrorDir);
    }
  }

  static Iterable<SemanticModelSpec> _specsOf(List<KeyedApp> apps) =>
      {for (final app in apps) app.spec.releasePrefix: app.spec}.values;

  static KeyedMirrorFile _catalogFile(KeyedApp app) {
    final bytes = utf8.encode(app.catalogJson);
    final sha = Sha256Stream.ofBytes(bytes);
    return (
      url: app.catalogUrl,
      path: 'catalog-${sha.substring(0, 12)}.json',
      size: bytes.length,
      sha256: sha,
    );
  }

  static Map<KeyedMirrorFile, SemanticModelSpec> _modelFiles(
    List<KeyedApp> apps,
  ) => {
    for (final app in apps)
      for (final file in app.spec.files)
        (
          url: '${app.spec.baseUrl}/${file.name}',
          path: '${app.spec.folder}/${file.name}',
          size: file.size,
          sha256: file.sha256,
        ): app.spec,
  };

  /// What [_syncKeyed] would bring; `null` when no set is published for
  /// [libraryTag], and an upper bound for a model the old set can supply.
  Future<int?> _keyedPendingBytes(
    String keyedDir,
    String libraryTag,
    List<KeyedApp> apps,
    Future<List<String>> Function() libraryTags,
  ) async {
    final record = KeyedMirrorRecord.load(keyedDir);
    final recorded = record?.files ?? const <KeyedMirrorFile>[];
    final models = {
      for (final f in _modelFiles(apps).keys) (f.path, f.size, f.sha256): f,
    }.values;
    var bytes = 0;
    for (final file in [
      for (final model in models)
        // Brought from another address, it is still the same file.
        recorded.firstWhere(
          (f) =>
              f.path == model.path &&
              f.size == model.size &&
              f.sha256 == model.sha256,
          orElse: () => model,
        ),
      ...apps.map(_catalogFile),
    ]) {
      if (!recorded.contains(file) ||
          await _heldLength(
                p.joinAll([keyedDir, ...file.path.split('/')]),
                file.size,
              ) !=
              file.size) {
        bytes += file.size;
      }
    }
    for (final spec in _specsOf(apps)) {
      final _Release? release;
      try {
        release = await _fetchRelease('${spec.releasePrefix}$libraryTag');
      } on _NoManifest {
        return null;
      }
      if (release == null) return null;
      final held = await _holdsKeyed(keyedDir, record, release);
      if (held && !await _hasNewDelta(record!, spec, libraryTag)) continue;
      final base = await _keyedRemote(spec, libraryTag);
      if (base == null) return null;
      final deltas = await _keyedDeltas(base, spec, await libraryTags(), null);
      var missing = 0;
      for (final r in [if (!held) base, ...deltas]) {
        if (held && record!.releases.any((h) => h.folder == r.folder)) continue;
        missing += r.manifest.size;
        missing += r.files.fold<int>(0, (sum, file) => sum + file.size);
      }
      // A delta [sync] would leave out for lack of room is no news. Half more
      // covers what joining a file's parts takes.
      if (held &&
          DiskSpaceProbe.lacksSpace(
            _freeBytesFor(keyedDir),
            missing + missing ~/ 2,
          )) {
        continue;
      }
      bytes += missing;
    }
    return bytes;
  }

  /// A base is published some minutes before the delta that leads to it.
  Future<bool> _hasNewDelta(
    KeyedMirrorRecord record,
    SemanticModelSpec spec,
    String libraryTag,
  ) async {
    final tag = '${spec.releasePrefix}delta-$libraryTag';
    if (record.releases.any((r) => r.tag == tag)) return false;
    try {
      return await _fetchRelease(tag) != null;
    } on _NoManifest {
      return false;
    }
  }

  Future<bool> _holdsKeyed(
    String keyedDir,
    KeyedMirrorRecord? record,
    _Release release,
  ) async {
    final held = record?.releases
        .where((r) => r.tag == release.releaseTag)
        .firstOrNull;
    if (held == null || held.assets.first.sha256 != release.digest) {
      return false;
    }
    for (final asset in held.assets) {
      final path = p.join(keyedDir, held.folder, asset.name);
      final published = release.assets[asset.name];
      final digest = published?['digest'];
      if (published?['size'] != asset.size ||
          (digest is String &&
              digest.toLowerCase() != 'sha256:${asset.sha256}') ||
          await _heldLength(path, asset.size) != asset.size) {
        return false;
      }
    }
    return true;
  }

  /// Deletes what [record] does not list.
  Future<void> _pruneKeyed(String mirrorDir, KeyedMirrorRecord record) async {
    final keep = {
      KeyedMirrorRecord.fileName,
      for (final file in record.files) file.path,
      for (final r in record.releases)
        for (final a in r.assets) '${r.folder}/${a.name}',
    };
    final folders = <Directory>[];
    for (final entry in await Directory(
      mirrorDir,
    ).list(recursive: true, followLinks: false).toList()) {
      if (entry is Directory) {
        folders.add(entry);
        continue;
      }
      final path = p.split(p.relative(entry.path, from: mirrorDir)).join('/');
      if (SemanticSearchAssets._kept(path, keep)) continue;
      try {
        await entry.delete();
      } on FileSystemException {
        continue;
      }
    }
    for (final folder in folders.reversed) {
      try {
        if (await folder.list(followLinks: false).isEmpty) {
          await folder.delete();
        }
      } on FileSystemException {
        continue;
      }
    }
  }

  /// No Otzaria on the drive reads the segment set any more.
  Future<void> _dropSegmentsSet(String mirrorDir) async {
    try {
      if (!await Directory(mirrorDir).exists()) return;
      await _dropSegmentVectors(mirrorDir);
      await _pruneGeneration(Directory(mirrorDir));
    } on FileSystemException {
      return;
    }
  }

  /// Leaves the model, which the next set may use. The catalogue and the plan
  /// go first, so a stop midway leaves no half set in use.
  Future<void> _dropSegmentVectors(String mirrorDir) async {
    for (final name in [
      SemanticSearchAssets.manifestFileName,
      SemanticCatalogStore.fileName,
    ]) {
      final file = File(p.join(mirrorDir, name));
      if (await file.exists()) await file.delete();
    }
    for (final folder in await _segmentVectors(mirrorDir)) {
      await _pruneGeneration(folder);
    }
  }

  /// The vectors folders of the segment set, of every library version.
  Future<List<Directory>> _segmentVectors(String mirrorDir) async => [
    if (await Directory(mirrorDir).exists())
      await for (final tag in Directory(mirrorDir).list(followLinks: false))
        if (tag is Directory &&
            SemanticSearchAssets._libraryTag.hasMatch(p.basename(tag.path)))
          await for (final entry in tag.list(followLinks: false))
            if (entry is Directory &&
                SemanticSearchAssets._vectorsFolder.hasMatch(
                  p.basename(entry.path),
                ))
              entry,
  ];

  /// What [full] measured would fit once the segment vectors are gone.
  Future<bool> _fitsInPlaceOf(
    String segmentsDir,
    StorageFullException full,
  ) async {
    final free = full.freeBytes;
    final needed = full.neededBytes;
    if (free == null || needed == null) return false;
    var freed = 0;
    for (final folder in await _segmentVectors(segmentsDir)) {
      await for (final entry in folder.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entry is File && p.extension(entry.path).toLowerCase() != '.lock') {
          freed += await entry.length();
        }
      }
    }
    return freed > 0 && !DiskSpaceProbe.lacksSpace(free + freed, needed);
  }
}
