import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:library_manager/src/services/personal_releases_client.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart';

const _mb = 1 << 20;

LibraryRelease _release(
  int version,
  Map<String, int> patches, {
  bool full = false,
  bool prerelease = false,
}) => LibraryRelease(
  tag: 'v$version-2026',
  isPrerelease: prerelease,
  isDraft: false,
  publishedAt: null,
  assets: [
    if (full)
      const ReleaseAsset(
        name: 'seforim-schema7.db.zst',
        downloadUrl: 'x',
        size: 2000 * _mb,
      ),
    for (final e in patches.entries) ...[
      ReleaseAsset(
        name: 'patch-${e.key}.db.zst',
        downloadUrl: 'x',
        size: e.value,
      ),
      ReleaseAsset(
        name: 'patch-${e.key}.db.zst.manifest.json',
        downloadUrl: 'x',
        size: 500,
      ),
    ],
  ],
);

class _FixedSource extends GithubLibraryReleaseClient {
  _FixedSource(this._releases) : super(httpClient: http.Client());

  final List<LibraryRelease> _releases;

  @override
  Future<List<LibraryRelease>> fetchReleases() async => _releases;
}

Set<String> _edges(List<LibraryRelease> releases) => {
  for (final r in releases)
    for (final a in r.assets)
      if (a.isDeltaManifest)
        a.name.replaceAll('patch-', '').replaceAll('.db.zst.manifest.json', ''),
};

void main() {
  // בכל גרסה צעד מהקודמת ועוד קפיצות, כמו ב-SeforimLibrary.
  final releases = [
    _release(42, {
      'v38-v42': 323 * _mb,
      'v40-v42': 264 * _mb,
      'v41-v42': 252 * _mb,
      'v26-v42': 346,
    }, full: true),
    _release(41, {'v37-v41': 120 * _mb, 'v40-v41': 15 * _mb}, full: true),
    _release(40, {'v36-v40': 206 * _mb, 'v39-v40': 5 * _mb}, full: true),
    _release(39, {'v38-v39': 66 * _mb}, full: true),
    _release(38, {'v37-v38': 218 * _mb}, full: true),
    _release(37, {'v36-v37': 92 * _mb}, full: true),
  ];

  test('jumps covered by single steps are dropped, steps stay', () {
    final edges = _edges(withoutJumpPatches(releases, allowPrerelease: false));
    expect(edges, containsAll(['v41-v42', 'v40-v41', 'v39-v40', 'v38-v39']));
    expect(edges, isNot(contains('v38-v42')));
    expect(edges, isNot(contains('v40-v42')));
  });

  test(
    'size boundaries: marker under 1KB, step from 64KB, between is unclear',
    () {
      List<LibraryRelease> shape(int other) => [
        _release(42, {
          'v40-v42': 264 * _mb,
          'v41-v42': 252 * _mb,
          'v26-v42': other,
        }, full: true),
        _release(41, {'v40-v41': 15 * _mb}, full: true),
      ];
      bool jumpDropped(int other) => !_edges(
        withoutJumpPatches(shape(other), allowPrerelease: false),
      ).contains('v40-v42');

      expect(jumpDropped(1023), isTrue);
      expect(jumpDropped(1024), isFalse);
      expect(jumpDropped(64 * 1024 - 1), isFalse);
    },
  );

  test('an asset name with an overflowing version is ignored', () {
    final odd = [
      _release(42, {
        'v99999999999999999999-v1': 5 * _mb,
        'v40-v42': 264 * _mb,
        'v41-v42': 252 * _mb,
      }, full: true),
      _release(41, {'v40-v41': 15 * _mb}, full: true),
    ];
    expect(
      _edges(withoutJumpPatches(odd, allowPrerelease: false)),
      contains('v41-v42'),
    );
    expect(() => withoutPatchesBelow(odd, 40), returnsNormally);
  });

  test('a step of exactly 64KB counts as a step', () {
    List<LibraryRelease> shape(int step) => [
      _release(42, {'v40-v42': 264 * _mb, 'v41-v42': step}, full: true),
      _release(41, {'v40-v41': 15 * _mb}),
    ];
    bool jumpDropped(int step) => !_edges(
      withoutJumpPatches(shape(step), allowPrerelease: false),
    ).contains('v40-v42');

    expect(jumpDropped(64 * 1024), isTrue);
    expect(jumpDropped(64 * 1024 - 1), isFalse);
  });

  test('a marker stays and never takes part as a step', () {
    final withMarker = [
      _release(42, {
        'v40-v42': 264 * _mb,
        'v41-v42': 252 * _mb,
        'v39-v42': 346,
      }, full: true),
      _release(41, {'v40-v41': 15 * _mb}, full: true),
    ];
    final edges = _edges(
      withoutJumpPatches(withMarker, allowPrerelease: false),
    );
    expect(edges, contains('v39-v42'));
    expect(edges, containsAll(['v41-v42', 'v40-v41']));
  });

  test('the client filters jumps unless dropJumps is off', () async {
    Future<Set<String>> through({required bool dropJumps}) async => _edges(
      await MirrorReleasesClient(
        _FixedSource(releases),
        fromVersion: null,
        allowPrerelease: false,
        dropJumps: dropJumps,
      ).fetchReleases(),
    );

    expect(await through(dropJumps: true), isNot(contains('v40-v42')));
    expect(await through(dropJumps: false), contains('v40-v42'));
  });

  test('an edge of unclear size in the window disables the filter', () {
    final unclear = [
      _release(42, {
        'v40-v42': 264 * _mb,
        'v41-v42': 252 * _mb,
        'v26-v42': 20 * 1024,
      }, full: true),
      _release(41, {'v40-v41': 15 * _mb}, full: true),
    ];
    expect(
      _edges(withoutJumpPatches(unclear, allowPrerelease: false)),
      contains('v40-v42'),
    );
  });

  test('a cheap jump whose chain loses to the full DB stays', () {
    final costly = [
      _release(8, {'v6-v8': 30 * _mb, 'v7-v8': 600 * _mb}, full: true),
      _release(7, {'v6-v7': 20 * _mb}, full: true),
    ];
    expect(
      _edges(withoutJumpPatches(costly, allowPrerelease: false)),
      contains('v6-v8'),
    );
  });

  test('a jump that only survives the exporter pruning stays', () {
    final pruned = [
      _release(6, {'v2-v6': 6 * _mb, 'v5-v6': 9 * _mb}, full: true),
      _release(5, {'v4-v5': 10 * _mb, 'v3-v5': 793 * _mb}),
      _release(4, {'v3-v4': 137 * _mb, 'v1-v4': 8 * _mb}),
      _release(3, {'v2-v3': 237 * _mb}),
      _release(2, {'v1-v2': 263 * _mb}),
    ];
    expect(
      _edges(withoutJumpPatches(pruned, allowPrerelease: false)),
      contains('v1-v4'),
    );
  });

  test('readable-schema exports keep their jumps', () {
    final edges = _edges(
      mirrorReleases(
        releases,
        fromVersion: null,
        allowPrerelease: false,
        dropJumps: false,
      ),
    );
    expect(edges, contains('v40-v42'));
  });

  test('a split step is not trusted as a step', () {
    final split = [
      LibraryRelease(
        tag: 'v42-2026',
        isPrerelease: false,
        isDraft: false,
        publishedAt: null,
        assets: [
          const ReleaseAsset(
            name: 'seforim-schema7.db.zst',
            downloadUrl: 'x',
            size: 2000 * _mb,
          ),
          for (final name in [
            'patch-v40-v42.db.zst',
            'patch-v40-v42.db.zst.manifest.json',
            'patch-v41-v42.db.zst.part000',
            'patch-v41-v42.db.zst.manifest.json',
          ])
            ReleaseAsset(name: name, downloadUrl: 'x', size: 100 * _mb),
        ],
      ),
      _release(41, {'v40-v41': 15 * _mb}, full: true),
    ];
    expect(
      _edges(withoutJumpPatches(split, allowPrerelease: false)),
      contains('v40-v42'),
    );
  });

  test('a jump with a missing step stays', () {
    final gap = [
      _release(42, {'v40-v42': 264 * _mb, 'v41-v42': 252 * _mb}, full: true),
      _release(40, {'v39-v40': 5 * _mb}, full: true),
    ];
    final edges = _edges(withoutJumpPatches(gap, allowPrerelease: false));
    expect(edges, contains('v40-v42'));
  });

  test('a barrier marker is neither a jump to drop nor a step', () {
    final edges = _edges(withoutJumpPatches(releases, allowPrerelease: false));
    expect(edges, contains('v26-v42'));
    final barrierStep = [
      _release(42, {'v40-v42': 264 * _mb, 'v41-v42': 346}, full: true),
      _release(41, {'v40-v41': 15 * _mb}, full: true),
    ];
    expect(
      _edges(withoutJumpPatches(barrierStep, allowPrerelease: false)),
      contains('v40-v42'),
    );
  });

  test('a step outside the history window does not justify a drop', () {
    final edges = _edges(
      withoutJumpPatches(releases, allowPrerelease: false, historyDepth: 3),
    );
    // 40→41 ו-41→42 בחלון, 38→39 מחוצה לו.
    expect(edges, isNot(contains('v40-v42')));
    expect(edges, contains('v38-v42'));
  });

  test('a prerelease step does not justify dropping a stable jump', () {
    final mixed = [
      _release(42, {'v40-v42': 264 * _mb}, full: true),
      _release(42, {'v41-v42': 252 * _mb}, prerelease: true),
      _release(41, {'v40-v41': 15 * _mb}, full: true),
    ];
    expect(
      _edges(withoutJumpPatches(mixed, allowPrerelease: false)),
      contains('v40-v42'),
    );
  });

  test('personal mode drops arcs below the version and keeps its jumps', () {
    final edges = _edges(
      mirrorReleases(releases, fromVersion: 40, allowPrerelease: false),
    );
    expect(edges, containsAll(['v41-v42', 'v40-v41', 'v40-v42']));
    expect(edges, isNot(contains('v39-v40')));
    expect(edges, isNot(contains('v38-v42')));
  });

  test('regular mode drops the same jump personal mode keeps', () {
    final edges = _edges(
      mirrorReleases(releases, fromVersion: null, allowPrerelease: false),
    );
    expect(edges, isNot(contains('v40-v42')));
  });

  test('full DBs and release list are kept untouched', () {
    final out = withoutJumpPatches(releases, allowPrerelease: false);
    expect(out.map((r) => r.tag), releases.map((r) => r.tag));
    for (final r in out) {
      expect(r.assets.where((a) => a.isFullDbArchive), hasLength(1));
    }
  });
}
