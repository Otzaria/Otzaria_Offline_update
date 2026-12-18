import 'dart:io';

import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show DownloadScheduler;
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

/// With only the vectors behind: does Otzaria's own update accept the set.
void main() {
  const version = 30;
  late Directory temp;
  late String mirror;
  late String dbPath;
  late String vectors;
  late FakeVectorsGithub github;

  SemanticSearchAssets assets() {
    final created = SemanticSearchAssets(
      httpClient: github.client,
      scheduler: DownloadScheduler(maxConcurrent: 2),
      freeBytesFor: (_) => null,
      removableProbe: (_) => false,
      writeProbe: (_) async => 1e9,
    );
    addTearDown(created.dispose);
    return created;
  }

  Future<SmartSearchStatus> assess({bool preferencesReady = true}) =>
      assets().assess(
        mirrorDir: mirror,
        dbPath: dbPath,
        libraryVersion: version,
        preferencesReady: preferencesReady,
      );

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('semantic-otzaria-update-');
    mirror = p.join(temp.path, 'mirror');
    dbPath = p.join(temp.path, 'Otzaria', 'books', 'seforim.db');
    vectors = p.join(temp.path, 'Otzaria', 'vectors');
    github = FakeVectorsGithub()..base(version);
    await assets().sync(mirrorDir: mirror, libraryTag: libraryTagOf(version));
    await installModels(p.dirname(dbPath));
  });

  tearDown(() {
    try {
      temp.deleteSync(recursive: true);
    } on FileSystemException {
      // A handle left open by the test; the OS temp cleanup gets it.
    }
  });

  test('an older installed set of the drive\'s family is Otzaria\'s', () async {
    await writeInstalledSet(vectors, version: 29);
    final status = await assess();
    expect(status.state, SmartSearchState.readyOnDrive);
    expect(status.missing, {SmartSearchPart.vectors});
    expect(status.otzariaCanUpdate, isTrue);
    expect(
      status.copyWith(reason: SmartSearchReason.partsMissing).otzariaCanUpdate,
      isTrue,
    );
  });

  test('an installed set that is current has nothing to update', () async {
    await writeInstalledSet(vectors, version: version);
    final status = await assess();
    expect(status.state, SmartSearchState.installedVerified);
    expect(status.otzariaCanUpdate, isFalse);
  });

  test('a first install stays the launcher\'s', () async {
    final status = await assess();
    expect(status.missing, contains(SmartSearchPart.vectors));
    expect(status.otzariaCanUpdate, isFalse);
  });

  test('a set of another model family is not updated by Otzaria', () async {
    await writeInstalledSet(vectors, version: 29, familyId: 'other/model');
    expect((await assess()).otzariaCanUpdate, isFalse);
  });

  test('a set that is not of the windowed shape is not updated', () async {
    await writeInstalledSet(vectors, version: 29, windows: false);
    expect((await assess()).otzariaCanUpdate, isFalse);
  });

  test('anything else missing beside the vectors is the launcher\'s', () async {
    await writeInstalledSet(vectors, version: 29);
    final status = await assess(preferencesReady: false);
    expect(status.missing, containsAll({SmartSearchPart.vectors}));
    expect(status.missing.length, greaterThan(1));
    expect(status.otzariaCanUpdate, isFalse);
  });
}
