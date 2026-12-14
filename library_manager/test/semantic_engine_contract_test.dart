import 'dart:convert';
import 'dart:io';

import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

void main() {
  const version = 30;
  late Directory temp;
  late String mirror;
  late FakeVectorsGithub github;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('semantic-contract-test-');
    mirror = p.join(temp.path, 'mirror');
    github = FakeVectorsGithub();
  });

  tearDown(() async {
    github.client.close();
    await temp.delete(recursive: true);
  });

  SemanticSearchAssets assets({FakeVectorsGithub? from}) =>
      SemanticSearchAssets(httpClient: (from ?? github).client);

  Future<void> sync({SemanticSearchAssets? using}) async {
    final subject = using ?? assets();
    try {
      await subject.sync(mirrorDir: mirror, libraryTag: libraryTagOf(version));
    } finally {
      if (using == null) subject.dispose();
    }
  }

  Future<({bool pending, SemanticEngineIncompatibleException? why})>
  peek() async {
    final subject = assets();
    try {
      final pending = await subject.peekPending(
        mirrorDir: mirror,
        libraryTag: libraryTagOf(version),
      );
      return (pending: pending, why: subject.peekedIncompatibility);
    } finally {
      subject.dispose();
    }
  }

  bool semanticJsonExists() =>
      Directory(mirror).existsSync() &&
      Directory(mirror).listSync().any((e) => e.path.endsWith('semantic.json'));

  for (final line in [1, 5]) {
    test('a fresh peek rejects text $line from metadata before offering a '
        'download', () async {
      github.base(version, lineTextVersion: line);

      final result = await peek();

      expect(result.pending, isFalse);
      expect(result.why?.lineTextVersion, line);
      expect(github.downloads, [baseManifestName(version)]);
    });
  }

  group('a release the engine cannot read', () {
    test(
      'is refused from its manifest, before any asset is downloaded',
      () async {
        github.base(version, lineTextVersion: 1);

        await expectLater(
          sync(),
          throwsA(
            isA<SemanticEngineIncompatibleException>()
                .having((e) => e.lineTextVersion, 'line_text_version', 1)
                .having((e) => e.toolIsOlder, 'toolIsOlder', isFalse),
          ),
        );

        expect(github.downloads, [baseManifestName(version)]);
        expect(
          github.downloads,
          isNot(contains(fixtureModel.bytes.keys.first)),
          reason: 'no model file is fetched either',
        );
        expect(semanticJsonExists(), isFalse);
      },
    );

    test('built for a newer engine says the tool is the old side', () async {
      github.base(version, lineTextVersion: 5);

      await expectLater(
        sync(),
        throwsA(
          isA<SemanticEngineIncompatibleException>().having(
            (e) => e.toolIsOlder,
            'toolIsOlder',
            isTrue,
          ),
        ),
      );
      expect(github.downloads, [baseManifestName(version)]);
    });

    test('the contract the engine reads is accepted whole', () async {
      github.base(version);

      await sync();

      expect(github.downloads, contains(baseSegmentName(version)));
    });

    test('is not offered again by the light check once it was found', () async {
      github.base(version, lineTextVersion: 1);
      expect((await peek()).pending, isFalse);

      final again = await peek();
      expect(again.pending, isFalse);
      expect(again.why?.lineTextVersion, 1);
      expect(github.downloads, [baseManifestName(version)]);
    });

    test('a republished release is judged again', () async {
      github.base(version, lineTextVersion: 1);
      await expectLater(
        sync(),
        throwsA(isA<SemanticEngineIncompatibleException>()),
      );

      final fixed = FakeVectorsGithub()..base(version);
      final subject = assets(from: fixed);
      addTearDown(subject.dispose);
      expect(
        await subject.peekPending(
          mirrorDir: mirror,
          libraryTag: libraryTagOf(version),
        ),
        isTrue,
      );
      await sync(using: subject);
      expect(fixed.downloads, contains(baseSegmentName(version)));
    });
  });

  group('other shapes of an unreadable release', () {
    test('a manifest without identity.text reads as version 0', () async {
      github.base(version, emptyText: true);

      await expectLater(
        sync(),
        throwsA(
          isA<SemanticEngineIncompatibleException>()
              .having((e) => e.lineTextVersion, 'line_text_version', 0)
              .having((e) => e.toolIsOlder, 'toolIsOlder', isFalse),
        ),
      );
      expect(github.downloads, [baseManifestName(version)]);
    });

    test('a key_version alone is enough to refuse', () async {
      github.base(version, keyVersion: 2);

      await expectLater(
        sync(),
        throwsA(
          isA<SemanticEngineIncompatibleException>()
              .having((e) => e.keyVersion, 'key_version', 2)
              .having((e) => e.toolIsOlder, 'toolIsOlder', isTrue),
        ),
      );
      expect(github.downloads, [baseManifestName(version)]);
    });

    test('the hint lapses when the engine contract it was written under '
        'changes', () async {
      github.base(version, lineTextVersion: 1);
      await expectLater(
        sync(),
        throwsA(isA<SemanticEngineIncompatibleException>()),
      );
      expect((await peek()).pending, isFalse);

      final hint = File(
        p.join(mirror, SemanticSearchAssets.incompatibleFileName),
      );
      final record = jsonDecode(await hint.readAsString()) as Map;
      (record['engine'] as Map)['lineTextVersion'] = 3;
      await hint.writeAsString(jsonEncode(record));

      final checkedAgain = await peek();
      expect(checkedAgain.pending, isFalse);
      expect(checkedAgain.why?.lineTextVersion, 1);
      expect(github.downloads, [
        baseManifestName(version),
        baseManifestName(version),
      ]);
    });

    test(
      'a hint recorded for another release does not hide this one',
      () async {
        github.base(version, lineTextVersion: 1);
        await expectLater(
          sync(),
          throwsA(isA<SemanticEngineIncompatibleException>()),
        );
        final hint = File(
          p.join(mirror, SemanticSearchAssets.incompatibleFileName),
        );
        final record = jsonDecode(await hint.readAsString()) as Map;
        final releases = record['releases'] as Map;
        releases['vectors-other-${libraryTagOf(version)}'] =
            releases.values.first;
        releases.remove(
          releases.keys.firstWhere((key) => !(key as String).contains('other')),
        );
        await hint.writeAsString(jsonEncode(record));

        final result = await peek();

        expect(result.pending, isFalse);
        expect(github.downloads, [
          baseManifestName(version),
          baseManifestName(version),
        ], reason: 'the manifest is read again: the hint named another tag');
      },
    );
  });

  test('the text contract is the one the pinned engine declares', () {
    final config =
        jsonDecode(File('.dart_tool/package_config.json').readAsStringSync())
            as Map;
    final engine = (config['packages'] as List).cast<Map>().firstWhere(
      (package) => package['name'] == 'otzaria_search_engine',
    );
    final root = Uri.parse(
      engine['rootUri'] as String,
    ).resolve('').toFilePath();
    final source = File(p.join(root, 'rust', 'src', 'api', 'search_engine.rs'));
    if (!source.existsSync()) {
      markTestSkipped('the engine source is not in the package cache');
      return;
    }
    final declared = RegExp(
      r'const LINE_TEXT_VERSION: u32 = (\d+);',
    ).firstMatch(source.readAsStringSync());
    expect(
      int.parse(declared!.group(1)!),
      kSemanticEngineText.lineTextVersion,
      reason: 'bump otzaria_search_engine or kSemanticEngineText together',
    );
  });
}
