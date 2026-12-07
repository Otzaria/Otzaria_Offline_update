import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:library_manager/src/services/personal_releases_client.dart';
import 'package:library_manager/src/services/readable_schema_limit.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart';

const _mb = 1 << 20;

LibraryRelease _release(
  int v,
  Map<String, int> patches, {
  bool full = false,
  bool prerelease = false,
  String tagSuffix = '2026',
  int fullSchema = 7,
}) {
  ReleaseAsset asset(String name, int bytes) => ReleaseAsset(
    name: name,
    downloadUrl: 'https://test/v$v-$tagSuffix/$name',
    size: bytes,
  );
  return LibraryRelease(
    tag: 'v$v-$tagSuffix',
    isPrerelease: prerelease,
    isDraft: false,
    publishedAt: null,
    assets: [
      if (full) asset('seforim-schema$fullSchema.db.zst', 2000 * _mb),
      for (final entry in patches.entries) ...[
        asset('patch-${entry.key}.db.zst', entry.value),
        asset('patch-${entry.key}.db.zst.manifest.json', 500),
      ],
    ],
  );
}

class _Source extends GithubLibraryReleaseClient {
  _Source(this.releases, {this.alter}) : super(httpClient: http.Client());
  final List<LibraryRelease> releases;
  final void Function(String name, Map<String, dynamic> json)? alter;
  final reads = <String, int>{};
  @override
  Future<List<LibraryRelease>> fetchReleases() async => releases;
  @override
  Future<DeltaManifest> fetchManifest(String url) async {
    reads.update(url, (n) => n + 1, ifAbsent: () => 1);
    final uri = Uri.parse(url);
    final asset = uri.pathSegments.last;
    final match = RegExp(r'^patch-v(\d+)-v(\d+)').firstMatch(asset)!;
    final from = int.parse(match.group(1)!);
    final to = int.parse(match.group(2)!);
    final file = asset.replaceFirst('.manifest.json', '');
    final size = releases
        .firstWhere((r) => r.tag == uri.pathSegments.first)
        .assetByName(file)!
        .size;
    final json = <String, dynamic>{
      'fromVersion': from,
      'toVersion': to,
      'fromSchemaVersion': 7,
      'toSchemaVersion': 7,
      'patchFormatVersion': 4,
      'fromContentHash': from.toRadixString(16).padLeft(64, '0'),
      'toContentHash': to.toRadixString(16).padLeft(64, '0'),
      'patchFiles': [
        <String, dynamic>{
          'file': file,
          'size': size,
          'sha256': '0' * 64,
          'compression': 'zstd',
          'uncompressedSize': size,
          'uncompressedSha256': '0' * 64,
        },
      ],
    };
    alter?.call(asset, json);
    return DeltaManifest.fromJson(json);
  }
}

Set<String> _edges(List<LibraryRelease> all) => {
  for (final r in all)
    for (final a in r.deltaManifestAssets)
      a.name
          .replaceFirst('patch-', '')
          .replaceFirst('.db.zst.manifest.json', ''),
};

void main() {
  final history = [
    _release(42, {
      'v38-v42': 323 * _mb,
      'v40-v42': 264 * _mb,
      'v41-v42': 252 * _mb,
    }, full: true),
    _release(41, {'v40-v41': 15 * _mb}, full: true),
    _release(40, {'v39-v40': 5 * _mb}, full: true),
    _release(39, {'v38-v39': 66 * _mb}, full: true),
  ];
  Future<Set<String>> filtered(
    List<LibraryRelease> releases, {
    int? from,
    int depth = 10,
    bool dropJumps = true,
    void Function(String name, Map<String, dynamic> json)? alter,
  }) async => _edges(
    await MirrorReleasesClient(
      _Source(releases, alter: alter),
      fromVersion: from,
      allowPrerelease: false,
      dropJumps: dropJumps,
      historyDepth: depth,
    ).fetchReleases(),
  );

  test(
    'verified single steps replace jumps; manifests are read just once',
    () async {
      final source = _Source(history);
      final client = MirrorReleasesClient(
        source,
        fromVersion: null,
        allowPrerelease: false,
      );
      final result = await client.fetchReleases();
      expect(_edges(result), {'v41-v42', 'v40-v41', 'v39-v40', 'v38-v39'});
      for (final r in result) {
        expect(r.assets.where((a) => a.isFullDbArchive), hasLength(1));
        for (final asset in r.deltaManifestAssets) {
          await client.fetchManifest(asset.downloadUrl);
        }
      }
      expect(source.reads, hasLength(6));
      expect(source.reads.values, everyElement(1));
    },
  );

  final variants = <String, void Function(Map<String, dynamic>)>{
    'full rebase with a large file': (m) => m['fullRebase'] = true,
    'unsupported patch format': (m) => m['patchFormatVersion'] = 999,
    'unsupported schema': (m) => m['toSchemaVersion'] = 999,
    'unreadable manifest': (m) => m.remove('patchFiles'),
    'unexpected patch filename': (m) =>
        m['patchFiles'][0]['file'] = 'different.zst',
    'invalid compressed checksum': (m) => m['patchFiles'][0]['sha256'] = 'bad',
    'invalid expanded checksum': (m) =>
        m['patchFiles'][0]['uncompressedSha256'] = '',
    'invalid table checksum': (m) {
      m['fromTableContentHashes'] = {'book': '0' * 64};
      m['toTableContentHashes'] = {'book': 'bad'};
    },
    'invalid source checksum': (m) => m['fromContentHash'] = 'bad',
    'unknown expanded size': (m) => m['patchFiles'][0]['uncompressedSize'] = 0,
    'size mismatch': (m) => m['patchFiles'][0]['size'] = 1,
    'split or missing part': (m) => m['patchFiles'].add({
      ...(m['patchFiles'][0] as Map<String, dynamic>),
      'file': 'extra.zst',
    }),
    'different source after republish': (m) => m['fromContentHash'] = 'f' * 64,
    'different target after republish': (m) => m['toContentHash'] = 'f' * 64,
    'different edge in the manifest': (m) => m['fromVersion'] = 39,
  };
  for (final variant in variants.entries) {
    test('a valid jump survives a replacement with ${variant.key}', () async {
      final edges = await filtered(
        history,
        alter: (name, m) {
          if (name.startsWith('patch-v40-v41.')) variant.value(m);
        },
      );
      expect(edges, contains('v40-v42'));
    });
  }

  test(
    'a barrier marker is retained without contributing to a chain',
    () async {
      final releases = [
        _release(42, {
          'v40-v42': 264 * _mb,
          'v41-v42': 252 * _mb,
          'v26-v42': 346,
        }, full: true),
        history[1],
      ];
      final edges = await filtered(
        releases,
        alter: (name, m) {
          if (name.startsWith('patch-v26-v42.')) m['fullRebase'] = true;
        },
      );
      expect(edges, contains('v26-v42'));
      expect(edges, isNot(contains('v40-v42')));
    },
  );

  test('the exporter history window, missing steps and prereleases', () async {
    final shallow = await filtered(history, depth: 3);
    expect(shallow, contains('v38-v42'));
    expect(shallow, isNot(contains('v40-v42')));
    expect(await filtered([history[0], history[2]]), contains('v40-v42'));
    expect(
      await filtered([
        history[0],
        _release(41, {'v40-v41': 15 * _mb}, prerelease: true),
      ]),
      contains('v40-v42'),
    );
  });
  test(
    'multiple published releases for the same version keep their jumps',
    () async {
      expect(
        await filtered([
          ...history,
          _release(41, {'v40-v41': 15 * _mb}, tagSuffix: 'repack'),
        ]),
        contains('v40-v42'),
      );
    },
  );
  test(
    'the cheaper jump stays when its chain would lose to a full DB',
    () async {
      final edges = await filtered([
        _release(8, {'v6-v8': 30 * _mb, 'v7-v8': 600 * _mb}, full: true),
        _release(7, {'v6-v7': 20 * _mb}, full: true),
      ]);
      expect(edges, contains('v6-v8'));
    },
  );
  test('a jump that only survives exporter pruning stays', () async {
    final edges = await filtered([
      _release(6, {'v2-v6': 6 * _mb, 'v5-v6': 9 * _mb}, full: true),
      _release(5, {'v4-v5': 10 * _mb, 'v3-v5': 793 * _mb}),
      _release(4, {'v3-v4': 137 * _mb, 'v1-v4': 8 * _mb}),
      _release(3, {'v2-v3': 237 * _mb}),
      _release(2, {'v1-v2': 263 * _mb}),
    ]);
    expect(edges, contains('v1-v4'));
  });
  test('personal and readable-schema modes skip validation reads', () async {
    for (final from in [40, null]) {
      final source = _Source(history);
      final client = MirrorReleasesClient(
        source,
        fromVersion: from,
        allowPrerelease: false,
        dropJumps: from != null,
      );
      final edges = _edges(await client.fetchReleases());
      expect(edges, contains('v40-v42'));
      expect(edges.contains('v38-v42'), from == null);
      expect(source.reads, isEmpty);
    }
  });
  test(
    'a prerelease step cannot remove a route needed on a stable-only PC',
    () async {
      final source = _Source([
        history.first,
        _release(41, {'v40-v41': 15 * _mb}, prerelease: true),
      ]);
      final client = MirrorReleasesClient(
        source,
        fromVersion: null,
        allowPrerelease: true,
      );
      expect(_edges(await client.fetchReleases()), contains('v40-v42'));
      expect(source.reads, isEmpty);
    },
  );
  test('an advertised full DB with unknown size retains all routes', () async {
    final r = history[1];
    final unknown = LibraryRelease(
      tag: r.tag,
      isPrerelease: false,
      isDraft: false,
      publishedAt: null,
      assets: [
        for (final a in r.assets)
          if (a.isFullDbArchive)
            ReleaseAsset(name: a.name, downloadUrl: a.downloadUrl, size: 0)
          else
            a,
      ],
    );
    expect(await filtered([history.first, unknown]), contains('v40-v42'));
  });
  test(
    'a schema-6 PC keeps its direct route across a schema-7 intermediate',
    () async {
      final releases = [
        _release(
          42,
          {'v40-v42': 8 * _mb, 'v41-v42': 3 * _mb},
          full: true,
          fullSchema: 6,
        ),
        _release(41, {'v40-v41': 2 * _mb}, full: true),
      ];
      final source = _Source(
        releases,
        alter: (_, manifest) {
          manifest['fromSchemaVersion'] = manifest['fromVersion'] == 41 ? 7 : 6;
          manifest['toSchemaVersion'] = manifest['toVersion'] == 41 ? 7 : 6;
        },
      );
      final client = MirrorReleasesClient(
        source,
        fromVersion: null,
        allowPrerelease: false,
      );
      final kept = await client.fetchReleases();
      final discovery = await OfflineLibraryUpdateDiscovery(
        client: client,
        supportedDbSchemaVersion: kSupportedDbSchemaVersion,
      ).discover(allowPrerelease: false);
      final route = ReadableSchemaRoute.limit(
        discovery: discovery,
        releases: kept,
        allowPrerelease: false,
        readableSchema: 6,
      );
      final plan = const OfflineLibraryUpdatePlanner().plan(
        localVersion: 40,
        hasLocalVersionMeta: true,
        latestVersion: discovery.latestVersion,
        edges: route.edges,
        latestFullDbAsset: route.latestFullDbAsset,
        latestFullDbVersion: route.latestFullDbVersion,
        fullDbReleaseTag: route.fullDbReleaseTag,
      );
      expect(plan.kind, LibraryUpdatePlanKind.delta);
      expect(plan.deltaSteps.map((s) => (s.fromVersion, s.toVersion)), [
        (40, 42),
      ]);
    },
  );
  test('cancellation stops before additional manifest reads', () async {
    final source = _Source(history);
    final client = MirrorReleasesClient(
      source,
      fromVersion: null,
      allowPrerelease: false,
      isCancelled: () => true,
    );
    await expectLater(
      client.fetchReleases(),
      throwsA(isA<PatchDownloadCancelled>()),
    );
    expect(source.reads, isEmpty);
  });
}
