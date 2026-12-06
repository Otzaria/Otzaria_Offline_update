import 'package:http/http.dart' as http;
import 'package:seforim_library_updater/seforim_library_updater.dart';

class _UnusedHttpClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      throw StateError('MirrorReleasesClient sends through its source');
}

final RegExp _patchName = RegExp(r'^patch-v(\d+)-v(\d+)\.db\.zst(?:\.|$)');

/// קובץ עדכון מעל הגודל הזה הוא צעד ודאי; מתחת ל-[_markerMaxBytes] הוא סמן
/// מחסום (fullRebase, ~350 בתים); בין השניים לא ברור, ואז לא מסננים.
const int _stepMinBytes = 64 * 1024;
const int _markerMaxBytes = 1024;

/// [releases] בלי קובצי עדכון שמתחילים מתחת ל-[fromVersion]: עדכון מתקדם רק
/// קדימה, ולכן אף מחשב רשום אינו יכול להחיל אותם.
List<LibraryRelease> withoutPatchesBelow(
  List<LibraryRelease> releases,
  int fromVersion,
) => _withoutPatches(releases, (from, to) => from < fromVersion);

/// [releases] בלי קשתות קפיצה (`patch-vA-vB`, B>A+1) שצעדי A..B מחליפים בלי
/// לשנות את תוכנית המתכנן הלא-מקוון לאף גרסה מקומית ולאף מסד מלא בחלון.
List<LibraryRelease> withoutJumpPatches(
  List<LibraryRelease> releases, {
  required bool allowPrerelease,
  int historyDepth = LibraryMirrorExporter.defaultHistoryDepth,
}) {
  final recent =
      LibraryUpdateDiscovery.eligibleReleases(
        releases,
        allowPrerelease: allowPrerelease,
      ).where(_inExporterWindow).toList()..sort(
        (a, b) => LibraryUpdateDiscovery.releaseVersionOf(
          b,
        ).compareTo(LibraryUpdateDiscovery.releaseVersionOf(a)),
      );
  final window = recent.take(historyDepth < 1 ? 1 : historyDepth).toList();

  // קשת בחלון שאינה צעד ודאי ואינה סמן מחסום ודאי (מפוצלת, חסרה או בגודל
  // לא ברור) אינה נראית לסימולציה, ולכן אין מסננים כלל.
  final steps = <(int, int), int>{};
  final markers = <(int, int), int>{};
  final carriers = <({int version, int bytes})>[];
  for (final release in window) {
    for (final asset in release.assets) {
      if (!asset.isDeltaManifest) continue;
      final edge = _edgeOf(asset.name);
      if (edge == null) continue;
      final base = asset.name.substring(
        0,
        asset.name.length - '.manifest.json'.length,
      );
      final data = [
        for (final a in release.assets)
          if (!a.isDeltaManifest && _edgeOf(a.name) == edge) a,
      ];
      final size = data.length == 1 && data.single.name == base
          ? data.single.size
          : -1;
      if (size >= _stepMinBytes) {
        steps[edge] = size;
      } else if (size >= 0 && size < _markerMaxBytes) {
        markers[edge] = size;
      } else {
        return releases;
      }
    }
    final full = _fullDbBytes(release);
    if (full != null) {
      carriers.add((
        version: LibraryUpdateDiscovery.releaseVersionOf(release),
        bytes: full,
      ));
    }
  }
  if (carriers.isEmpty || carriers.any((c) => c.bytes <= 0)) return releases;

  final candidates = [
    for (final (from, to) in steps.keys)
      if (to - from >= 2 && _chained(steps, from, to)) (from, to),
  ]..sort((a, b) => a.$2 != b.$2 ? b.$2.compareTo(a.$2) : a.$1.compareTo(b.$1));
  if (candidates.isEmpty) return releases;

  final before = _outcomes(steps, markers, carriers);
  final dropped = <(int, int)>{};
  for (final jump in candidates) {
    final trial = {
      for (final e in steps.entries)
        if (e.key != jump && !dropped.contains(e.key)) e.key: e.value,
    };
    if (_sameOutcomes(before, _outcomes(trial, markers, carriers, steps))) {
      dropped.add(jump);
    }
  }
  if (dropped.isEmpty) return releases;
  return _withoutPatches(releases, (from, to) => dropped.contains((from, to)));
}

bool _chained(Map<(int, int), int> steps, int from, int to) {
  for (var v = from; v < to; v++) {
    if (!steps.containsKey((v, v + 1))) return false;
  }
  return true;
}

/// גודל המסד המלא של [release]: קובץ יחיד, או סכום החלקים של מסד מפוצל.
int? _fullDbBytes(LibraryRelease release) {
  final full = release.fullDbAssetFor(
    maxSchemaVersion: kSupportedDbSchemaVersion,
  );
  if (full == null) return null;
  final archive = full.splitArchiveName;
  if (archive == null) return full.size;
  return release.assets
      .where((a) => a.name.startsWith('$archive.part'))
      .fold<int>(0, (sum, a) => sum + (a.size > 0 ? a.size : 0));
}

/// הקשתות שנשארות בכונן כש-[chosen] נבחר כנשא: `_dropSlowPatches` (עם זיכוי
/// ובלעדיו עד הנשא) ו-`_dropUselessPatches` של המייצא.
Map<(int, int), int> _exporterPruned(
  Map<(int, int), int> steps,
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
  final kept = {
    for (final MapEntry(key: edge, value: bytes) in steps.entries)
      if (!slow(edge, bytes, credit: true) &&
          !slow(edge, bytes, credit: edge.$2 > chosen.version))
        edge: bytes,
  };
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
  Map<(int, int), int> steps,
  Map<(int, int), int> markers,
  List<({int version, int bytes})> carriers, [
  Map<(int, int), int>? spanned,
]) {
  final all = spanned ?? steps;
  List<PatchEdge> edgesOf(Map<(int, int), int> kept) => [
    for (final MapEntry<(int, int), int> entry in kept.entries)
      PatchEdge(
        manifest: DeltaManifest(
          fromVersion: entry.key.$1,
          toVersion: entry.key.$2,
          fromSchemaVersion: kSupportedDbSchemaVersion,
          toSchemaVersion: kSupportedDbSchemaVersion,
          fromContentHash: '',
          toContentHash: '',
          patchFiles: [
            PatchFileEntry(
              file: 'v${entry.key.$1}-v${entry.key.$2}',
              compression: 'zstd',
              sha256: '',
              size: entry.value,
              uncompressedSha256: '',
              uncompressedSize: 0,
            ),
          ],
        ),
        patchFileUrls: const {},
        manifestUrl: 'v${entry.key.$1}-v${entry.key.$2}',
      ),
  ];
  const planner = OfflineLibraryUpdatePlanner();
  final out = <String>[];
  for (final carrier in carriers) {
    final edges = edgesOf(_exporterPruned(steps, carriers, carrier));
    var latest = carrier.version;
    var lowest = carrier.version;
    final ends = [...all.keys, ...markers.keys];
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
        '|${plan.fullDownloadFallback?.targetVersion}',
      );
    }
  }
  return out;
}

bool _sameOutcomes(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// מה שהמייצא מקבל. במצב אישי הקפיצות נשארות: שם `_fullDbBeatsPatches` של
/// המנוע מכריע עם זיכוי הורדה, והמתכנן הלא-מקוון אינו חוזה אותו.
List<LibraryRelease> mirrorReleases(
  List<LibraryRelease> releases, {
  required int? fromVersion,
  required bool allowPrerelease,
  bool dropJumps = true,
}) => fromVersion != null
    ? withoutPatchesBelow(releases, fromVersion)
    : dropJumps
    ? withoutJumpPatches(releases, allowPrerelease: allowPrerelease)
    : releases;

/// כמו `recentReleases` של המייצא.
bool _inExporterWindow(LibraryRelease release) =>
    release.deltaManifestAssets.isNotEmpty ||
    release.fullDbAssetFor(maxSchemaVersion: kSupportedDbSchemaVersion) !=
        null ||
    release.unsupportedFullDbSchemaFor(
          maxSchemaVersion: kSupportedDbSchemaVersion,
        ) !=
        null;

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
) => [
  for (final release in releases)
    LibraryRelease(
      tag: release.tag,
      isPrerelease: release.isPrerelease,
      isDraft: release.isDraft,
      publishedAt: release.publishedAt,
      assets: [
        for (final asset in release.assets)
          if (!_dropped(asset.name, drop)) asset,
      ],
    ),
];

bool _dropped(String name, bool Function(int from, int to) drop) {
  final edge = _edgeOf(name);
  return edge != null && drop(edge.$1, edge.$2);
}

/// המייצא לוקח כל patch שב-releases; הסינון כאן ולא במנוע, כי את
/// seforim_library_updater לא משנים מהריפו הזה. ראו [mirrorReleases].
class MirrorReleasesClient extends GithubLibraryReleaseClient {
  MirrorReleasesClient(
    this._source, {
    required this.fromVersion,
    required this.allowPrerelease,
    this.dropJumps = true,
  }) : super(httpClient: _unused);

  // כל בקשה עוברת דרך [_source]; זה רק ממלא את מחלקת הבסיס.
  static final http.Client _unused = _UnusedHttpClient();

  final GithubLibraryReleaseClient _source;
  final int? fromVersion;
  final bool allowPrerelease;

  /// כבוי בסכמה קריאה: שם manifest שלא פוענח עדיין נושא שם של צעד.
  final bool dropJumps;
  Future<List<LibraryRelease>>? _filtered;

  @override
  Future<List<LibraryRelease>> fetchReleases() =>
      _filtered ??= _source.fetchReleases().then(
        (all) => mirrorReleases(
          all,
          fromVersion: fromVersion,
          allowPrerelease: allowPrerelease,
          dropJumps: dropJumps,
        ),
      );

  @override
  Future<DeltaManifest> fetchManifest(String url) => _source.fetchManifest(url);

  @override
  Future<ReleaseAsset> resolveSplitAsset(
    LibraryRelease release,
    ReleaseAsset manifestAsset,
  ) => _source.resolveSplitAsset(release, manifestAsset);
}
