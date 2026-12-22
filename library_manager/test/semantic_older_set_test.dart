import 'dart:io';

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

  SemanticSearchAssets assets() {
    final value = SemanticSearchAssets(
      httpClient: github.client,
      engineFactory: (_) async => engine,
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

  test('a failed release list reads as not published', () async {
    github.failingTags.add('releases');
    final peek = assets();

    expect(
      await peek.peekPending(mirrorDir: mirror, libraryTag: libraryTagOf(30)),
      isFalse,
    );
    expect(peek.peekedNotPublished, 30);
  });

  test('a set newer than the library stays unmatched', () async {
    github.base(30);
    await sync(30);

    expect((await assess(29)).reason, SmartSearchReason.driveOlderVersion);
  });
}
