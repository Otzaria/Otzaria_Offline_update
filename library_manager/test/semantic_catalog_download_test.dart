import 'dart:convert';
import 'dart:io';

import 'package:library_manager/src/services/atomic_file.dart' as atomic;
import 'package:library_manager/src/services/semantic_catalog_store.dart';
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show DownloadScheduler;
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

void main() {
  const version = 30;
  late Directory temp;
  late String mirror;
  late String dbPath;
  late FakeVectorsGithub github;

  SemanticSearchAssets assets({FakeVectorsEngine? engine}) {
    final created = SemanticSearchAssets(
      httpClient: github.client,
      scheduler: DownloadScheduler(maxConcurrent: 2),
      freeBytesFor: (_) => null,
      removableProbe: (_) => false,
      writeProbe: (_) async => 1e9,
      engineFactory: engine == null ? null : (_) async => engine,
    );
    addTearDown(created.dispose);
    return created;
  }

  Future<void> sync([SemanticSearchAssets? with_]) => (with_ ?? assets()).sync(
    mirrorDir: mirror,
    libraryTag: libraryTagOf(version),
  );

  File semanticJson() =>
      File(p.join(mirror, SemanticSearchAssets.manifestFileName));

  Map<String, dynamic> readSemanticJson() =>
      jsonDecode(semanticJson().readAsStringSync()) as Map<String, dynamic>;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('semantic-catalog-download-');
    mirror = p.join(temp.path, 'mirror');
    dbPath = p.join(temp.path, 'Otzaria', 'books', 'seforim.db');
    github = FakeVectorsGithub()..base(version);
  });

  tearDown(() {
    try {
      temp.deleteSync(recursive: true);
    } on FileSystemException {
      // A handle left open by the test; the OS temp cleanup gets it.
    }
  });

  group('a valid catalogue drives the download', () {
    test(
      'refreshes the catalogue, then mirrors its model and vectors',
      () async {
        await sync();

        expect(github.catalogRequests, 1);
        final stored = SemanticCatalogStore(mirror).load()!;
        expect(stored.preferred!.id, fixtureModel.id);
        final modelDir = p.join(
          mirror,
          libraryTagOf(version),
          fixtureModel.folder,
        );
        for (final entry in fixtureModel.bytes.entries) {
          expect(
            File(p.join(modelDir, entry.key)).readAsBytesSync(),
            entry.value,
            reason: entry.key,
          );
        }
        final plan = readSemanticJson();
        expect(plan['libraryVersion'], version);
        expect(plan['releasePrefix'], fixtureModel.prefix);
        expect(github.apiTags, [
          '${fixtureModel.prefix}${libraryTagOf(version)}',
        ], reason: 'only the catalogue profile\'s tag is asked for');
      },
    );

    test(
      'a model with a recommended profile of another id is followed',
      () async {
        final other = FixtureModel('b');
        github = FakeVectorsGithub(model: other)..base(version);

        await sync();

        expect(
          Directory(
            p.join(mirror, libraryTagOf(version), other.folder),
          ).existsSync(),
          isTrue,
        );
        expect(github.downloads, contains('model.onnx'));
        expect(readSemanticJson()['releasePrefix'], other.prefix);
      },
    );

    test(
      'a catalogue recommending nothing skips smart search quietly',
      () async {
        github.catalogBody = fixtureModel.catalogJson(recommend: false);

        await sync();

        expect(semanticJson().existsSync(), isFalse);
        expect(github.apiTags, isEmpty);
        expect(github.downloads, isEmpty);
        expect(
          await assets().peekPending(
            mirrorDir: mirror,
            libraryTag: libraryTagOf(version),
          ),
          isFalse,
        );
      },
    );
  });

  group('verification', () {
    test('a model file whose hash differs is rejected', () async {
      github.corruptedModelFiles.add('model.onnx');

      await expectLater(sync(), throwsA(anything));

      expect(semanticJson().existsSync(), isFalse);
    });

    test('vectors the catalogue profile does not name are rejected', () async {
      github.base(version, familyId: 'otzaria/Other-Family');

      await expectLater(sync(), throwsA(isA<FormatException>()));

      expect(semanticJson().existsSync(), isFalse);
    });

    test('an engine-incompatible vectors release is reported', () async {
      github.base(version, lineTextVersion: 3);

      await expectLater(
        sync(),
        throwsA(isA<SemanticEngineIncompatibleException>()),
      );

      expect(semanticJson().existsSync(), isFalse);
    });

    test('no vectors release for the library tag is "not published"', () async {
      github = FakeVectorsGithub();

      await expectLater(sync(), throwsA(isA<SemanticNotPublishedException>()));
    });
  });

  group('the stored catalogue is never made worse', () {
    test('an older revision keeps the stored model and state', () async {
      github.catalogBody = fixtureModel.catalogJson(revision: 5);
      await sync();
      final before = semanticJson().readAsStringSync();
      final other = FixtureModel('b');
      github.catalogBody = other.catalogJson(revision: 3);
      github.downloads.clear();

      await sync();

      final stored = SemanticCatalogStore(mirror).load()!;
      expect(stored.revision, 5);
      expect(stored.preferred!.id, fixtureModel.id);
      expect(semanticJson().readAsStringSync(), before);
      expect(github.downloads, isNot(contains('model.onnx')));
    });

    test('an invalid answer keeps the stored model and state', () async {
      await sync();
      final before = semanticJson().readAsStringSync();
      github.catalogBody = '{"schemaVersion":1';

      await sync();

      expect(SemanticCatalogStore(mirror).load()!.revision, 1);
      expect(semanticJson().readAsStringSync(), before);
    });

    test('a newer revision replaces the stored one', () async {
      await sync();
      github.catalogBody = fixtureModel.catalogJson(revision: 2);

      await sync();

      expect(SemanticCatalogStore(mirror).load()!.revision, 2);
    });

    test('offline: the stored catalogue still serves the sync', () async {
      await sync();
      final before = semanticJson().readAsStringSync();
      github.catalogOffline = true;
      File(
        p.join(mirror, libraryTagOf(version), fixtureModel.folder, 'LICENSE'),
      ).deleteSync();

      await sync();

      expect(SemanticCatalogStore(mirror).load()!.revision, 1);
      expect(semanticJson().readAsStringSync(), before);
      expect(
        File(
          p.join(mirror, libraryTagOf(version), fixtureModel.folder, 'LICENSE'),
        ).existsSync(),
        isTrue,
      );
    });

    test(
      'offline with no stored catalogue offers nothing and writes nothing',
      () async {
        github.catalogOffline = true;

        await sync();

        expect(semanticJson().existsSync(), isFalse);
        expect(Directory(mirror).existsSync(), isFalse);
      },
    );
  });

  group('a newer catalogue is stored only after its sync succeeded', () {
    final other = FixtureModel('b');

    test('a failed sync of the new model keeps the old catalogue', () async {
      await sync();
      github.catalogBody = other.catalogJson(revision: 2);

      await expectLater(sync(), throwsA(isA<SemanticNotPublishedException>()));

      expect(SemanticCatalogStore(mirror).load()!.revision, 1);
      final status = await assets().assess(
        mirrorDir: mirror,
        dbPath: dbPath,
        libraryVersion: version,
      );
      expect(status.state, SmartSearchState.readyOnDrive);
      expect(readSemanticJson()['releasePrefix'], fixtureModel.prefix);
    });

    test('a successful sync stores it with the new set', () async {
      await sync();
      final unknown = File(
        p.join(
          mirror,
          libraryTagOf(version),
          'semantic-catalog-user-data',
          'important.txt',
        ),
      );
      await unknown.create(recursive: true);
      await unknown.writeAsString('keep');
      github
        ..model = other
        ..base(version)
        ..catalogBody = other.catalogJson(revision: 2);

      await sync();

      expect(SemanticCatalogStore(mirror).load()!.revision, 2);
      expect(readSemanticJson()['releasePrefix'], other.prefix);
      expect(await unknown.readAsString(), 'keep');
      expect(
        File(
          p.join(
            mirror,
            libraryTagOf(version),
            fixtureModel.folder,
            'model.onnx',
          ),
        ).existsSync(),
        isFalse,
      );
      expect(
        Directory(mirror)
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.oxv.zst')),
        hasLength(1),
      );
    });

    test('a catalogue recommending nothing is stored once seen', () async {
      await sync();
      github.catalogBody = fixtureModel.catalogJson(
        revision: 2,
        recommend: false,
      );

      await sync();

      final stored = SemanticCatalogStore(mirror).load()!;
      expect(stored.revision, 2);
      expect(stored.preferred, isNull);
    });

    test('a light check does not store it either', () async {
      await sync();
      github.catalogBody = other.catalogJson(revision: 2);

      await assets().peekPending(
        mirrorDir: mirror,
        libraryTag: libraryTagOf(version),
      );

      expect(SemanticCatalogStore(mirror).load()!.revision, 1);
    });

    for (final failure in ['download', 'publication']) {
      test(
        'a failed $failure preserves the previous same-tag model and base',
        () async {
          await sync();
          final previousPlan = semanticJson().readAsStringSync();
          github
            ..model = other
            ..base(version, segmentSize: 501)
            ..catalogBody = other.catalogJson(revision: 2);
          final tempPath = atomic.atomicTempPathFor;
          addTearDown(() => atomic.atomicTempPathFor = tempPath);
          if (failure == 'download') {
            github.corruptedModelFiles.add('model.onnx');
          } else {
            atomic.atomicTempPathFor = (path) =>
                path == SemanticCatalogStore(mirror).path
                ? p.join(temp.path, 'missing', 'catalog.tmp')
                : tempPath(path);
          }
          await expectLater(sync(), throwsA(anything));
          atomic.atomicTempPathFor = tempPath;
          expect(SemanticCatalogStore(mirror).load()!.revision, 1);
          expect(semanticJson().readAsStringSync(), previousPlan);
          final offline = assets(engine: FakeVectorsEngine());
          expect(
            (await offline.assess(
              mirrorDir: mirror,
              dbPath: dbPath,
              libraryVersion: version,
            )).state,
            SmartSearchState.readyOnDrive,
          );
          await offline.install(
            mirrorDir: mirror,
            dbPath: dbPath,
            libraryVersion: version,
          );
        },
      );
    }

    test(
      'an interrupted compatibility index leaves the published model usable',
      () async {
        await sync();
        final previousPlan = semanticJson().readAsStringSync();
        github
          ..model = other
          ..base(version, segmentSize: 501)
          ..catalogBody = other.catalogJson(revision: 2);
        final tempPath = atomic.atomicTempPathFor;
        addTearDown(() => atomic.atomicTempPathFor = tempPath);
        atomic.atomicTempPathFor = (path) => path == semanticJson().path
            ? p.join(temp.path, 'missing', 'index.tmp')
            : tempPath(path);
        await sync();
        atomic.atomicTempPathFor = tempPath;
        expect(semanticJson().readAsStringSync(), previousPlan);
        expect(SemanticCatalogStore(mirror).load()!.revision, 2);
        final engine = FakeVectorsEngine();
        final offline = assets(engine: engine);
        expect(
          (await offline.assess(
            mirrorDir: mirror,
            dbPath: dbPath,
            libraryVersion: version,
          )).state,
          SmartSearchState.readyOnDrive,
        );
        await offline.install(
          mirrorDir: mirror,
          dbPath: dbPath,
          libraryVersion: version,
        );
        expect(engine.installs.single.modelIdentityJson, other.identityJson);
      },
    );

    test(
      'a republished base keeps the old same-family assets until commit',
      () async {
        await sync();
        final previousPlan = semanticJson().readAsStringSync();
        github.base(version, segmentSize: 501);
        final tempPath = atomic.atomicTempPathFor;
        addTearDown(() => atomic.atomicTempPathFor = tempPath);
        atomic.atomicTempPathFor = (path) =>
            path == SemanticCatalogStore(mirror).path
            ? p.join(temp.path, 'missing', 'catalog.tmp')
            : tempPath(path);
        await expectLater(sync(), throwsA(isA<FileSystemException>()));
        atomic.atomicTempPathFor = tempPath;
        expect(semanticJson().readAsStringSync(), previousPlan);
        final offline = assets(engine: FakeVectorsEngine());
        expect(
          (await offline.assess(
            mirrorDir: mirror,
            dbPath: dbPath,
            libraryVersion: version,
          )).state,
          SmartSearchState.readyOnDrive,
        );
        await offline.install(
          mirrorDir: mirror,
          dbPath: dbPath,
          libraryVersion: version,
        );
      },
    );
  });

  group('the catalogue the checks could not use is said so', () {
    SemanticSearchAssets watched(
      List<SemanticCatalogIssue> issues, {
      bool readOnly = false,
    }) {
      final created = SemanticSearchAssets(
        httpClient: github.client,
        scheduler: DownloadScheduler(maxConcurrent: 2),
        freeBytesFor: (_) => null,
        removableProbe: (_) => false,
        writeProbe: (_) async => 1e9,
        mirrorReadOnly: readOnly,
        onCatalogIssue: issues.add,
      );
      addTearDown(created.dispose);
      return created;
    }

    Future<List<SemanticCatalogIssue>> syncWith(
      void Function() arrange, {
      bool readOnly = false,
    }) async {
      arrange();
      final issues = <SemanticCatalogIssue>[];
      await watched(issues, readOnly: readOnly)
          .sync(mirrorDir: mirror, libraryTag: libraryTagOf(version))
          .catchError((_) {});
      return issues;
    }

    test('unreachable, with the stored catalogue still used', () async {
      await sync();
      expect(await syncWith(() => github.catalogOffline = true), [
        SemanticCatalogIssue.unreachable,
      ]);
    });

    test('invalid', () async {
      await sync();
      expect(await syncWith(() => github.catalogBody = '{"schema'), [
        SemanticCatalogIssue.invalid,
      ]);
    });

    test('older than the stored one', () async {
      github.catalogBody = fixtureModel.catalogJson(revision: 5);
      await sync();
      expect(
        await syncWith(
          () => github.catalogBody = fixtureModel.catalogJson(revision: 3),
        ),
        [SemanticCatalogIssue.older],
      );
    });

    test('absent: nothing stored and nothing fetched', () async {
      expect(await syncWith(() => github.catalogOffline = true), [
        SemanticCatalogIssue.unreachable,
        SemanticCatalogIssue.missing,
      ]);
    });

    test('a stored catalogue that no longer parses', () async {
      await Directory(mirror).create(recursive: true);
      File(
        p.join(mirror, SemanticCatalogStore.fileName),
      ).writeAsStringSync('{broken');
      expect(await syncWith(() => github.catalogOffline = true), [
        SemanticCatalogIssue.unreachable,
        SemanticCatalogIssue.storedInvalid,
      ]);
    });

    test('a catalogue that recommends nothing', () async {
      expect(
        await syncWith(
          () => github.catalogBody = fixtureModel.catalogJson(recommend: false),
        ),
        [SemanticCatalogIssue.noRecommendation],
      );
    });

    test('a read-only drive is never asked about a catalogue', () async {
      await storeCatalog(mirror);
      final before = File(
        p.join(mirror, SemanticCatalogStore.fileName),
      ).readAsStringSync();
      github.catalogBody = fixtureModel.catalogJson(revision: 9);

      final issues = await syncWith(() {}, readOnly: true);

      expect(github.catalogRequests, 0);
      expect(issues, isEmpty);
      expect(
        File(p.join(mirror, SemanticCatalogStore.fileName)).readAsStringSync(),
        before,
      );
    });

    test('a read-only drive without a catalogue stays empty', () async {
      final issues = await syncWith(() {}, readOnly: true);

      expect(github.catalogRequests, 0);
      expect(issues, [SemanticCatalogIssue.missing]);
      expect(Directory(mirror).existsSync(), isFalse);
    });
  });

  group('assess tells the catalogue states apart', () {
    Future<SmartSearchStatus> assess() => assets().assess(
      mirrorDir: mirror,
      dbPath: dbPath,
      libraryVersion: version,
    );

    test('no catalogue: a drive download is needed', () async {
      final status = await assess();
      expect(status.state, SmartSearchState.needsDriveDownload);
      expect(status.reason, SmartSearchReason.driveEmpty);
    });

    test('a catalogue that recommends nothing: not in use', () async {
      await storeCatalog(mirror, recommend: false);
      final status = await assess();
      expect(status.state, SmartSearchState.notInUse);
    });

    test('a stored catalogue that is rejected: unverified', () async {
      await Directory(mirror).create(recursive: true);
      File(
        p.join(mirror, SemanticCatalogStore.fileName),
      ).writeAsStringSync('{broken');
      final status = await assess();
      expect(status.state, SmartSearchState.unverified);
      expect(status.reason, SmartSearchReason.checkFailed);
    });
  });

  test('an unreadable semantic.json keeps its cause for the log', () async {
    await storeCatalog(mirror);
    File(p.join(mirror, 'semantic.json')).writeAsStringSync('{broken');
    final status = await assets().assess(
      mirrorDir: mirror,
      dbPath: dbPath,
      libraryVersion: version,
    );
    expect(status.reason, SmartSearchReason.driveUnreadable);
    expect(status.error, isA<FormatException>());
  });

  test('a damaged file asks for a drive check, not another download', () {
    const reason = SmartSearchReason.driveUnreadable;
    final path = p.join('mirror', 'semantic.json');
    final status = SmartSearchStatus(
      state: SmartSearchState.unverified,
      reason: reason,
      error: StorageCorruptException(dir: 'mirror', path: path),
    );
    expect(status.message, contains(path));
    expect(
      status.message,
      isNot(AppL10n.strings.libraryDomain.semanticStatusDriveUnreadable),
    );
    expect(
      const SmartSearchStatus(
        state: SmartSearchState.unverified,
        reason: reason,
      ).message,
      AppL10n.strings.libraryDomain.semanticStatusDriveUnreadable,
    );
  });

  group('records of the earlier generations', () {
    Future<String> writeOldRecords() async {
      final tag = libraryTagOf(version);
      final oldModel = p.join(mirror, tag, 'meivin-round2-onnx');
      await Directory(oldModel).create(recursive: true);
      await File(p.join(oldModel, 'LICENSE')).writeAsString('kept');
      await File(
        p.join(mirror, SemanticSearchAssets.manifestFileName),
      ).writeAsString(
        jsonEncode({
          'generation': 'round2',
          'family': 'legacy',
          'kind': 'base',
          'libraryTag': tag,
          'libraryVersion': version,
          'manifestName': 'otzaria-vectors-legacy-v$version-base.manifest.json',
          'manifestSize': 10,
          'manifestSha256': 'a' * 64,
          'plans': [
            {
              'generation': 'qa491',
              'family': 'windows',
              'kind': 'base',
              'libraryTag': tag,
              'libraryVersion': version,
            },
          ],
        }),
      );
      return oldModel;
    }

    test('are read without throwing and are not a match', () async {
      await writeOldRecords();
      await storeCatalog(mirror);

      final status = await assets().assess(
        mirrorDir: mirror,
        dbPath: dbPath,
        libraryVersion: version,
      );

      expect(status.state, SmartSearchState.driveNotMatching);
      expect(status.reason, SmartSearchReason.driveOtherGeneration);
      expect(await assets().mirroredVersion(mirror), isNull);
    });

    test('are ignored by a sync and their files are not deleted', () async {
      final oldModel = await writeOldRecords();

      await sync();

      expect(File(p.join(oldModel, 'LICENSE')).readAsStringSync(), 'kept');
      expect(readSemanticJson()['releasePrefix'], fixtureModel.prefix);
    });

    test('a per-machine record of an old generation still parses', () {
      final state = SemanticMachineState.fromJson({
        'supportsWindows': true,
        'family': 'windows',
        'libraryVersion': 12,
        'identityDigest': identityA,
        'generation': 'qa491',
        'setGeneration': 'round2',
      });

      expect(state, isNotNull);
      expect(state!.generation, SemanticModelGeneration.qa491);
      expect(SemanticModelGeneration.byId('unknown'), isNull);
    });
  });

  group('install from the drive', () {
    test(
      'hands the engine the catalogue model.json and marks the set',
      () async {
        await sync();
        final engine = FakeVectorsEngine();
        final semantic = assets(engine: engine);

        expect(
          await semantic.pending(
            mirrorDir: mirror,
            dbPath: dbPath,
            libraryVersion: version,
          ),
          isTrue,
        );
        final installed = await semantic.install(
          mirrorDir: mirror,
          dbPath: dbPath,
          libraryVersion: version,
        );

        expect(installed, isTrue);
        expect(
          engine.installs.single.modelIdentityJson,
          fixtureModel.identityJson,
        );
        final vectors = p.join(temp.path, 'Otzaria', 'vectors');
        expect(
          File(
            p.join(vectors, SemanticSearchAssets.windowsIdentityFileName),
          ).readAsStringSync(),
          identityA,
        );
        for (final entry in fixtureModel.bytes.entries) {
          expect(
            File(
              p.join(p.dirname(dbPath), fixtureModel.folder, entry.key),
            ).readAsBytesSync(),
            entry.value,
          );
        }
        final status = await semantic.assess(
          mirrorDir: mirror,
          dbPath: dbPath,
          libraryVersion: version,
        );
        expect(status.state, SmartSearchState.readyOnDrive);
      },
    );

    test(
      'install without a stored catalogue asks for a drive download',
      () async {
        await expectLater(
          assets().install(
            mirrorDir: mirror,
            dbPath: dbPath,
            libraryVersion: version,
          ),
          throwsA(isA<FormatException>()),
        );
      },
    );

    test('a set of the catalogue model is current once installed', () async {
      await sync();
      await installModels(p.dirname(dbPath));
      await writeInstalledSet(
        p.join(temp.path, 'Otzaria', 'vectors'),
        version: version,
        familyId: fixtureModel.familyId,
      );

      final status = await assets().assess(
        mirrorDir: mirror,
        dbPath: dbPath,
        libraryVersion: version,
        preferencesReady: true,
      );

      expect(status.state, SmartSearchState.installedVerified);
    });

    test(
      'the light check offers a download until the drive holds it',
      () async {
        final semantic = assets();
        expect(
          await semantic.peekPending(
            mirrorDir: mirror,
            libraryTag: libraryTagOf(version),
          ),
          isTrue,
        );
        expect(semantic.peekedPendingBytes, greaterThan(0));

        await sync();

        expect(
          await assets().peekPending(
            mirrorDir: mirror,
            libraryTag: libraryTagOf(version),
          ),
          isFalse,
        );
      },
    );
  });
}
