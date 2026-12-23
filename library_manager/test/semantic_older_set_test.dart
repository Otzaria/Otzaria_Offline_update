import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:library_manager/src/services/semantic_catalog_store.dart';
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_search_engine/otzaria_search_engine.dart'
    show SemanticError, SemanticErrorKind;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

void main() {
  late Directory temporary;
  late String mirror;
  late String db;
  late String vectors;
  late FakeVectorsGithub github;
  late FakeVectorsEngine engine;
  var engineOpens = 0;

  SemanticSearchAssets assets({http.Client? client}) {
    final value = SemanticSearchAssets(
      httpClient: client ?? github.client,
      engineFactory: (_) async {
        engineOpens++;
        return engine;
      },
      removableProbe: (_) => false,
    );
    addTearDown(value.dispose);
    return value;
  }

  Future<void> sync(int version) =>
      assets().sync(mirrorDir: mirror, libraryTag: libraryTagOf(version));

  Future<SmartSearchStatus> assess(int version) => assets().assess(
    mirrorDir: mirror,
    dbPath: db,
    libraryVersion: version,
    vectorsRootPath: p.dirname(vectors),
  );

  Future<bool> install(int version) => assets().install(
    mirrorDir: mirror,
    dbPath: db,
    libraryVersion: version,
    vectorsRootPath: p.dirname(vectors),
  );

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('semantic-older-');
    mirror = p.join(temporary.path, 'mirror');
    db = p.join(temporary.path, 'library', 'db', 'seforim.db');
    vectors = p.join(temporary.path, 'library', 'vectors');
    await File(db).create(recursive: true);
    await storeCatalog(mirror);
    github = FakeVectorsGithub();
    engine = FakeVectorsEngine(present: false);
    engineOpens = 0;
  });
  tearDown(() async => temporary.delete(recursive: true));

  test('downloads the newest older set when this version has none', () async {
    github
      ..base(28)
      ..base(29)
      ..base(31);
    final peek = assets();
    expect(
      await peek.peekPending(mirrorDir: mirror, libraryTag: libraryTagOf(30)),
      isTrue,
    );
    expect(peek.peekedNotPublished, isNull);

    await sync(30);

    expect(await assets().mirroredVersion(mirror), 29);
    expect(
      await assets().peekPending(
        mirrorDir: mirror,
        libraryTag: libraryTagOf(30),
      ),
      isFalse,
    );
  });

  test('replaces the older set once this version is published', () async {
    github.base(29);
    await sync(30);
    github.base(30);

    expect(
      await assets().peekPending(
        mirrorDir: mirror,
        libraryTag: libraryTagOf(30),
      ),
      isTrue,
    );
    await sync(30);

    expect(await assets().mirroredVersion(mirror), 30);
  });

  test('finds the newest older version across release pages', () async {
    github
      ..base(28)
      ..base(29);
    final pages = <String?>[];
    final client = MockClient((request) async {
      final response = await github.client.get(request.url);
      if (request.url.pathSegments.last != 'releases') return response;
      pages.add(request.url.queryParameters['page']);
      final releases = jsonDecode(response.body) as List;
      return http.Response(
        jsonEncode(
          pages.length == 1
              ? [
                  releases.first,
                  ...List.filled(99, {'tag_name': 'other'}),
                ]
              : [releases.last],
        ),
        200,
      );
    });
    addTearDown(client.close);

    await assets(
      client: client,
    ).sync(mirrorDir: mirror, libraryTag: libraryTagOf(30));

    expect(await assets().mirroredVersion(mirror), 29);
    expect(pages, ['1', '2']);
  });

  test('installs an older set over an even older one', () async {
    github.base(29);
    await sync(30);
    await writeInstalledSet(vectors, version: 28);

    final status = await assess(30);
    expect(status.installable, isTrue);
    expect(status.otzariaCanUpdate, isFalse);

    expect(await install(30), isTrue);
    expect(engine.installs, hasLength(1));
  });

  test('never replaces a newer installed set with the older one', () async {
    github.base(29);
    await sync(30);
    await writeInstalledSet(vectors, version: 30);

    expect(
      (await assess(30)).missing,
      isNot(contains(SmartSearchPart.vectors)),
    );
    expect(await install(30), isFalse);
    expect(engine.installs, isEmpty);
    expect(engineOpens, 1);
  });

  test('repairs a newer set that no longer verifies', () async {
    github.base(29);
    await sync(30);
    await writeInstalledSet(vectors, version: 30);
    engine = FakeVectorsEngine(
      present: false,
      verifyError: const SemanticError(
        kind: SemanticErrorKind.artifactIncompatible,
        message: 'corrupt',
      ),
    );

    await install(30);

    expect(engine.installs, hasLength(1));
  });

  test('a busy engine never lets the older set in', () async {
    github.base(29);
    await sync(30);
    await writeInstalledSet(vectors, version: 30);
    engine = FakeVectorsEngine(
      present: false,
      verifyError: const SemanticError(
        kind: SemanticErrorKind.vectorsBusy,
        message: 'replaced while verifying',
      ),
    );

    await expectLater(install(30), throwsA(isA<SemanticError>()));
    expect(engine.installs, isEmpty);
  });

  test('an engine-open failure never publishes the live catalog', () async {
    github.base(29);
    await sync(30);
    final installer = SemanticSearchAssets(
      httpClient: github.client,
      removableProbe: (_) => false,
      engineFactory: (_) async => throw StateError('engine unavailable'),
    );
    addTearDown(installer.dispose);
    final catalog = File(SemanticCatalogStore(p.dirname(db)).path);
    expect(await catalog.exists(), isFalse);

    await expectLater(
      installer.install(
        mirrorDir: mirror,
        dbPath: db,
        libraryVersion: 30,
        vectorsRootPath: p.dirname(vectors),
      ),
      throwsStateError,
    );

    expect(await catalog.exists(), isFalse);
  });

  test('the exact set replaces a newer one of another identity', () async {
    github.base(30);
    await sync(30);
    await writeInstalledSet(vectors, version: 31, identity: identityB);

    expect((await assess(30)).missing, contains(SmartSearchPart.vectors));
    expect(await install(30), isTrue);
    expect(engine.installs, hasLength(1));
  });

  test('keeps a newer installed set of another identity', () async {
    github.base(29);
    await sync(30);
    await writeInstalledSet(vectors, version: 30, identity: identityB);

    expect(
      (await assess(30)).missing,
      isNot(contains(SmartSearchPart.vectors)),
    );
    await install(30);
    expect(engine.installs, isEmpty);
  });

  test('keeps a newer drive set over an older published one', () async {
    github.base(30);
    await sync(30);
    github
      ..remove(30)
      ..base(29);
    const republished = 'v30-20261002000000';
    final peek = assets();

    expect(
      await peek.peekPending(mirrorDir: mirror, libraryTag: republished),
      isFalse,
    );
    await assets().sync(mirrorDir: mirror, libraryTag: republished);

    expect(await assets().mirroredVersion(mirror), 30);
  });

  test('an unreadable older set reads as not published', () async {
    github.base(29, lineTextVersion: 3);
    final peek = assets();

    expect(
      await peek.peekPending(mirrorDir: mirror, libraryTag: libraryTagOf(30)),
      isFalse,
    );
    expect(peek.peekedNotPublished, 30);
    expect(peek.peekedIncompatibility, isNull);
    await expectLater(sync(30), throwsA(isA<SemanticNotPublishedException>()));
  });

  test(
    'a failed release list cannot prove that nothing was published',
    () async {
      github.failingTags.add('releases');
      final peek = assets();

      await expectLater(
        peek.peekPending(mirrorDir: mirror, libraryTag: libraryTagOf(30)),
        throwsFormatException,
      );
      expect(peek.peekedNotPublished, isNull);
      await expectLater(sync(30), throwsFormatException);
    },
  );

  test('a set newer than the library stays unmatched', () async {
    github.base(30);
    await sync(30);

    expect((await assess(29)).reason, SmartSearchReason.driveOlderVersion);
  });
}
