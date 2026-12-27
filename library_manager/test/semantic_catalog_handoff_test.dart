import 'dart:convert';
import 'dart:io';

import 'package:library_manager/src/services/atomic_file.dart' as atomic;
import 'package:library_manager/src/services/semantic_catalog_handoff.dart';
import 'package:library_manager/src/services/semantic_catalog_store.dart';
import 'package:library_manager/src/services/semantic_model_catalog.dart';
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

void main() {
  const version = 30;
  late Directory temp;
  late String mirror;
  late String db;
  late FakeVectorsGithub github;
  File cache() => File(p.join(p.dirname(db), SemanticCatalogStore.fileName));

  SemanticSearchAssets assets({FakeVectorsEngine? engine}) {
    final result = SemanticSearchAssets(
      httpClient: github.client,
      freeBytesFor: (_) => null,
      removableProbe: (_) => false,
      writeProbe: (_) async => 1e9,
      engineFactory: engine == null ? null : (_) async => engine,
    );
    addTearDown(result.dispose);
    return result;
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('catalog-handoff-');
    mirror = p.join(temp.path, 'mirror');
    db = p.join(temp.path, 'Otzaria', 'books', 'seforim.db');
    github = FakeVectorsGithub()..base(version);
    await assets().sync(mirrorDir: mirror, libraryTag: libraryTagOf(version));
  });

  tearDown(() async {
    github.client.close();
    await temp.delete(recursive: true);
  });

  test(
    'offline install publishes the app catalogue before vector activation',
    () async {
      final engine = FakeVectorsEngine(
        onInstall: (_) {
          expect(
            cache().existsSync(),
            isTrue,
            reason: 'Otzaria must recognize the new family even after a crash',
          );
          final state = jsonDecode(cache().readAsStringSync()) as Map;
          expect(state['migrationRevision'], isA<int>());
          final catalog = jsonDecode(state['catalogue'] as String) as Map;
          expect(catalog['recommended'], fixtureModel.id);
          expect((state['history'] as List).single, fixtureModel.profile());
        },
      );
      github.apiTags.clear();
      github.downloads.clear();
      final requests = github.catalogRequests;
      await assets(
        engine: engine,
      ).install(mirrorDir: mirror, dbPath: db, libraryVersion: version);
      expect(engine.installs, hasLength(1));
      expect(github.catalogRequests, requests);
      expect(github.apiTags, isEmpty);
      expect(github.downloads, isEmpty);
    },
  );

  test(
    'matching model and vectors without an app catalogue need repair',
    () async {
      await installModels(p.dirname(db));
      if (await cache().exists()) await cache().delete();
      await writeInstalledSet(
        p.join(temp.path, 'Otzaria', 'vectors'),
        version: version,
      );
      final status = await assets().assess(
        mirrorDir: mirror,
        dbPath: db,
        libraryVersion: version,
      );
      expect(status.state, SmartSearchState.readyOnDrive);
      expect(status.missing, contains(SmartSearchPart.model));
    },
  );

  test('a model known from its previous address needs no repair', () async {
    final archived = FixtureModel('a', '-windows-', 'otzaria-semantic-search');
    await installModels(p.dirname(db), model: archived);
    await writeInstalledSet(
      p.join(temp.path, 'Otzaria', 'vectors'),
      version: version,
    );
    final status = await assets().assess(
      mirrorDir: mirror,
      dbPath: db,
      libraryVersion: version,
    );
    expect(status.missing, isEmpty);

    final moved = SemanticModelCatalog.parse(
      fixtureModel.catalogJson(revision: 2),
    );
    await SemanticCatalogHandoff(db).prepare(moved);
    final stored = jsonDecode(cache().readAsStringSync()) as Map;
    expect((stored['history'] as List).single, fixtureModel.profile());
  });

  test('a newer keyed catalogue beside the library is not replaced', () async {
    await SemanticCatalogStore(p.dirname(db)).commit(
      SemanticModelCatalog.parse(
        FixtureModel('k', '-keyed-').catalogJson(revision: 3),
      ),
    );
    final before = cache().readAsStringSync();

    await expectLater(
      SemanticCatalogHandoff(db).prepare(
        SemanticModelCatalog.parse(fixtureModel.catalogJson(revision: 2)),
      ),
      throwsFormatException,
    );

    expect(cache().readAsStringSync(), before);
  });

  test('an unwritable app catalogue prevents vector activation', () async {
    final previous = atomic.atomicTempPathFor;
    addTearDown(() => atomic.atomicTempPathFor = previous);
    atomic.atomicTempPathFor = (path) => path == cache().path
        ? p.join(temp.path, 'missing', 'cache.tmp')
        : previous(path);
    final engine = FakeVectorsEngine();
    await expectLater(
      assets(
        engine: engine,
      ).install(mirrorDir: mirror, dbPath: db, libraryVersion: version),
      throwsA(isA<FileSystemException>()),
    );
    expect(engine.installs, isEmpty);
  });

  test(
    'new recommendations retain descriptors of the previous live family',
    () async {
      final handoff = SemanticCatalogHandoff(db);
      final first = SemanticModelCatalog.parse(fixtureModel.catalogJson());
      await handoff.prepare(first);
      final previous = jsonDecode(cache().readAsStringSync()) as Map;
      previous['migrationRevision'] = 1;
      cache().writeAsStringSync(jsonEncode(previous));
      final second = SemanticModelCatalog.parse(
        FixtureModel('b').catalogJson(revision: 2),
      );
      await handoff.prepare(second);
      final stored = jsonDecode(cache().readAsStringSync()) as Map;
      expect(stored['migrationRevision'], 1);
      expect((stored['history'] as List).map((raw) => (raw as Map)['id']), [
        fixtureModel.id,
        'fake-b',
      ]);
      expect(handoff.isReady(first), isTrue);
      expect(handoff.isReady(second), isTrue);
    },
  );

  test(
    'a stale drive cannot replace a newer app catalogue or live vectors',
    () async {
      final handoff = SemanticCatalogHandoff(db);
      await handoff.prepare(
        SemanticModelCatalog.parse(FixtureModel('b').catalogJson(revision: 2)),
      );
      final before = cache().readAsStringSync();
      final engine = FakeVectorsEngine();
      await expectLater(
        assets(
          engine: engine,
        ).install(mirrorDir: mirror, dbPath: db, libraryVersion: version),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            AppL10n.strings.libraryDomain.semanticStatusDriveNotMatching,
          ),
        ),
      );
      expect(engine.installs, isEmpty);
      expect(cache().readAsStringSync(), before);
    },
  );
}
