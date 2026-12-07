import 'dart:isolate';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:http/http.dart' as http;
import 'package:seforim_library_updater/seforim_library_updater.dart';

class _UnusedHttpClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      throw StateError('MirrorReleasesClient sends through its source');
}

final RegExp _patchName = RegExp(r'^patch-v(\d+)-v(\d+)\.db\.zst(?:\.|$)');

final _sha256 = RegExp(r'^[a-f0-9]{64}$');

/// [releases] בלי קובצי עדכון שמתחילים מתחת ל-[fromVersion]: עדכון מתקדם רק
/// קדימה, ולכן אף מחשב רשום אינו יכול להחיל אותם.
List<LibraryRelease> withoutPatchesBelow(
  List<LibraryRelease> releases,
  int fromVersion,
) => _withoutPatches(releases, (from, to) => from < fromVersion);

/// קשתות קפיצה (`patch-vA-vB`, B>A+1) שצעדי A..B מחליפים בלי
/// לשנות את תוכנית המתכנן הלא-מקוון לאף גרסה מקומית ולאף מסד מלא בחלון.
Future<Set<(int, int)>> _findJumps(
  List<LibraryRelease> window,
  Map<String, DeltaManifest> manifests,
  Map<String, ReleaseAsset> splits,
) => Isolate.run(() => _redundantJumps(window, manifests, splits));

Set<(int, int)> _redundantJumps(
  List<LibraryRelease> window,
  Map<String, DeltaManifest> manifests,
  Map<String, ReleaseAsset> splits,
) {
  final steps = <(int, int), PatchEdge>{};
  final markers = <(int, int)>{};
  final metadataBytes = <(int, int), int>{};
  final states = <int, (int, String)>{};
  var highestRouteSchema = 0;
  final carriers = <({int version, int bytes})>[];
  for (final release in window) {
    final version = LibraryUpdateDiscovery.releaseVersionOf(release);
    for (final asset in release.deltaManifestAssets) {
      final manifest = manifests[asset.downloadUrl]!;
      final from = manifest.fromVersion;
      final to = manifest.toVersion;
      final key = (from, to);
      if (_edgeOf(asset.name) != key ||
          to != version ||
          from >= to ||
          metadataBytes.containsKey(key)) {
        return {};
      }
      metadataBytes[key] = asset.size;
      if (manifest.fullRebase) {
        markers.add(key);
        continue;
      }
      final edge = PatchEdge(
        manifest: manifest,
        patchFileUrls: const {},
        manifestUrl: asset.downloadUrl,
      );
      if (!edge.isApplicable || manifest.patchFiles.length != 1) {
        return {};
      }
      final patch = manifest.patchFiles.single;
      final data = release.assetByName(patch.file);
      if (data == null ||
          data.size <= 0 ||
          data.size != patch.size ||
          patch.uncompressedSize <= 0 ||
          !_sha256.hasMatch(patch.sha256) ||
          !_sha256.hasMatch(patch.uncompressedSha256) ||
          !_sha256.hasMatch(manifest.fromContentHash) ||
          !_sha256.hasMatch(manifest.toContentHash) ||
          (manifest.fromTableContentHashes?.values.any(
                (s) => !_sha256.hasMatch(s),
              ) ??
              false) ||
          (manifest.toTableContentHashes?.values.any(
                (s) => !_sha256.hasMatch(s),
              ) ??
              false) ||
          asset.name != '${patch.file}.manifest.json' ||
          (data.digest != null && data.digest != 'sha256:${patch.sha256}')) {
        return {};
      }
      // A re-published version can carry different content. The replacement
      // must start, join and end at the same DB states as the direct patch.
      final source = (manifest.fromSchemaVersion, manifest.fromContentHash);
      final target = (manifest.toSchemaVersion, manifest.toContentHash);
      if (states.putIfAbsent(from, () => source) != source ||
          states.putIfAbsent(to, () => target) != target) {
        return {};
      }
      highestRouteSchema = math.max(
        highestRouteSchema,
        math.max(source.$1, target.$1),
      );
      steps[key] = edge;
    }
    final full = release.fullDbAssetFor(
      maxSchemaVersion: kSupportedDbSchemaVersion,
    );
    if (full != null) {
      final resolved = full.isSplitFullDbManifest
          ? splits[full.downloadUrl]!
          : full;
      if (resolved.size <= 0) return {};
      final schema = ReleaseAsset.fullDbSchemaOfName(resolved.name);
      if (schema == null) return {};
      highestRouteSchema = math.max(highestRouteSchema, schema);
      carriers.add((version: version, bytes: resolved.size));
    }
  }
  if (carriers.isEmpty) return {};

  final keys = steps.keys.toSet();
  // A USB mirror is shared between PCs. The simulation includes all these
  // schemas, so use it only for jumps whose own endpoints require that same
  // capability. An older reader may depend on a jump across a newer schema.
  final candidates = [
    for (final (from, to) in steps.keys)
      if (math.max(states[from]!.$1, states[to]!.$1) == highestRouteSchema &&
          _chained(keys, from, to))
        (from, to),
  ]..sort((a, b) => a.$2 != b.$2 ? b.$2.compareTo(a.$2) : a.$1.compareTo(b.$1));
  if (candidates.isEmpty) return {};

  final before = _outcomes(steps, metadataBytes, markers, carriers);
  final dropped = <(int, int)>{};
  for (final jump in candidates) {
    final trial = {
      for (final e in steps.entries)
        if (e.key != jump && !dropped.contains(e.key)) e.key: e.value,
    };
    if (const ListEquality<String>().equals(
      before,
      _outcomes(trial, metadataBytes, markers, carriers, steps),
    )) {
      dropped.add(jump);
    }
  }
  return dropped;
}

bool _chained(Set<(int, int)> edges, int from, int to) {
  if (to - from < 2 || to - from > edges.length) return false;
  for (var v = from; v < to; v++) {
    if (!edges.contains((v, v + 1))) return false;
  }
  return true;
}

/// הקשתות שנשארות בכונן כש-[chosen] נבחר כנשא: `_dropSlowPatches` (עם זיכוי
/// ובלעדיו עד הנשא) ו-`_dropUselessPatches` של המייצא.
Map<(int, int), PatchEdge> _exporterPruned(
  Map<(int, int), PatchEdge> steps,
  Map<(int, int), int> metadataBytes,
  List<({int version, int bytes})> carriers,
  ({int version, int bytes}) chosen,
) {
  final newest = carriers.reduce((a, b) => b.version > a.version ? b : a);
  const time = ApplyTimeEstimate();
  final fullSeconds = time.fullRouteSeconds(newest.bytes);
  bool slow((int, int) edge, int bytes, {required bool credit}) =>
      edge.$2 <= newest.version &&
      time.isOutOfRange(
        time.deltaRouteSeconds([bytes]),
        fullSeconds,
        savedDownloadBytes: credit ? newest.bytes - bytes : 0,
      );
  final kept = <(int, int), PatchEdge>{};
  for (final MapEntry(key: key, value: edge) in steps.entries) {
    final bytes = edge.compressedSize + metadataBytes[key]!;
    if (!slow(key, bytes, credit: true) &&
        !slow(key, bytes, credit: key.$2 > chosen.version)) {
      kept[key] = edge;
    }
  }
  final reach = <int, int>{};
  var changed = true;
  while (changed) {
    changed = false;
    for (final (from, to) in kept.keys) {
      final candidate = reach[to] ?? to;
      if (candidate > (reach[from] ?? from)) {
        reach[from] = candidate;
        changed = true;
      }
    }
  }
  final target = reach[chosen.version] ?? chosen.version;
  kept.removeWhere((edge, _) => (reach[edge.$2] ?? edge.$2) < target);
  return kept;
}

/// תוצאת [OfflineLibraryUpdatePlanner.plan] על מה שהמייצא משאיר, לכל גרסה
/// ולכל מסד מלא. סמן אינו קשת למתכנן, אך גרסאותיו נבדקות; [spanned] — ללא קפיצה.
List<String> _outcomes(
  Map<(int, int), PatchEdge> steps,
  Map<(int, int), int> metadataBytes,
  Set<(int, int)> markers,
  List<({int version, int bytes})> carriers, [
  Map<(int, int), PatchEdge>? spanned,
]) {
  final all = spanned ?? steps;
  const planner = OfflineLibraryUpdatePlanner();
  final out = <String>[];
  for (final carrier in carriers) {
    final edges = _exporterPruned(
      steps,
      metadataBytes,
      carriers,
      carrier,
    ).values.toList();
    var latest = carrier.version;
    var lowest = carrier.version;
    final ends = [...all.keys, ...markers];
    for (final (from, to) in ends) {
      if (to > latest) latest = to;
      if (from < lowest) lowest = from;
    }
    final first = lowest > 0 ? lowest - 1 : 0;
    final locals = <int>{
      first,
      carrier.version - 1,
      carrier.version,
      for (final (from, to) in ends) ...[from - 1, from, to - 1, to],
    }.where((v) => v >= first && v < latest).toList()..sort();
    final full = ReleaseAsset(
      name: 'full',
      downloadUrl: '',
      size: carrier.bytes,
    );
    for (final v in [...locals, null]) {
      final plan = planner.plan(
        localVersion: v ?? 0,
        hasLocalVersionMeta: v != null,
        latestVersion: latest,
        edges: edges,
        latestFullDbAsset: full,
        fullDbReleaseTag: 'full',
        latestFullDbVersion: carrier.version,
      );
      out.add(
        '${carrier.version}@$v:${plan.kind.name}>${plan.targetVersion}'
        '+${plan.followUpDelta?.targetVersion}'
        '|${plan.fullDownloadFallback?.targetVersion}'
        '+${plan.fullDownloadFallback?.followUpDelta?.targetVersion}',
      );
    }
  }
  return out;
}

(int, int)? _edgeOf(String name) {
  final match = _patchName.firstMatch(name);
  if (match == null) return null;
  final from = int.tryParse(match.group(1)!);
  final to = int.tryParse(match.group(2)!);
  return from == null || to == null ? null : (from, to);
}

List<LibraryRelease> _withoutPatches(
  List<LibraryRelease> releases,
  bool Function(int from, int to) drop,
) => [for (final release in releases) _filterRelease(release, drop)];

LibraryRelease _filterRelease(
  LibraryRelease release,
  bool Function(int, int) drop,
) => LibraryRelease(
  tag: release.tag,
  isPrerelease: release.isPrerelease,
  isDraft: release.isDraft,
  publishedAt: release.publishedAt,
  assets: [
    for (final asset in release.assets)
      if (!_dropped(asset.name, drop)) asset,
  ],
);

bool _dropped(String name, bool Function(int from, int to) drop) {
  final edge = _edgeOf(name);
  return edge != null && drop(edge.$1, edge.$2);
}

/// המייצא לוקח כל patch שב-releases; הסינון כאן ולא במנוע, כי את
/// seforim_library_updater לא משנים מהריפו הזה. ראו [_redundantJumps].
class MirrorReleasesClient extends GithubLibraryReleaseClient {
  MirrorReleasesClient(
    this._source, {
    required this.fromVersion,
    required this.allowPrerelease,
    this.dropJumps = true,
    this.historyDepth = LibraryMirrorExporter.defaultHistoryDepth,
    DownloadScheduler? scheduler,
    this.isCancelled,
  }) : _scheduler = scheduler ?? DownloadScheduler(),
       super(httpClient: _unused);

  // כל בקשה עוברת דרך [_source]; זה רק ממלא את מחלקת הבסיס.
  static final http.Client _unused = _UnusedHttpClient();

  final GithubLibraryReleaseClient _source;
  final int? fromVersion;
  final bool allowPrerelease;

  /// כבוי בסכמה קריאה: שם manifest שלא פוענח עדיין נושא שם של צעד.
  final bool dropJumps;
  final int historyDepth;
  final DownloadScheduler _scheduler;
  final bool Function()? isCancelled;
  final _manifests = <String, DeltaManifest>{};
  final _splits = <String, ReleaseAsset>{};
  Future<List<LibraryRelease>>? _filtered;

  @override
  Future<List<LibraryRelease>> fetchReleases() => _filtered ??= _filter();

  Future<List<LibraryRelease>> _filter() async {
    final all = await _source.fetchReleases();
    if (fromVersion case final from?) return withoutPatchesBelow(all, from);
    if (!dropJumps) return all;
    final exporter = LibraryMirrorExporter(
      client: _source,
      historyDepth: historyDepth,
      supportedDbSchemaVersion: kSupportedDbSchemaVersion,
    );
    final List<LibraryRelease> window;
    try {
      window = exporter.recentReleases(
        LibraryUpdateDiscovery.eligibleReleases(
          all,
          allowPrerelease: allowPrerelease,
        ),
      );
    } finally {
      exporter.dispose();
    }
    // A second PC may open a mixed mirror in stable-only mode. A prerelease
    // step or carrier cannot guarantee a route for that PC.
    if (window.any((r) => r.isPrerelease) &&
        window.any((r) => !r.isPrerelease)) {
      return all;
    }
    final versions = <int>{};
    final names = <(int, int)>{};
    for (final release in window) {
      if (release.unsupportedFullDbSchemaFor(
                maxSchemaVersion: kSupportedDbSchemaVersion,
              ) !=
              null ||
          release.assets.any(
            (a) =>
                (a.isFullDbArchive || a.isSplitFullDbManifest) && a.size <= 0,
          )) {
        return all;
      }
      if (!versions.add(LibraryUpdateDiscovery.releaseVersionOf(release))) {
        return all;
      }
      for (final asset in release.deltaManifestAssets) {
        final edge = _edgeOf(asset.name);
        if (edge == null || !names.add(edge)) return all;
      }
    }
    // Only pay for early manifest reads if a jump has a complete named chain.
    if (!names.any((edge) => _chained(names, edge.$1, edge.$2))) return all;
    try {
      await _scheduler.run<void>([
        for (final release in window) ...[
          for (final asset in release.deltaManifestAssets)
            () async {
              _checkCancelled();
              _manifests[asset.downloadUrl] = await _source.fetchManifest(
                asset.downloadUrl,
              );
            },
          if (release.fullDbAssetFor(
                maxSchemaVersion: kSupportedDbSchemaVersion,
              )
              case final full? when full.isSplitFullDbManifest)
            () async {
              _checkCancelled();
              _splits[full.downloadUrl] = await _source.resolveSplitAsset(
                release,
                full,
              );
            },
        ],
      ]);
    } on PatchDownloadCancelled {
      rethrow;
    } catch (_) {
      // The exporter's normal retry and warning policy still runs on the full
      // graph. Successful reads stay cached for this export only.
      return all;
    }
    _checkCancelled();
    final dropped = await _findJumps(window, _manifests, _splits);
    _checkCancelled();
    if (dropped.isEmpty) return all;
    final tags = window.map((r) => r.tag).toSet();
    return [
      for (final release in all)
        if (tags.contains(release.tag))
          _filterRelease(release, (from, to) => dropped.contains((from, to)))
        else
          release,
    ];
  }

  void _checkCancelled() {
    if (isCancelled?.call() ?? false) throw const PatchDownloadCancelled();
  }

  @override
  Future<DeltaManifest> fetchManifest(String url) async =>
      _manifests[url] ?? await _source.fetchManifest(url);

  @override
  Future<ReleaseAsset> resolveSplitAsset(
    LibraryRelease release,
    ReleaseAsset manifestAsset,
  ) async =>
      _splits[manifestAsset.downloadUrl] ??
      await _source.resolveSplitAsset(release, manifestAsset);
}
