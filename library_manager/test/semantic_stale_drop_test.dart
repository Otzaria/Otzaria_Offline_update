import 'dart:io';

import 'package:library_manager/src/services/semantic_catalog_store.dart';
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show DownloadScheduler;
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

void main() {
  late Directory temp;
  late String mirror;
  late FakeVectorsGithub github;

  Future<void> sync(int version) {
    final assets = SemanticSearchAssets(
      httpClient: github.client,
      scheduler: DownloadScheduler(maxConcurrent: 2),
      freeBytesFor: (_) => null,
      removableProbe: (_) => false,
      writeProbe: (_) async => 1e9,
    );
    addTearDown(assets.dispose);
    return assets.sync(mirrorDir: mirror, libraryTag: libraryTagOf(version));
  }

  Directory generation(int version) =>
      Directory(p.join(mirror, libraryTagOf(version)));

  // Lock files outlive their generation on purpose.
  List<String> dataOf(int version) => [
    for (final entry in generation(version).listSync(recursive: true))
      if (entry is File && p.extension(entry.path) != '.lock') entry.path,
  ];

  File semanticJson() =>
      File(p.join(mirror, SemanticSearchAssets.manifestFileName));

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('semantic-stale-drop-');
    mirror = p.join(temp.path, 'mirror');
    github = FakeVectorsGithub()..base(29);
    await sync(29);
  });

  tearDown(() {
    try {
      temp.deleteSync(recursive: true);
    } on FileSystemException {
      // A handle left open by the test; the OS temp cleanup gets it.
    }
  });

  test('none published drops the data of an older library', () async {
    github = FakeVectorsGithub();

    await expectLater(sync(30), throwsA(isA<SemanticNotPublishedException>()));

    expect(dataOf(29), isEmpty);
    expect(semanticJson().existsSync(), isFalse);
    expect(SemanticCatalogStore(mirror).mirrorManifest, isNull);
  });

  test('an HTTP error keeps the data of an older library', () async {
    github = FakeVectorsGithub()
      ..failingTags.add('${fixtureModel.prefix}${libraryTagOf(30)}');

    await expectLater(sync(30), throwsA(anything));

    expect(dataOf(29), isNotEmpty);
    expect(semanticJson().existsSync(), isTrue);
    expect(SemanticCatalogStore(mirror).mirrorManifest, isNotNull);
  });

  test('none published keeps the data of the same library', () async {
    github = FakeVectorsGithub();

    await expectLater(sync(29), throwsA(isA<SemanticNotPublishedException>()));

    expect(dataOf(29), isNotEmpty);
    expect(SemanticCatalogStore(mirror).mirrorManifest, isNotNull);
  });
}
